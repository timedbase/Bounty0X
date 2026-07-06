// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";

/// @title Bounty0x
/// @notice Task-bounty marketplace: issuers fund bounties (in ETH or a whitelisted ERC20) and
///         set a ranked prize split (e.g. 50%/35%/15%) at creation time. Hunters commit to a
///         submission with only a hash while the bounty is open, then reveal the actual work
///         after the deadline — so nobody can see and copy another hunter's submission before
///         it's too late to resubmit. Once reveals are in, the issuer's act of ranking the
///         winners pays them out immediately, in the same transaction. The only dispute path is
///         a silent issuer: if the issuer never selects winners within a grace period after the
///         submission deadline, anyone may escalate the bounty to the arbiter, who picks winners
///         (or refunds the issuer) on the issuer's behalf so funds can never be stuck forever.
contract Bounty0x is Ownable2Step, ReentrancyGuard, Pausable {
    using SafeERC20 for IERC20;

    // ---------------------------------------------------------------------
    // Types
    // ---------------------------------------------------------------------

    enum BountyStatus {
        Open, // accepting submissions; issuer has not yet selected winners
        Disputed, // issuer missed the selection window; escalated to the arbiter
        Released, // reward paid out to the winning hunters
        Cancelled // reward returned to the issuer (self-cancel or arbiter ruling)
    }

    enum FeeState {
        None, // no anti-spam fee was required for this submission
        Held, // fee paid, awaiting a spam flag or a refund
        Forfeited, // flagged as spam by the issuer; paid directly to the winners
        Refunded // returned to the hunter
    }

    struct Bounty {
        address issuer;
        address token; // address(0) == native ETH
        uint128 rewardPool; // funds payable to winners (token units)
        uint128 ethBonus; // forfeited submission fees (native ETH), split across winners on top of rewardPool
        uint128 submissionFee; // wei required per submission; 0 disables the anti-spam fee entirely
        uint64 submissionDeadline; // unix timestamp after which submissions close
        uint64 winnerSelectedAt; // timestamp winners were recorded and paid out; informational, 0 until then
        uint32 submissionCount;
        BountyStatus status;
    }

    struct Submission {
        address hunter;
        uint128 feePaid;
        FeeState feeState;
        bool revealed;
        bytes32 commitHash; // keccak256(hunter, workHash, uri, salt), set at submitWork
        bytes32 workHash; // integrity reference to the off-chain deliverable; 0 until revealed
    }

    // ---------------------------------------------------------------------
    // Constants
    // ---------------------------------------------------------------------

    uint16 public constant BPS_DENOMINATOR = 10_000;
    uint16 public constant MAX_FEE_BPS = 1_000; // platform fee capped at 10%
    uint8 public constant MAX_WINNERS = 25; // bounds gas on ranking/payout loops
    // Once a bounty has this many submissions, the issuer can no longer cancel it, or edit its
    // deadline or prize split — hunters have invested effort against the terms as advertised.
    uint32 public constant EDIT_LOCK_THRESHOLD = 5;
    // Window after submissionDeadline during which the issuer may still select winners (which
    // pays them out immediately). Once it elapses without a selection, anyone may escalate the
    // bounty to the arbiter via escalateStale — the only dispute path in this contract.
    uint64 public constant WINNER_SELECTION_GRACE_PERIOD = 14 days;
    // Window after submissionDeadline during which hunters must reveal their committed work.
    // selectWinners can only run after this closes, so every legitimate reveal has had its chance
    // and the issuer is judging actual work, not blind commitments. Must stay below
    // WINNER_SELECTION_GRACE_PERIOD so the issuer still has time to review and select afterward.
    uint64 public constant REVEAL_WINDOW = 3 days;

    // ---------------------------------------------------------------------
    // Storage
    // ---------------------------------------------------------------------

    address public arbiter;
    address public treasury;
    uint16 public platformFeeBps;
    // Flat ETH fee paid by the issuer at createBounty, forwarded to treasury immediately.
    // Non-refundable: it is not returned on cancellation or on an arbiter-ordered refund.
    uint256 public bountyCreationFee;

    uint256 public bountyCount;
    mapping(uint256 => Bounty) public bounties;
    mapping(uint256 => mapping(uint256 => Submission)) public submissions; // bountyId => submissionId => Submission
    mapping(address => bool) public allowedTokens;
    mapping(address => uint256[]) private _issuerBountyIds;

    // Ranked prize split in bps, set at creation and immutable thereafter; index 0 == 1st place.
    mapping(uint256 => uint16[]) private _allocationBps;
    // Ranked winning submission ids; index 0 == 1st place. Set by selectWinners / arbiter rulings.
    mapping(uint256 => uint32[]) private _winningSubmissionIds;
    mapping(uint256 => mapping(uint256 => bool)) public isWinningSubmission;

    // ---------------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------------

    event BountyCreated(
        uint256 indexed bountyId,
        address indexed issuer,
        address token,
        uint256 amount,
        uint16[] allocationBps,
        uint128 submissionFee,
        uint64 submissionDeadline,
        uint256 creationFee,
        string metadataURI
    );
    event BountyFunded(uint256 indexed bountyId, address indexed funder, uint256 amount);
    event MetadataUpdated(uint256 indexed bountyId, string newMetadataURI);
    event DeadlineUpdated(uint256 indexed bountyId, uint64 newSubmissionDeadline);
    event AllocationUpdated(uint256 indexed bountyId, uint16[] newAllocationBps);
    event SubmissionCommitted(
        uint256 indexed bountyId, uint256 indexed submissionId, address indexed hunter, bytes32 commitHash
    );
    event WorkRevealed(
        uint256 indexed bountyId, uint256 indexed submissionId, address indexed hunter, bytes32 workHash, string uri
    );
    event WinnersSelected(uint256 indexed bountyId, uint256[] rankedSubmissionIds);
    event SubmissionFlaggedSpam(uint256 indexed bountyId, uint256 indexed submissionId, uint256 forfeitedFee);
    event SubmissionFeeRefunded(
        uint256 indexed bountyId, uint256 indexed submissionId, address indexed hunter, uint256 amount
    );
    event Disputed(uint256 indexed bountyId, address indexed raisedBy);
    event DisputeResolved(uint256 indexed bountyId, uint256[] rankedSubmissionIds, bool refundedToIssuer);
    event StaleEscalated(uint256 indexed bountyId);
    event WinnerPaid(
        uint256 indexed bountyId,
        uint256 rank,
        uint256 indexed submissionId,
        address indexed hunter,
        uint256 payout,
        uint256 ethBonus
    );
    event BountyReleased(uint256 indexed bountyId, uint256 platformFee);
    event BountyCancelled(uint256 indexed bountyId, uint256 refundedAmount);
    event TokenAllowlisted(address indexed token, bool allowed);
    event PlatformFeeUpdated(uint16 newFeeBps);
    event BountyCreationFeeUpdated(uint256 newFee);
    event ArbiterUpdated(address indexed newArbiter);
    event TreasuryUpdated(address indexed newTreasury);

    // ---------------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------------

    error ZeroAddress();
    error TokenNotAllowed(address token);
    error ZeroAmount();
    error BadValue();
    error InvalidWindow();
    error InvalidDeadline();
    error InvalidAllocation();
    error WrongWinnerCount();
    error DuplicateWinner();
    error BountyNotFound();
    error SubmissionNotFound();
    error NotIssuer();
    error NotArbiter();
    error NotHunter();
    error WrongStatus(BountyStatus actual);
    error DeadlinePassed();
    error SelectionWindowClosed();
    error NoSubmissions();
    error EditLocked();
    error CannotSelectFlaggedSubmission();
    error SubmissionNotRevealed();
    error RevealWindowOpen();
    error RevealWindowClosed();
    error TooEarlyToReveal();
    error AlreadyRevealed();
    error BadReveal();
    error FeeNotHeld();
    error NotReclaimableYet();
    error NotStaleYet();
    error FeeTooHigh();
    error AmountTooLarge();

    // ---------------------------------------------------------------------
    // Modifiers
    // ---------------------------------------------------------------------

    modifier onlyArbiter() {
        if (msg.sender != arbiter) revert NotArbiter();
        _;
    }

    constructor(
        address initialOwner,
        address initialArbiter,
        address initialTreasury,
        uint16 initialFeeBps,
        uint256 initialCreationFee
    ) Ownable(initialOwner) {
        if (initialArbiter == address(0) || initialTreasury == address(0)) revert ZeroAddress();
        if (initialFeeBps > MAX_FEE_BPS) revert FeeTooHigh();
        arbiter = initialArbiter;
        treasury = initialTreasury;
        platformFeeBps = initialFeeBps;
        bountyCreationFee = initialCreationFee;
    }

    // ---------------------------------------------------------------------
    // Issuer actions
    // ---------------------------------------------------------------------

    /// @notice Create and fund a new bounty with a ranked prize split.
    /// @param token address(0) for native ETH, otherwise a whitelisted ERC20.
    /// @param amount reward amount; for ETH bounties, msg.value must equal amount + bountyCreationFee.
    /// @param allocationBps ranked prize split in basis points, index 0 == 1st place. Must have at
    ///        least one entry, at most MAX_WINNERS, every entry non-zero, and sum to exactly 10000.
    ///        e.g. a $1000 pool split 500/350/150 is passed as [5000, 3500, 1500].
    /// @param submissionFee optional anti-spam fee (in wei) a hunter must pay to submit; 0 disables it.
    /// @param submissionDeadline unix timestamp after which no new submissions are accepted; must be
    ///        in the future. The issuer then has WINNER_SELECTION_GRACE_PERIOD after it elapses to
    ///        call selectWinners before anyone may escalate the bounty to the arbiter as stale.
    /// @param metadataURI off-chain reference (e.g. IPFS URI) describing the task; not stored on-chain.
    function createBounty(
        address token,
        uint256 amount,
        uint16[] calldata allocationBps,
        uint128 submissionFee,
        uint64 submissionDeadline,
        string calldata metadataURI
    ) external payable whenNotPaused nonReentrant returns (uint256 bountyId) {
        if (amount == 0) revert ZeroAmount();
        if (amount > type(uint128).max) revert AmountTooLarge();
        if (submissionDeadline <= block.timestamp) revert InvalidDeadline();
        _validateAllocation(allocationBps);

        uint256 fee = bountyCreationFee;
        uint256 received;
        if (token == address(0)) {
            if (msg.value != amount + fee) revert BadValue();
            received = amount;
        } else {
            if (msg.value != fee) revert BadValue();
            received = _pullErc20(token, amount);
        }
        if (fee > 0) _send(address(0), treasury, fee);

        bountyId = bountyCount++;
        bounties[bountyId] = Bounty({
            issuer: msg.sender,
            token: token,
            rewardPool: uint128(received),
            ethBonus: 0,
            submissionFee: submissionFee,
            submissionDeadline: submissionDeadline,
            winnerSelectedAt: 0,
            submissionCount: 0,
            status: BountyStatus.Open
        });
        _allocationBps[bountyId] = allocationBps;
        _issuerBountyIds[msg.sender].push(bountyId);

        emit BountyCreated(
            bountyId, msg.sender, token, received, allocationBps, submissionFee, submissionDeadline, fee, metadataURI
        );
    }

    /// @notice Top up an existing, still-open bounty's reward pool.
    function addFunds(uint256 bountyId, uint256 amount) external payable whenNotPaused nonReentrant {
        Bounty storage b = _bounty(bountyId);
        if (b.status != BountyStatus.Open) revert WrongStatus(b.status);
        if (amount == 0) revert ZeroAmount();

        uint256 received = _receive(b.token, amount);
        if (uint256(b.rewardPool) + received > type(uint128).max) revert AmountTooLarge();
        b.rewardPool += uint128(received);

        emit BountyFunded(bountyId, msg.sender, received);
    }

    /// @notice Rank the winning submissions — this pays them out immediately, in this same
    ///         transaction, and refunds every other submission's anti-spam fee unless it was
    ///         flagged as spam beforehand. Must supply exactly as many submission ids as
    ///         configured prize slots (allocationBps.length), ordered from 1st place to last, and
    ///         every one of them must have been revealed. Can only be called after REVEAL_WINDOW
    ///         has closed (so all legitimate reveals are in) and within WINNER_SELECTION_GRACE_PERIOD
    ///         after submissionDeadline — after that the bounty is stale and only escalateStale +
    ///         arbiter resolution can move it forward.
    function selectWinners(uint256 bountyId, uint256[] calldata rankedSubmissionIds)
        external
        whenNotPaused
        nonReentrant
    {
        Bounty storage b = _bounty(bountyId);
        if (msg.sender != b.issuer) revert NotIssuer();
        if (b.status != BountyStatus.Open) revert WrongStatus(b.status);
        if (b.submissionCount == 0) revert NoSubmissions();
        if (block.timestamp <= b.submissionDeadline + REVEAL_WINDOW) revert RevealWindowOpen();
        if (block.timestamp > b.submissionDeadline + WINNER_SELECTION_GRACE_PERIOD) revert SelectionWindowClosed();
        if (rankedSubmissionIds.length != _allocationBps[bountyId].length) revert WrongWinnerCount();

        _setWinners(bountyId, rankedSubmissionIds, b.submissionCount);
        b.winnerSelectedAt = uint64(block.timestamp);

        emit WinnersSelected(bountyId, rankedSubmissionIds);

        _payout(bountyId, b);
    }

    /// @notice Flag a submission as spam before winners are selected: its fee is forfeited into
    ///         the bounty's ETH bonus, which is split across the eventual winners on top of the
    ///         reward pool when selectWinners runs. Not possible once winners have been selected
    ///         — at that point every non-flagged Held fee is refunded automatically instead.
    function flagSpam(uint256 bountyId, uint256 submissionId) external whenNotPaused nonReentrant {
        Bounty storage b = _bounty(bountyId);
        if (msg.sender != b.issuer) revert NotIssuer();
        if (b.status != BountyStatus.Open) revert WrongStatus(b.status);

        Submission storage s = _submission(bountyId, submissionId);
        if (s.feeState != FeeState.Held) revert FeeNotHeld();

        s.feeState = FeeState.Forfeited;
        b.ethBonus += s.feePaid;

        emit SubmissionFlaggedSpam(bountyId, submissionId, s.feePaid);
    }

    /// @notice Cancel a still-open bounty and reclaim the full reward pool. Locked out once
    ///         EDIT_LOCK_THRESHOLD submissions have come in — past that point hunters have
    ///         invested real effort and the issuer must see the bounty through to a winner
    ///         selection (or let it run to stale escalation, where only the arbiter, not the
    ///         issuer, may still order a refund).
    function cancelBounty(uint256 bountyId) external nonReentrant {
        Bounty storage b = _bounty(bountyId);
        if (msg.sender != b.issuer) revert NotIssuer();
        if (b.status != BountyStatus.Open) revert WrongStatus(b.status);
        if (b.submissionCount >= EDIT_LOCK_THRESHOLD) revert EditLocked();

        uint256 refund = b.rewardPool;
        b.rewardPool = 0;
        b.status = BountyStatus.Cancelled;

        _send(b.token, b.issuer, refund);

        emit BountyCancelled(bountyId, refund);
    }

    /// @notice Update the off-chain task description reference. Purely informational — not used
    ///         in any on-chain logic — so it carries no submission-count lock.
    function updateMetadata(uint256 bountyId, string calldata newMetadataURI) external {
        Bounty storage b = _bounty(bountyId);
        if (msg.sender != b.issuer) revert NotIssuer();
        if (b.status != BountyStatus.Open) revert WrongStatus(b.status);

        emit MetadataUpdated(bountyId, newMetadataURI);
    }

    /// @notice Move the submission deadline earlier or later. Locked out once EDIT_LOCK_THRESHOLD
    ///         submissions have come in, for the same reason cancellation locks out: hunters must
    ///         be able to trust the terms they submitted against.
    function updateDeadline(uint256 bountyId, uint64 newSubmissionDeadline) external {
        Bounty storage b = _bounty(bountyId);
        if (msg.sender != b.issuer) revert NotIssuer();
        if (b.status != BountyStatus.Open) revert WrongStatus(b.status);
        if (b.submissionCount >= EDIT_LOCK_THRESHOLD) revert EditLocked();
        if (newSubmissionDeadline <= block.timestamp) revert InvalidDeadline();

        b.submissionDeadline = newSubmissionDeadline;

        emit DeadlineUpdated(bountyId, newSubmissionDeadline);
    }

    /// @notice Replace the ranked prize split. Locked out once EDIT_LOCK_THRESHOLD submissions
    ///         have come in — the number and weight of winner slots is part of what hunters
    ///         decided to submit against, so it can't move once real effort is on the line.
    function updateAllocation(uint256 bountyId, uint16[] calldata newAllocationBps) external {
        Bounty storage b = _bounty(bountyId);
        if (msg.sender != b.issuer) revert NotIssuer();
        if (b.status != BountyStatus.Open) revert WrongStatus(b.status);
        if (b.submissionCount >= EDIT_LOCK_THRESHOLD) revert EditLocked();
        _validateAllocation(newAllocationBps);

        _allocationBps[bountyId] = newAllocationBps;

        emit AllocationUpdated(bountyId, newAllocationBps);
    }

    // ---------------------------------------------------------------------
    // Hunter actions
    // ---------------------------------------------------------------------

    /// @notice Commit to a submission for an open bounty, paying the anti-spam fee if one is
    ///         configured. Only a hash is recorded on-chain — the actual work is hidden until
    ///         revealWork, so other hunters can't see and copy it before the deadline. Compute
    ///         commitHash as keccak256(abi.encodePacked(msg.sender, workHash, uri, salt)) off-chain
    ///         with a random salt only you know, then call revealWork with the same values after
    ///         submissionDeadline to prove and expose your actual submission.
    function submitWork(uint256 bountyId, bytes32 commitHash)
        external
        payable
        whenNotPaused
        nonReentrant
        returns (uint256 submissionId)
    {
        Bounty storage b = _bounty(bountyId);
        if (b.status != BountyStatus.Open) revert WrongStatus(b.status);
        if (block.timestamp > b.submissionDeadline) revert DeadlinePassed();
        if (msg.value != b.submissionFee) revert BadValue();

        submissionId = ++b.submissionCount;
        submissions[bountyId][submissionId] = Submission({
            hunter: msg.sender,
            feePaid: b.submissionFee,
            feeState: b.submissionFee > 0 ? FeeState.Held : FeeState.None,
            revealed: false,
            commitHash: commitHash,
            workHash: bytes32(0)
        });

        emit SubmissionCommitted(bountyId, submissionId, msg.sender, commitHash);
    }

    /// @notice Reveal a previously committed submission, proving it matches the commitHash from
    ///         submitWork. Only possible after submissionDeadline (so nobody can copy another
    ///         hunter's work while submissions are still open) and within REVEAL_WINDOW after it.
    ///         workHash and uri are the same values used to compute the original commitHash.
    function revealWork(uint256 bountyId, uint256 submissionId, bytes32 workHash, string calldata uri, bytes32 salt)
        external
    {
        Bounty storage b = _bounty(bountyId);
        Submission storage s = _submission(bountyId, submissionId);
        if (msg.sender != s.hunter) revert NotHunter();
        if (block.timestamp <= b.submissionDeadline) revert TooEarlyToReveal();
        if (block.timestamp > b.submissionDeadline + REVEAL_WINDOW) revert RevealWindowClosed();
        if (s.revealed) revert AlreadyRevealed();
        if (keccak256(abi.encodePacked(msg.sender, workHash, uri, salt)) != s.commitHash) revert BadReveal();

        s.revealed = true;
        s.workHash = workHash;

        emit WorkRevealed(bountyId, submissionId, msg.sender, workHash, uri);
    }

    /// @notice Reclaim a submission's anti-spam fee for a bounty that was cancelled or refunded
    ///         by the arbiter without ever reaching selectWinners. Not needed for the normal
    ///         path — selectWinners refunds every non-flagged Held fee automatically.
    function reclaimSubmissionFee(uint256 bountyId, uint256 submissionId) external nonReentrant {
        Bounty storage b = _bounty(bountyId);
        Submission storage s = _submission(bountyId, submissionId);
        if (msg.sender != s.hunter) revert NotHunter();
        if (s.feeState != FeeState.Held) revert FeeNotHeld();
        if (!_feeReclaimable(b)) revert NotReclaimableYet();

        uint256 amount = s.feePaid;
        s.feeState = FeeState.Refunded;
        s.feePaid = 0;

        _send(address(0), msg.sender, amount);

        emit SubmissionFeeRefunded(bountyId, submissionId, msg.sender, amount);
    }

    /// @notice Permissionlessly escalate a bounty whose issuer missed the post-deadline window to
    ///         select winners. Moves it to Disputed so the arbiter can step in — off-chain, the
    ///         protocol is expected to attempt to reach the issuer before ruling. Anyone (a
    ///         submitter, the issuer, or the protocol itself) may call this once the grace period
    ///         has elapsed; it does not resolve anything by itself. This is the only dispute path
    ///         in the contract — there is no way to contest a winner selection the issuer already
    ///         made, since selecting winners pays them out in the same transaction.
    function escalateStale(uint256 bountyId) external nonReentrant {
        Bounty storage b = _bounty(bountyId);
        if (b.status != BountyStatus.Open) revert WrongStatus(b.status);
        if (block.timestamp <= b.submissionDeadline + WINNER_SELECTION_GRACE_PERIOD) revert NotStaleYet();

        b.status = BountyStatus.Disputed;

        emit StaleEscalated(bountyId);
        emit Disputed(bountyId, msg.sender);
    }

    // ---------------------------------------------------------------------
    // Arbiter actions
    // ---------------------------------------------------------------------

    /// @notice Resolve a bounty escalated by escalateStale. This ruling is final and executes
    ///         immediately.
    /// @param rankedSubmissionIds ranked winners (index 0 = 1st place); may award fewer than the
    ///        configured number of prize slots if not all ranks had a legitimate submission — the
    ///        awarded ranks' bps are renormalized to split 100% of the pool. Pass an empty array
    ///        to refund the full reward pool back to the issuer instead.
    function resolveDispute(uint256 bountyId, uint256[] calldata rankedSubmissionIds)
        external
        onlyArbiter
        nonReentrant
    {
        Bounty storage b = _bounty(bountyId);
        if (b.status != BountyStatus.Disputed) revert WrongStatus(b.status);
        if (rankedSubmissionIds.length > _allocationBps[bountyId].length) revert WrongWinnerCount();

        if (rankedSubmissionIds.length == 0) {
            uint256 refund = uint256(b.rewardPool) + b.ethBonus;
            b.rewardPool = 0;
            b.ethBonus = 0;
            b.status = BountyStatus.Cancelled;
            _send(b.token, b.issuer, refund);
            emit DisputeResolved(bountyId, rankedSubmissionIds, true);
            emit BountyCancelled(bountyId, refund);
        } else {
            _setWinners(bountyId, rankedSubmissionIds, b.submissionCount);
            b.winnerSelectedAt = uint64(block.timestamp);
            emit DisputeResolved(bountyId, rankedSubmissionIds, false);
            _payout(bountyId, b);
        }
    }

    // ---------------------------------------------------------------------
    // Admin
    // ---------------------------------------------------------------------

    function setTokenAllowed(address token, bool allowed) external onlyOwner {
        if (token == address(0)) revert ZeroAddress();
        allowedTokens[token] = allowed;
        emit TokenAllowlisted(token, allowed);
    }

    function setPlatformFeeBps(uint16 newFeeBps) external onlyOwner {
        if (newFeeBps > MAX_FEE_BPS) revert FeeTooHigh();
        platformFeeBps = newFeeBps;
        emit PlatformFeeUpdated(newFeeBps);
    }

    function setBountyCreationFee(uint256 newFee) external onlyOwner {
        bountyCreationFee = newFee;
        emit BountyCreationFeeUpdated(newFee);
    }

    function setArbiter(address newArbiter) external onlyOwner {
        if (newArbiter == address(0)) revert ZeroAddress();
        arbiter = newArbiter;
        emit ArbiterUpdated(newArbiter);
    }

    function setTreasury(address newTreasury) external onlyOwner {
        if (newTreasury == address(0)) revert ZeroAddress();
        treasury = newTreasury;
        emit TreasuryUpdated(newTreasury);
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    function getSubmission(uint256 bountyId, uint256 submissionId) external view returns (Submission memory) {
        return _submission(bountyId, submissionId);
    }

    function getAllocationBps(uint256 bountyId) external view returns (uint16[] memory) {
        return _allocationBps[bountyId];
    }

    function getWinningSubmissionIds(uint256 bountyId) external view returns (uint32[] memory) {
        return _winningSubmissionIds[bountyId];
    }

    function isFeeReclaimable(uint256 bountyId, uint256 submissionId) external view returns (bool) {
        Submission storage s = _submission(bountyId, submissionId);
        return s.feeState == FeeState.Held && _feeReclaimable(_bounty(bountyId));
    }

    /// @notice True once escalateStale would succeed: the bounty is still Open and the issuer
    ///         missed the post-deadline window to select winners.
    function isStale(uint256 bountyId) external view returns (bool) {
        Bounty storage b = _bounty(bountyId);
        return b.status == BountyStatus.Open && block.timestamp > b.submissionDeadline + WINNER_SELECTION_GRACE_PERIOD;
    }

    /// @notice All submissions made against a bounty, in submission order (index i == submission
    ///         id i+1).
    function getSubmissions(uint256 bountyId) external view returns (Submission[] memory subs) {
        Bounty storage b = _bounty(bountyId);
        uint256 n = b.submissionCount;
        subs = new Submission[](n);
        for (uint256 i = 0; i < n; i++) {
            subs[i] = submissions[bountyId][i + 1];
        }
    }

    /// @notice Submission ids a given hunter has made against a bounty (a hunter may submit more
    ///         than once; nothing in the contract deduplicates or restricts revisions).
    function getSubmissionIdsByHunter(uint256 bountyId, address hunter) external view returns (uint256[] memory ids) {
        Bounty storage b = _bounty(bountyId);
        uint256 n = b.submissionCount;
        uint256[] memory buf = new uint256[](n);
        uint256 count;
        for (uint256 i = 1; i <= n; i++) {
            if (submissions[bountyId][i].hunter == hunter) {
                buf[count++] = i;
            }
        }
        ids = new uint256[](count);
        for (uint256 i = 0; i < count; i++) {
            ids[i] = buf[i];
        }
    }

    /// @notice The recorded ranked winners alongside their hunter addresses and the allocationBps
    ///         entry backing each rank. Arrays are parallel and share a length, which may be
    ///         shorter than getAllocationBps(bountyId) if an arbiter truncated the ranking when
    ///         resolving a stale escalation.
    function getWinners(uint256 bountyId)
        external
        view
        returns (uint32[] memory submissionIds, address[] memory hunters, uint16[] memory bps)
    {
        submissionIds = _winningSubmissionIds[bountyId];
        uint256 n = submissionIds.length;
        hunters = new address[](n);
        for (uint256 i = 0; i < n; i++) {
            hunters[i] = submissions[bountyId][submissionIds[i]].hunter;
        }
        bps = _winnerBps(bountyId, n);
    }

    /// @notice Simulates what selectWinners(bountyId, candidateRankedSubmissionIds) would pay out,
    ///         without executing it — lets a frontend show the issuer (or hunters) the payout for
    ///         a hypothetical ranking before it's finalized. Figures reflect the current reward
    ///         pool and ethBonus (accumulated so far from any flagSpam calls) and could change if
    ///         addFunds or another flagSpam runs before the real selectWinners call.
    function previewPayout(uint256 bountyId, uint256[] calldata candidateRankedSubmissionIds)
        external
        view
        returns (
            address[] memory hunters,
            uint256[] memory poolShares,
            uint256[] memory bonusShares,
            uint256 platformFee
        )
    {
        Bounty storage b = _bounty(bountyId);
        uint256 n = candidateRankedSubmissionIds.length;
        if (n > _allocationBps[bountyId].length) revert WrongWinnerCount();
        uint16[] memory bps = _winnerBps(bountyId, n);

        platformFee = (uint256(b.rewardPool) * platformFeeBps) / BPS_DENOMINATOR;
        uint256 distributable = uint256(b.rewardPool) - platformFee;
        poolShares = _splitAmount(distributable, bps);
        bonusShares = b.ethBonus > 0 ? _splitAmount(b.ethBonus, bps) : new uint256[](n);

        hunters = new address[](n);
        for (uint256 i = 0; i < n; i++) {
            uint256 sid = candidateRankedSubmissionIds[i];
            if (sid == 0 || sid > b.submissionCount) revert SubmissionNotFound();
            hunters[i] = submissions[bountyId][sid].hunter;
        }
    }

    /// @notice All bounty ids created by a given issuer, in creation order.
    function getBountiesByIssuer(address issuer) external view returns (uint256[] memory) {
        return _issuerBountyIds[issuer];
    }

    /// @notice Paginated scan for bounty ids currently in a given status. Scans bounty ids
    ///         [offset, offset+limit) and returns only the matches, plus the offset to resume
    ///         from on the next call (== bountyCount once fully scanned).
    function getBountiesByStatus(BountyStatus status, uint256 offset, uint256 limit)
        external
        view
        returns (uint256[] memory ids, uint256 nextOffset)
    {
        uint256 total = bountyCount;
        if (offset >= total) return (new uint256[](0), total);

        uint256 end = offset + limit;
        if (end > total) end = total;

        uint256[] memory buf = new uint256[](end - offset);
        uint256 count;
        for (uint256 i = offset; i < end; i++) {
            if (bounties[i].status == status) {
                buf[count++] = i;
            }
        }

        ids = new uint256[](count);
        for (uint256 i = 0; i < count; i++) {
            ids[i] = buf[i];
        }
        nextOffset = end;
    }

    // ---------------------------------------------------------------------
    // Internal helpers
    // ---------------------------------------------------------------------

    function _bounty(uint256 bountyId) internal view returns (Bounty storage b) {
        if (bountyId >= bountyCount) revert BountyNotFound();
        b = bounties[bountyId];
    }

    function _submission(uint256 bountyId, uint256 submissionId) internal view returns (Submission storage s) {
        if (bountyId >= bountyCount) revert BountyNotFound();
        if (submissionId == 0 || submissionId > bounties[bountyId].submissionCount) revert SubmissionNotFound();
        s = submissions[bountyId][submissionId];
    }

    function _validateAllocation(uint16[] calldata allocationBps) internal pure {
        uint256 n = allocationBps.length;
        if (n == 0 || n > MAX_WINNERS) revert InvalidAllocation();
        uint256 sum;
        for (uint256 i = 0; i < n; i++) {
            if (allocationBps[i] == 0) revert InvalidAllocation();
            sum += allocationBps[i];
        }
        if (sum != BPS_DENOMINATOR) revert InvalidAllocation();
    }

    /// @dev Replaces the bounty's ranked winner list, clearing membership flags for any
    ///      previously-recorded winners (relevant when an arbiter overrides a prior ranking).
    ///      Rejects a submission already flagged as spam — its fee was forfeited on the premise
    ///      it wouldn't win.
    function _setWinners(uint256 bountyId, uint256[] calldata rankedSubmissionIds, uint256 submissionCount) internal {
        uint32[] storage existing = _winningSubmissionIds[bountyId];
        for (uint256 i = 0; i < existing.length; i++) {
            isWinningSubmission[bountyId][existing[i]] = false;
        }
        delete _winningSubmissionIds[bountyId];

        uint256 n = rankedSubmissionIds.length;
        for (uint256 i = 0; i < n; i++) {
            uint256 sid = rankedSubmissionIds[i];
            if (sid == 0 || sid > submissionCount) revert SubmissionNotFound();
            if (isWinningSubmission[bountyId][sid]) revert DuplicateWinner();
            if (submissions[bountyId][sid].feeState == FeeState.Forfeited) revert CannotSelectFlaggedSubmission();
            if (!submissions[bountyId][sid].revealed) revert SubmissionNotRevealed();
            isWinningSubmission[bountyId][sid] = true;
            _winningSubmissionIds[bountyId].push(uint32(sid));
        }
    }

    /// @dev A submission's fee can only still be Held if the bounty never reached a payout (i.e.
    ///      it was Cancelled, or Disputed awaiting the arbiter) — the normal path refunds every
    ///      non-flagged Held fee inside _payout, so by the time status is Released none remain.
    function _feeReclaimable(Bounty storage b) internal view returns (bool) {
        return b.status == BountyStatus.Cancelled || b.status == BountyStatus.Disputed;
    }

    /// @dev Pays every ranked winner their share of rewardPool (net of the platform fee) plus
    ///      their share of ethBonus (forfeited spam fees), both split via _splitAmount over the
    ///      winners' allocationBps entries (renormalized over just the winners actually recorded,
    ///      so an arbiter's truncated ranking still distributes 100% of the pool). Then refunds
    ///      every other submission's still-Held anti-spam fee — only a flagSpam call before this
    ///      point could have kept a submission out of this refund.
    function _payout(uint256 bountyId, Bounty storage b) internal {
        uint32[] storage winners = _winningSubmissionIds[bountyId];
        uint256 n = winners.length;
        uint16[] memory bps = _winnerBps(bountyId, n);

        uint256 pool = b.rewardPool;
        uint256 bonus = b.ethBonus;
        address token = b.token;
        b.rewardPool = 0;
        b.ethBonus = 0;
        b.status = BountyStatus.Released;

        uint256 fee = (pool * platformFeeBps) / BPS_DENOMINATOR;
        uint256 distributable = pool - fee;

        uint256[] memory poolShares = _splitAmount(distributable, bps);
        uint256[] memory bonusShares = bonus > 0 ? _splitAmount(bonus, bps) : new uint256[](n);

        for (uint256 i = 0; i < n; i++) {
            uint32 sid = winners[i];
            address hunter = submissions[bountyId][sid].hunter;

            _send(token, hunter, poolShares[i]);
            if (bonusShares[i] > 0) _send(address(0), hunter, bonusShares[i]);

            emit WinnerPaid(bountyId, i, sid, hunter, poolShares[i], bonusShares[i]);
        }

        if (fee > 0) _send(token, treasury, fee);

        _refundUnflaggedFees(bountyId, b.submissionCount);

        emit BountyReleased(bountyId, fee);
    }

    /// @dev Refunds every submission's anti-spam fee that is still Held (i.e. wasn't flagged as
    ///      spam before payout) — including winning submissions, whose fee is refunded on top of
    ///      their prize. Unbounded over submissionCount: a bounty that attracts an extremely large
    ///      number of submissions could make this loop, and therefore selectWinners/resolveDispute,
    ///      too expensive to fit in a block. Acceptable for typical bounty volumes; a future
    ///      version could paginate this if that ever becomes a real constraint.
    function _refundUnflaggedFees(uint256 bountyId, uint256 submissionCount) internal {
        for (uint256 i = 1; i <= submissionCount; i++) {
            Submission storage s = submissions[bountyId][i];
            if (s.feeState == FeeState.Held) {
                uint256 amount = s.feePaid;
                s.feeState = FeeState.Refunded;
                s.feePaid = 0;
                _send(address(0), s.hunter, amount);
                emit SubmissionFeeRefunded(bountyId, i, s.hunter, amount);
            }
        }
    }

    /// @dev Copies the first `n` entries of a bounty's configured allocationBps into memory —
    ///      the leading `n` prize slots are the ones an arbiter's truncated ranking awards.
    function _winnerBps(uint256 bountyId, uint256 n) internal view returns (uint16[] memory bps) {
        uint16[] storage allBps = _allocationBps[bountyId];
        bps = new uint16[](n);
        for (uint256 i = 0; i < n; i++) {
            bps[i] = allBps[i];
        }
    }

    /// @dev Splits `total` across `bps` proportionally (renormalized over sum(bps), not assumed
    ///      to be 10000, so a truncated winner list still receives 100% of `total`). The last
    ///      entry absorbs integer-division dust so no wei is left stranded in the contract.
    function _splitAmount(uint256 total, uint16[] memory bps) internal pure returns (uint256[] memory shares) {
        uint256 n = bps.length;
        shares = new uint256[](n);
        if (n == 0) return shares;

        uint256 sumBps;
        for (uint256 i = 0; i < n; i++) {
            sumBps += bps[i];
        }

        uint256 distributed;
        for (uint256 i = 0; i < n - 1; i++) {
            shares[i] = (total * bps[i]) / sumBps;
            distributed += shares[i];
        }
        shares[n - 1] = total - distributed;
    }

    /// @dev Pulls `amount` of `token` from msg.sender (or validates msg.value for ETH), returning
    ///      the amount actually received so fee-on-transfer tokens can't desync accounting.
    function _receive(address token, uint256 amount) internal returns (uint256 received) {
        if (token == address(0)) {
            if (msg.value != amount) revert BadValue();
            return amount;
        }
        if (msg.value != 0) revert BadValue();
        return _pullErc20(token, amount);
    }

    function _pullErc20(address token, uint256 amount) internal returns (uint256 received) {
        if (!allowedTokens[token]) revert TokenNotAllowed(token);
        IERC20 t = IERC20(token);
        uint256 before = t.balanceOf(address(this));
        t.safeTransferFrom(msg.sender, address(this), amount);
        received = t.balanceOf(address(this)) - before;
    }

    function _send(address token, address to, uint256 amount) internal {
        if (amount == 0) return;
        if (token == address(0)) {
            (bool ok,) = payable(to).call{value: amount}("");
            require(ok, "ETH transfer failed");
        } else {
            IERC20(token).safeTransfer(to, amount);
        }
    }

    receive() external payable {
        revert("direct deposits not accepted");
    }
}
