// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {Bounty0x} from "../src/Bounty0x.sol";
import {ERC20Mock} from "@openzeppelin/contracts/mocks/token/ERC20Mock.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";

contract Bounty0xTest is Test {
    Bounty0x b;
    ERC20Mock token;

    address owner = makeAddr("owner");
    address arbiter = makeAddr("arbiter");
    address treasury = makeAddr("treasury");
    address issuer = makeAddr("issuer");
    address hunterA = makeAddr("hunterA");
    address hunterB = makeAddr("hunterB");
    address hunterC = makeAddr("hunterC");

    uint16 constant FEE_BPS = 500; // 5% platform cut on payout
    uint256 constant CREATION_FEE = 0.02 ether; // flat fee issuer pays to list a bounty
    uint128 constant SUBMISSION_FEE = 0.01 ether;
    string constant URI = "ipfs://submission";

    uint16[] singleWinner; // [10000]
    uint16[] threeWinners; // [5000, 3500, 1500] == 50/35/15

    function setUp() public {
        b = new Bounty0x(owner, arbiter, treasury, FEE_BPS, CREATION_FEE);
        token = new ERC20Mock();

        vm.deal(issuer, 100 ether);
        vm.deal(hunterA, 10 ether);
        vm.deal(hunterB, 10 ether);
        vm.deal(hunterC, 10 ether);

        token.mint(issuer, 1_000 ether);

        vm.prank(owner);
        b.setTokenAllowed(address(token), true);

        singleWinner.push(10_000);
        threeWinners.push(5_000);
        threeWinners.push(3_500);
        threeWinners.push(1_500);
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    function _createEthBounty(uint16[] memory allocationBps, uint128 submissionFee)
        internal
        returns (uint256 bountyId)
    {
        vm.prank(issuer);
        bountyId = b.createBounty{value: 10 ether + CREATION_FEE}(
            address(0), 10 ether, allocationBps, submissionFee, uint64(block.timestamp + 7 days), "ipfs://task"
        );
    }

    function _salt(uint256 bountyId, address hunter) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked("salt", bountyId, hunter));
    }

    function _workHash(uint256 bountyId, address hunter) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked("work", bountyId, hunter));
    }

    function _commitHash(uint256 bountyId, address hunter) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(hunter, _workHash(bountyId, hunter), URI, _salt(bountyId, hunter)));
    }

    /// @dev Commits a submission (phase 1 of commit-reveal). Must be called while Open, before
    ///      submissionDeadline.
    function _submit(uint256 bountyId, address hunter, uint256 fee) internal returns (uint256 submissionId) {
        vm.prank(hunter);
        submissionId = b.submitWork{value: fee}(bountyId, _commitHash(bountyId, hunter));
    }

    /// @dev Reveals a previously committed submission (phase 2). Must be called after
    ///      submissionDeadline and within REVEAL_WINDOW.
    function _reveal(uint256 bountyId, uint256 submissionId, address hunter) internal {
        vm.prank(hunter);
        b.revealWork(bountyId, submissionId, _workHash(bountyId, hunter), URI, _salt(bountyId, hunter));
    }

    function _submissionDeadline(uint256 bountyId) internal view returns (uint64 deadline) {
        (,,,,, deadline,,,) = b.bounties(bountyId);
    }

    function _warpToRevealPhase(uint256 bountyId) internal {
        vm.warp(uint256(_submissionDeadline(bountyId)) + 1);
    }

    function _warpToSelectionPhase(uint256 bountyId) internal {
        vm.warp(uint256(_submissionDeadline(bountyId)) + b.REVEAL_WINDOW() + 1);
    }

    function _warpToStale(uint256 bountyId) internal {
        vm.warp(uint256(_submissionDeadline(bountyId)) + b.WINNER_SELECTION_GRACE_PERIOD() + 1);
    }

    function _ids(uint256 a) internal pure returns (uint256[] memory arr) {
        arr = new uint256[](1);
        arr[0] = a;
    }

    function _ids(uint256 a, uint256 c) internal pure returns (uint256[] memory arr) {
        arr = new uint256[](2);
        arr[0] = a;
        arr[1] = c;
    }

    function _ids(uint256 a, uint256 bb, uint256 c) internal pure returns (uint256[] memory arr) {
        arr = new uint256[](3);
        arr[0] = a;
        arr[1] = bb;
        arr[2] = c;
    }

    // ---------------------------------------------------------------------
    // Golden path — selecting winners pays out immediately
    // ---------------------------------------------------------------------

    function test_GoldenPath_SingleWinner_EthBounty() public {
        uint256 bountyId = _createEthBounty(singleWinner, 0);
        uint256 subA = _submit(bountyId, hunterA, 0);
        _submit(bountyId, hunterB, 0);

        _warpToRevealPhase(bountyId);
        _reveal(bountyId, subA, hunterA);
        _warpToSelectionPhase(bountyId);

        uint256 balBefore = hunterA.balance;
        uint256 treasuryBefore = treasury.balance;

        vm.prank(issuer);
        b.selectWinners(bountyId, _ids(subA));

        uint256 expectedFee = (10 ether * uint256(FEE_BPS)) / 10_000;
        assertEq(hunterA.balance - balBefore, 10 ether - expectedFee);
        assertEq(treasury.balance - treasuryBefore, expectedFee);

        (,,,,,,,, Bounty0x.BountyStatus status) = b.bounties(bountyId);
        assertEq(uint256(status), uint256(Bounty0x.BountyStatus.Released));
    }

    function test_GoldenPath_Erc20Bounty() public {
        vm.startPrank(issuer);
        token.approve(address(b), 100 ether);
        uint256 bountyId = b.createBounty{value: CREATION_FEE}(
            address(token), 100 ether, singleWinner, 0, uint64(block.timestamp + 7 days), "ipfs://task"
        );
        vm.stopPrank();

        uint256 subA = _submit(bountyId, hunterA, 0);

        _warpToRevealPhase(bountyId);
        _reveal(bountyId, subA, hunterA);
        _warpToSelectionPhase(bountyId);

        vm.prank(issuer);
        b.selectWinners(bountyId, _ids(subA));

        uint256 expectedFee = (100 ether * uint256(FEE_BPS)) / 10_000;
        assertEq(token.balanceOf(hunterA), 100 ether - expectedFee);
        assertEq(token.balanceOf(treasury), expectedFee);
    }

    function test_CreateBounty_ForwardsCreationFeeToTreasury() public {
        uint256 treasuryBefore = treasury.balance;
        _createEthBounty(singleWinner, 0);
        assertEq(treasury.balance - treasuryBefore, CREATION_FEE);
    }

    function test_CreateBounty_RevertsIfCreationFeeMissing() public {
        vm.expectRevert(Bounty0x.BadValue.selector);
        vm.prank(issuer);
        b.createBounty{value: 10 ether}( // missing the creation fee on top
            address(0), 10 ether, singleWinner, 0, uint64(block.timestamp + 7 days), ""
        );
    }

    // ---------------------------------------------------------------------
    // Multi-winner ranked split
    // ---------------------------------------------------------------------

    function test_MultiWinner_SplitsRewardByRank() public {
        uint256 bountyId = _createEthBounty(threeWinners, 0);
        uint256 subA = _submit(bountyId, hunterA, 0); // will be 1st
        uint256 subB = _submit(bountyId, hunterB, 0); // will be 2nd
        uint256 subC = _submit(bountyId, hunterC, 0); // will be 3rd

        _warpToRevealPhase(bountyId);
        _reveal(bountyId, subA, hunterA);
        _reveal(bountyId, subB, hunterB);
        _reveal(bountyId, subC, hunterC);
        _warpToSelectionPhase(bountyId);

        uint256 balABefore = hunterA.balance;
        uint256 balBBefore = hunterB.balance;
        uint256 balCBefore = hunterC.balance;

        vm.prank(issuer);
        b.selectWinners(bountyId, _ids(subA, subB, subC));

        uint256 distributable = 10 ether - (10 ether * uint256(FEE_BPS)) / 10_000;
        assertEq(hunterA.balance - balABefore, (distributable * 5_000) / 10_000);
        assertEq(hunterB.balance - balBBefore, (distributable * 3_500) / 10_000);
        // Last rank absorbs rounding dust — verify total distributed equals `distributable` exactly.
        uint256 cShare = hunterC.balance - balCBefore;
        assertEq((distributable * 5_000) / 10_000 + (distributable * 3_500) / 10_000 + cShare, distributable);
    }

    function test_SelectWinners_RevertsOnWrongCount() public {
        uint256 bountyId = _createEthBounty(threeWinners, 0);
        uint256 subA = _submit(bountyId, hunterA, 0);
        _warpToSelectionPhase(bountyId);

        vm.expectRevert(Bounty0x.WrongWinnerCount.selector);
        vm.prank(issuer);
        b.selectWinners(bountyId, _ids(subA));
    }

    function test_SelectWinners_RevertsOnDuplicateWinner() public {
        uint256 bountyId = _createEthBounty(threeWinners, 0);
        uint256 subA = _submit(bountyId, hunterA, 0);
        uint256 subB = _submit(bountyId, hunterB, 0);
        _submit(bountyId, hunterC, 0);

        _warpToRevealPhase(bountyId);
        _reveal(bountyId, subA, hunterA);
        _reveal(bountyId, subB, hunterB);
        _warpToSelectionPhase(bountyId);

        vm.expectRevert(Bounty0x.DuplicateWinner.selector);
        vm.prank(issuer);
        b.selectWinners(bountyId, _ids(subA, subB, subA));
    }

    function test_CreateBounty_RevertsOnBadAllocation() public {
        uint16[] memory bad = new uint16[](2);
        bad[0] = 6_000;
        bad[1] = 3_000; // sums to 9000, not 10000

        vm.expectRevert(Bounty0x.InvalidAllocation.selector);
        vm.prank(issuer);
        b.createBounty{value: 10 ether + CREATION_FEE}(
            address(0), 10 ether, bad, 0, uint64(block.timestamp + 7 days), ""
        );
    }

    // ---------------------------------------------------------------------
    // Commit-reveal
    // ---------------------------------------------------------------------

    function test_RevealWork_SucceedsAfterDeadline() public {
        uint256 bountyId = _createEthBounty(singleWinner, 0);
        uint256 subA = _submit(bountyId, hunterA, 0);

        _warpToRevealPhase(bountyId);
        _reveal(bountyId, subA, hunterA);

        Bounty0x.Submission memory sub = b.getSubmission(bountyId, subA);
        assertTrue(sub.revealed);
        assertEq(sub.workHash, _workHash(bountyId, hunterA));
    }

    function test_RevealWork_RevertsBeforeDeadline() public {
        uint256 bountyId = _createEthBounty(singleWinner, 0);
        uint256 subA = _submit(bountyId, hunterA, 0);

        vm.expectRevert(Bounty0x.TooEarlyToReveal.selector);
        vm.prank(hunterA);
        b.revealWork(bountyId, subA, _workHash(bountyId, hunterA), URI, _salt(bountyId, hunterA));
    }

    function test_RevealWork_RevertsAfterWindowCloses() public {
        uint256 bountyId = _createEthBounty(singleWinner, 0);
        uint256 subA = _submit(bountyId, hunterA, 0);
        _warpToSelectionPhase(bountyId);

        vm.expectRevert(Bounty0x.RevealWindowClosed.selector);
        vm.prank(hunterA);
        b.revealWork(bountyId, subA, _workHash(bountyId, hunterA), URI, _salt(bountyId, hunterA));
    }

    function test_RevealWork_RevertsOnMismatch() public {
        uint256 bountyId = _createEthBounty(singleWinner, 0);
        uint256 subA = _submit(bountyId, hunterA, 0);
        _warpToRevealPhase(bountyId);

        vm.expectRevert(Bounty0x.BadReveal.selector);
        vm.prank(hunterA);
        b.revealWork(bountyId, subA, keccak256("not the real work"), URI, _salt(bountyId, hunterA));
    }

    function test_RevealWork_RevertsIfAlreadyRevealed() public {
        uint256 bountyId = _createEthBounty(singleWinner, 0);
        uint256 subA = _submit(bountyId, hunterA, 0);
        _warpToRevealPhase(bountyId);
        _reveal(bountyId, subA, hunterA);

        vm.expectRevert(Bounty0x.AlreadyRevealed.selector);
        _reveal(bountyId, subA, hunterA);
    }

    function test_RevealWork_RevertsForNonHunter() public {
        uint256 bountyId = _createEthBounty(singleWinner, 0);
        uint256 subA = _submit(bountyId, hunterA, 0);
        _warpToRevealPhase(bountyId);

        vm.expectRevert(Bounty0x.NotHunter.selector);
        vm.prank(hunterB);
        b.revealWork(bountyId, subA, _workHash(bountyId, hunterA), URI, _salt(bountyId, hunterA));
    }

    function test_SelectWinners_RevertsIfSubmissionNotRevealed() public {
        uint256 bountyId = _createEthBounty(singleWinner, 0);
        uint256 subA = _submit(bountyId, hunterA, 0);
        _warpToSelectionPhase(bountyId); // never revealed

        vm.expectRevert(Bounty0x.SubmissionNotRevealed.selector);
        vm.prank(issuer);
        b.selectWinners(bountyId, _ids(subA));
    }

    function test_SelectWinners_RevertsWhileRevealWindowOpen() public {
        uint256 bountyId = _createEthBounty(singleWinner, 0);
        uint256 subA = _submit(bountyId, hunterA, 0);
        _warpToRevealPhase(bountyId);
        _reveal(bountyId, subA, hunterA);
        // Still inside REVEAL_WINDOW — other hunters may yet reveal.

        vm.expectRevert(Bounty0x.RevealWindowOpen.selector);
        vm.prank(issuer);
        b.selectWinners(bountyId, _ids(subA));
    }

    // ---------------------------------------------------------------------
    // Anti-spam submission fee: flag before selection, auto-refund at selection
    // ---------------------------------------------------------------------

    function test_SpamFlag_BeforeSelection_ForfeitsFeeIntoBonusPool() public {
        uint256 bountyId = _createEthBounty(singleWinner, SUBMISSION_FEE);
        uint256 subA = _submit(bountyId, hunterA, SUBMISSION_FEE);
        uint256 subB = _submit(bountyId, hunterB, SUBMISSION_FEE);

        // Issuer flags the (soon-to-lose) submission as spam — fee is NOT returned to the
        // issuer, it is added to the bonus paid out to the eventual winner.
        vm.prank(issuer);
        b.flagSpam(bountyId, subB);

        _warpToRevealPhase(bountyId);
        _reveal(bountyId, subA, hunterA);
        _warpToSelectionPhase(bountyId);

        uint256 balBefore = hunterA.balance;
        vm.prank(issuer);
        b.selectWinners(bountyId, _ids(subA));

        uint256 expectedFee = (10 ether * uint256(FEE_BPS)) / 10_000;
        // hunterA receives: prize + subB's forfeited fee (the bonus) + their own fee refunded.
        assertEq(hunterA.balance - balBefore, (10 ether - expectedFee) + SUBMISSION_FEE + SUBMISSION_FEE);

        // Flagged submission's fee was forfeited, not refunded.
        Bounty0x.Submission memory sub = b.getSubmission(bountyId, subB);
        assertEq(uint256(sub.feeState), uint256(Bounty0x.FeeState.Forfeited));
    }

    function test_FlagSpam_RevertsOnceWinnersSelected() public {
        uint256 bountyId = _createEthBounty(singleWinner, SUBMISSION_FEE);
        uint256 subA = _submit(bountyId, hunterA, SUBMISSION_FEE);
        uint256 subB = _submit(bountyId, hunterB, SUBMISSION_FEE);

        _warpToRevealPhase(bountyId);
        _reveal(bountyId, subA, hunterA);
        _warpToSelectionPhase(bountyId);

        vm.prank(issuer);
        b.selectWinners(bountyId, _ids(subA));

        vm.expectRevert(abi.encodeWithSelector(Bounty0x.WrongStatus.selector, Bounty0x.BountyStatus.Released));
        vm.prank(issuer);
        b.flagSpam(bountyId, subB);
    }

    function test_SelectWinners_AutoRefundsNonFlaggedFees() public {
        uint256 bountyId = _createEthBounty(singleWinner, SUBMISSION_FEE);
        uint256 subA = _submit(bountyId, hunterA, SUBMISSION_FEE);
        uint256 subB = _submit(bountyId, hunterB, SUBMISSION_FEE); // never flagged, never revealed

        _warpToRevealPhase(bountyId);
        _reveal(bountyId, subA, hunterA);
        _warpToSelectionPhase(bountyId);

        uint256 balBefore = hunterB.balance;
        vm.prank(issuer);
        b.selectWinners(bountyId, _ids(subA));

        // Fee refund doesn't require having revealed — only winning does.
        assertEq(hunterB.balance - balBefore, SUBMISSION_FEE);
        Bounty0x.Submission memory sub = b.getSubmission(bountyId, subB);
        assertEq(uint256(sub.feeState), uint256(Bounty0x.FeeState.Refunded));
    }

    function test_Winner_GetsOwnFeeRefundedOnTopOfPrize() public {
        uint256 bountyId = _createEthBounty(singleWinner, SUBMISSION_FEE);
        uint256 subA = _submit(bountyId, hunterA, SUBMISSION_FEE);

        _warpToRevealPhase(bountyId);
        _reveal(bountyId, subA, hunterA);
        _warpToSelectionPhase(bountyId);

        uint256 balBefore = hunterA.balance;
        vm.prank(issuer);
        b.selectWinners(bountyId, _ids(subA));

        uint256 expectedFee = (10 ether * uint256(FEE_BPS)) / 10_000;
        assertEq(hunterA.balance - balBefore, (10 ether - expectedFee) + SUBMISSION_FEE);
    }

    function test_CannotSelectAFlaggedSubmissionAsWinner() public {
        uint256 bountyId = _createEthBounty(singleWinner, SUBMISSION_FEE);
        uint256 subA = _submit(bountyId, hunterA, SUBMISSION_FEE);

        vm.prank(issuer);
        b.flagSpam(bountyId, subA);
        _warpToSelectionPhase(bountyId);

        vm.expectRevert(Bounty0x.CannotSelectFlaggedSubmission.selector);
        vm.prank(issuer);
        b.selectWinners(bountyId, _ids(subA));
    }

    function test_SubmitWork_RevertsOnWrongFee() public {
        uint256 bountyId = _createEthBounty(singleWinner, SUBMISSION_FEE);
        vm.expectRevert(Bounty0x.BadValue.selector);
        vm.prank(hunterA);
        b.submitWork{value: SUBMISSION_FEE - 1}(bountyId, keccak256("commit"));
    }

    // ---------------------------------------------------------------------
    // Stale escalation — the only dispute path
    // ---------------------------------------------------------------------

    function test_EscalateStale_ThenArbiterPicksWinnerAfterIssuerGhosts() public {
        uint256 bountyId = _createEthBounty(singleWinner, 0);
        uint256 subA = _submit(bountyId, hunterA, 0);

        _warpToRevealPhase(bountyId);
        _reveal(bountyId, subA, hunterA);
        _warpToStale(bountyId);

        b.escalateStale(bountyId); // permissionless

        (,,,,,,,, Bounty0x.BountyStatus status) = b.bounties(bountyId);
        assertEq(uint256(status), uint256(Bounty0x.BountyStatus.Disputed));

        uint256 balBefore = hunterA.balance;
        vm.prank(arbiter);
        b.resolveDispute(bountyId, _ids(subA));

        uint256 expectedFee = (10 ether * uint256(FEE_BPS)) / 10_000;
        assertEq(hunterA.balance - balBefore, 10 ether - expectedFee);
    }

    function test_EscalateStale_RevertsBeforeGracePeriod() public {
        uint256 bountyId = _createEthBounty(singleWinner, 0);
        _submit(bountyId, hunterA, 0);

        vm.warp(block.timestamp + 7 days + 1);

        vm.expectRevert(Bounty0x.NotStaleYet.selector);
        b.escalateStale(bountyId);
    }

    function test_SelectWinners_RevertsAfterSelectionWindowCloses() public {
        uint256 bountyId = _createEthBounty(singleWinner, 0);
        uint256 subA = _submit(bountyId, hunterA, 0);
        _warpToStale(bountyId);

        vm.expectRevert(Bounty0x.SelectionWindowClosed.selector);
        vm.prank(issuer);
        b.selectWinners(bountyId, _ids(subA));
    }

    function test_ResolveDispute_ArbiterRefundsIssuer() public {
        uint256 bountyId = _createEthBounty(singleWinner, 0);
        _submit(bountyId, hunterA, 0);

        _warpToStale(bountyId);
        b.escalateStale(bountyId);

        uint256 balBefore = issuer.balance;
        vm.prank(arbiter);
        b.resolveDispute(bountyId, new uint256[](0));
        assertEq(issuer.balance - balBefore, 10 ether);
    }

    function test_ResolveDispute_CanTruncateWinnerCount() public {
        uint256 bountyId = _createEthBounty(threeWinners, 0);
        uint256 subA = _submit(bountyId, hunterA, 0);
        uint256 subB = _submit(bountyId, hunterB, 0);
        _submit(bountyId, hunterC, 0); // never revealed — can't be awarded

        _warpToRevealPhase(bountyId);
        _reveal(bountyId, subA, hunterA);
        _reveal(bountyId, subB, hunterB);
        _warpToStale(bountyId);
        b.escalateStale(bountyId);

        // Arbiter decides only 2 of the 3 submissions were legitimate; renormalizes 5000/3500
        // over the pool so 100% is still distributed between the two.
        vm.prank(arbiter);
        b.resolveDispute(bountyId, _ids(subA, subB));

        uint32[] memory winners = b.getWinningSubmissionIds(bountyId);
        assertEq(winners.length, 2);
    }

    function test_ResolveDispute_RevertsWhenNotDisputed() public {
        uint256 bountyId = _createEthBounty(singleWinner, 0);
        _submit(bountyId, hunterA, 0);

        vm.expectRevert(abi.encodeWithSelector(Bounty0x.WrongStatus.selector, Bounty0x.BountyStatus.Open));
        vm.prank(arbiter);
        b.resolveDispute(bountyId, _ids(1));
    }

    function test_ResolveDispute_RevertsWhilePaused() public {
        uint256 bountyId = _createEthBounty(singleWinner, 0);
        _submit(bountyId, hunterA, 0);

        _warpToStale(bountyId);
        b.escalateStale(bountyId);

        vm.prank(owner);
        b.pause();

        vm.expectRevert(Pausable.EnforcedPause.selector);
        vm.prank(arbiter);
        b.resolveDispute(bountyId, new uint256[](0));
    }

    // ---------------------------------------------------------------------
    // Cancellation
    // ---------------------------------------------------------------------

    function test_CancelBounty_RefundsIssuerAndUnlocksFees() public {
        uint256 bountyId = _createEthBounty(singleWinner, SUBMISSION_FEE);
        uint256 subA = _submit(bountyId, hunterA, SUBMISSION_FEE);

        uint256 balBefore = issuer.balance;
        vm.prank(issuer);
        b.cancelBounty(bountyId);
        assertEq(issuer.balance - balBefore, 10 ether);

        uint256 hunterBalBefore = hunterA.balance;
        vm.prank(hunterA);
        b.reclaimSubmissionFee(bountyId, subA);
        assertEq(hunterA.balance - hunterBalBefore, SUBMISSION_FEE);
    }

    function test_ReclaimSubmissionFee_RevertsWhileOpen() public {
        uint256 bountyId = _createEthBounty(singleWinner, SUBMISSION_FEE);
        uint256 subA = _submit(bountyId, hunterA, SUBMISSION_FEE);

        vm.expectRevert(Bounty0x.NotReclaimableYet.selector);
        vm.prank(hunterA);
        b.reclaimSubmissionFee(bountyId, subA);
    }

    // ---------------------------------------------------------------------
    // Live-edit lock (deadline / allocation / cancellation)
    // ---------------------------------------------------------------------

    function test_UpdateDeadlineAndAllocation_AllowedBeforeLockThreshold() public {
        uint256 bountyId = _createEthBounty(singleWinner, 0);
        _submit(bountyId, hunterA, 0); // 1 submission, below the lock threshold

        uint64 newDeadline = uint64(block.timestamp + 30 days);
        vm.prank(issuer);
        b.updateDeadline(bountyId, newDeadline);
        assertEq(_submissionDeadline(bountyId), newDeadline);

        vm.prank(issuer);
        b.updateAllocation(bountyId, threeWinners);
        uint16[] memory stored = b.getAllocationBps(bountyId);
        assertEq(stored.length, 3);

        vm.prank(issuer);
        b.updateMetadata(bountyId, "ipfs://updated-task");
    }

    function test_UpdateDeadline_RevertsAtOrPastLockThreshold() public {
        uint256 bountyId = _createEthBounty(singleWinner, 0);
        for (uint256 i = 0; i < b.EDIT_LOCK_THRESHOLD(); i++) {
            _submit(bountyId, makeAddr(string(abi.encodePacked("hunter", i))), 0);
        }

        vm.expectRevert(Bounty0x.EditLocked.selector);
        vm.prank(issuer);
        b.updateDeadline(bountyId, uint64(block.timestamp + 30 days));
    }

    function test_UpdateAllocation_RevertsAtOrPastLockThreshold() public {
        uint256 bountyId = _createEthBounty(singleWinner, 0);
        for (uint256 i = 0; i < b.EDIT_LOCK_THRESHOLD(); i++) {
            _submit(bountyId, makeAddr(string(abi.encodePacked("hunter", i))), 0);
        }

        vm.expectRevert(Bounty0x.EditLocked.selector);
        vm.prank(issuer);
        b.updateAllocation(bountyId, threeWinners);
    }

    function test_CancelBounty_RevertsAtOrPastLockThreshold() public {
        uint256 bountyId = _createEthBounty(singleWinner, 0);
        for (uint256 i = 0; i < b.EDIT_LOCK_THRESHOLD(); i++) {
            _submit(bountyId, makeAddr(string(abi.encodePacked("hunter", i))), 0);
        }

        vm.expectRevert(Bounty0x.EditLocked.selector);
        vm.prank(issuer);
        b.cancelBounty(bountyId);
    }

    function test_UpdateDeadline_RevertsForNonIssuer() public {
        uint256 bountyId = _createEthBounty(singleWinner, 0);

        vm.expectRevert(Bounty0x.NotIssuer.selector);
        vm.prank(hunterA);
        b.updateDeadline(bountyId, uint64(block.timestamp + 30 days));
    }

    // ---------------------------------------------------------------------
    // Admin / guard rails
    // ---------------------------------------------------------------------

    function test_CreateBounty_RevertsForNonWhitelistedToken() public {
        ERC20Mock rogue = new ERC20Mock();
        rogue.mint(issuer, 10 ether);
        vm.startPrank(issuer);
        rogue.approve(address(b), 10 ether);
        vm.expectRevert(abi.encodeWithSelector(Bounty0x.TokenNotAllowed.selector, address(rogue)));
        b.createBounty{value: CREATION_FEE}(
            address(rogue), 10 ether, singleWinner, 0, uint64(block.timestamp + 7 days), ""
        );
        vm.stopPrank();
    }

    function test_SetPlatformFeeBps_RevertsAboveCap() public {
        uint16 tooHigh = b.MAX_FEE_BPS() + 1;
        vm.expectRevert(Bounty0x.FeeTooHigh.selector);
        vm.prank(owner);
        b.setPlatformFeeBps(tooHigh);
    }

    function test_SetPlatformFeeBps_RevertsForNonOwner() public {
        vm.expectRevert(abi.encodeWithSelector(bytes4(keccak256("OwnableUnauthorizedAccount(address)")), address(this)));
        b.setPlatformFeeBps(100);
    }

    function test_SelectWinners_RevertsForNonIssuer() public {
        uint256 bountyId = _createEthBounty(singleWinner, 0);
        uint256 subA = _submit(bountyId, hunterA, 0);

        vm.expectRevert(Bounty0x.NotIssuer.selector);
        vm.prank(hunterA);
        b.selectWinners(bountyId, _ids(subA));
    }

    function testFuzz_CreateBounty_RewardMatchesDeposit(uint96 amount) public {
        vm.assume(amount > 0);
        vm.deal(issuer, uint256(amount) + CREATION_FEE + 1 ether);

        vm.prank(issuer);
        uint256 bountyId = b.createBounty{value: uint256(amount) + CREATION_FEE}(
            address(0), amount, singleWinner, 0, uint64(block.timestamp + 7 days), ""
        );

        (,, uint128 rewardPool,,,,,,) = b.bounties(bountyId);
        assertEq(rewardPool, amount);
    }

    // ---------------------------------------------------------------------
    // Query functions
    // ---------------------------------------------------------------------

    function test_GetBountiesByIssuer_ReturnsCreatedIds() public {
        uint256 first = _createEthBounty(singleWinner, 0);
        uint256 second = _createEthBounty(singleWinner, 0);

        uint256[] memory ids = b.getBountiesByIssuer(issuer);
        assertEq(ids.length, 2);
        assertEq(ids[0], first);
        assertEq(ids[1], second);
    }

    function test_GetBountiesByStatus_FiltersAndPaginates() public {
        uint256 openId = _createEthBounty(singleWinner, 0);
        uint256 cancelledId = _createEthBounty(singleWinner, 0);
        vm.prank(issuer);
        b.cancelBounty(cancelledId);

        (uint256[] memory openIds, uint256 nextOffset) = b.getBountiesByStatus(Bounty0x.BountyStatus.Open, 0, 10);
        assertEq(openIds.length, 1);
        assertEq(openIds[0], openId);
        assertEq(nextOffset, 2);

        (uint256[] memory cancelledIds,) = b.getBountiesByStatus(Bounty0x.BountyStatus.Cancelled, 0, 10);
        assertEq(cancelledIds.length, 1);
        assertEq(cancelledIds[0], cancelledId);
    }

    function test_GetSubmissions_And_GetSubmissionIdsByHunter() public {
        uint256 bountyId = _createEthBounty(singleWinner, 0);
        uint256 subA = _submit(bountyId, hunterA, 0);
        _submit(bountyId, hunterB, 0);

        Bounty0x.Submission[] memory subs = b.getSubmissions(bountyId);
        assertEq(subs.length, 2);
        assertEq(subs[0].hunter, hunterA);

        uint256[] memory aIds = b.getSubmissionIdsByHunter(bountyId, hunterA);
        assertEq(aIds.length, 1);
        assertEq(aIds[0], subA);
    }

    function test_GetWinners_ReflectsTruncatedArbiterRanking() public {
        uint256 bountyId = _createEthBounty(threeWinners, 0);
        uint256 subA = _submit(bountyId, hunterA, 0);
        uint256 subB = _submit(bountyId, hunterB, 0);
        _submit(bountyId, hunterC, 0);

        _warpToRevealPhase(bountyId);
        _reveal(bountyId, subA, hunterA);
        _reveal(bountyId, subB, hunterB);
        _warpToStale(bountyId);
        b.escalateStale(bountyId);
        vm.prank(arbiter);
        b.resolveDispute(bountyId, _ids(subA, subB));

        (uint32[] memory ids, address[] memory hunters, uint16[] memory bps) = b.getWinners(bountyId);
        assertEq(ids.length, 2);
        assertEq(hunters[0], hunterA);
        assertEq(hunters[1], hunterB);
        assertEq(bps[0], 5_000);
        assertEq(bps[1], 3_500);
    }

    function test_PreviewPayout_MatchesActualSelection() public {
        uint256 bountyId = _createEthBounty(threeWinners, 0);
        uint256 subA = _submit(bountyId, hunterA, 0);
        uint256 subB = _submit(bountyId, hunterB, 0);
        uint256 subC = _submit(bountyId, hunterC, 0);

        _warpToRevealPhase(bountyId);
        _reveal(bountyId, subA, hunterA);
        _reveal(bountyId, subB, hunterB);
        _reveal(bountyId, subC, hunterC);
        _warpToSelectionPhase(bountyId);

        (address[] memory hunters, uint256[] memory poolShares,, uint256 platformFee) =
            b.previewPayout(bountyId, _ids(subA, subB, subC));
        assertEq(hunters[0], hunterA);

        uint256 balBefore = hunterA.balance;
        vm.prank(issuer);
        b.selectWinners(bountyId, _ids(subA, subB, subC));
        assertEq(hunterA.balance - balBefore, poolShares[0]);

        uint256 expectedFee = (10 ether * uint256(FEE_BPS)) / 10_000;
        assertEq(platformFee, expectedFee);
    }

    function test_IsStale() public {
        uint256 bountyId = _createEthBounty(singleWinner, 0);
        _submit(bountyId, hunterA, 0);

        assertFalse(b.isStale(bountyId));
        _warpToStale(bountyId);
        assertTrue(b.isStale(bountyId));
    }
}
