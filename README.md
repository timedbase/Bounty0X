# Bounty0x

A task-bounty marketplace smart contract. An issuer funds a bounty (in native ETH or a
whitelisted ERC20) with a ranked prize split decided up front (e.g. 50% / 35% / 15% for 1st /
2nd / 3rd place). Hunters commit to a submission with only a hash while the bounty is open, then
reveal the actual work after the deadline — so nobody can see and copy another hunter's
submission before it's too late to resubmit. Once reveals are in, the issuer's act of ranking the
winners pays them out immediately, in the same transaction. An arbiter role steps in if an issuer
goes silent, so funds can never be stuck forever behind an unresponsive issuer.

Built with [Foundry](https://book.getfoundry.sh/) and OpenZeppelin Contracts v5.

## Contract

[`src/Bounty0x.sol`](src/Bounty0x.sol)

### Lifecycle

```
Open ──submitWork (commit)──▶ Open ──revealWork──▶ Open ──selectWinners──▶ Released
  │                                                                          (pays out immediately)
  ├──cancelBounty()──▶ Cancelled
  └──escalateStale() (post-deadline, issuer never selected)──▶ Disputed ──resolveDispute()──▶ Released / Cancelled
```

- **Open** — accepting submissions (commits) until `submissionDeadline`, then reveals until
  `submissionDeadline + REVEAL_WINDOW`, then the issuer has until
  `submissionDeadline + WINNER_SELECTION_GRACE_PERIOD` to call `selectWinners`.
- **Disputed** — issuer missed the selection window; escalated to the `arbiter`, whose ruling
  (`resolveDispute`) is final and pays out or refunds immediately. This is the *only* dispute path
  — there is no way to contest a winner selection the issuer already made, since selecting winners
  pays them out in the same transaction.
- **Released** — reward paid out to the ranked winners (and every non-flagged submission fee
  refunded), in the same transaction as `selectWinners` or `resolveDispute`.
- **Cancelled** — reward pool returned to the issuer (self-cancel, or an arbiter-ordered refund).

### Key design points

- **Commit-reveal submissions.** `submitWork(bountyId, commitHash)` only records a hash —
  `commitHash = keccak256(abi.encodePacked(hunter, workHash, uri, salt))` computed off-chain with a
  secret salt. The actual work is only exposed via `revealWork`, which is only callable *after*
  `submissionDeadline` (so nobody can see and resubmit someone else's work while commits are still
  open) and within `REVEAL_WINDOW` (3 days) after it. `selectWinners` can only award revealed
  submissions and can only run once `REVEAL_WINDOW` has fully closed.

- **Selecting winners pays them out immediately.** There's no separate "release" step or dispute
  window on a winner selection — `selectWinners` is issuer-only, and the moment the issuer ranks
  the winners, the transaction sends them their share of the reward pool and refunds every other
  submission's still-Held anti-spam fee (winners get their own fee refunded too, on top of their
  prize). This loop over all submissions is unbounded, so an extremely high submission count could
  make it too expensive to fit in a block — acceptable for typical bounty volumes.

- **Ranked multi-winner payouts.** `allocationBps` is a basis-points split set at creation (must
  sum to exactly 10,000, e.g. `[5000, 3500, 1500]`). Payout is renormalized over whichever winners
  actually get recorded, so an arbiter can award fewer prizes than configured (e.g. if one
  submission was never revealed or turns out to be invalid) while still distributing 100% of the
  pool. The lowest-ranked paid winner absorbs integer-division dust so no wei is stranded in the
  contract.

- **Optional anti-spam submission fee.** A bounty can require hunters to pay a small ETH fee to
  submit. The issuer can flag a submission as spam any time before `selectWinners` runs, forfeiting
  its fee into an ETH bonus split across the eventual winners instead of refunding it to the
  hunter — a flagged submission also can't later be selected as a winner. Flagging is impossible
  once winners are selected; at that point every non-flagged Held fee is refunded automatically.

- **Non-refundable, flat bounty creation fee.** `bountyCreationFee` is charged in ETH at
  `createBounty` and forwarded straight to `treasury` — separate from the reward pool and from the
  anti-spam fee, and never returned by cancellation or an arbiter-ordered refund.

- **Stale-issuer safety valve.** If the issuer doesn't call `selectWinners` within
  `WINNER_SELECTION_GRACE_PERIOD` (14 days) after `submissionDeadline`, anyone can call
  `escalateStale()`, which moves the bounty to `Disputed` for the arbiter to resolve. The
  `StaleEscalated` event is the on-chain signal for an off-chain process to attempt to contact the
  issuer before the arbiter rules.

- **Anti-rug edit lock.** Once a bounty has `EDIT_LOCK_THRESHOLD` (5) submissions, the issuer can
  no longer `cancelBounty`, `updateDeadline`, or `updateAllocation` — hunters who've already
  invested effort against the advertised terms can't have the deal changed under them.
  `updateMetadata` (the off-chain task description reference) carries no such lock since it has no
  economic effect.

- **Query surface for indexer-free frontends.** `getBountiesByIssuer`, paginated
  `getBountiesByStatus`, `getSubmissions`, `getSubmissionIdsByHunter`, `getWinners`, and
  `previewPayout` (which reuses the exact payout-split math `selectWinners` uses, against a
  hypothetical ranking) let a UI browse and render bounty state directly from the contract.

### Roles

| Role        | Powers                                                                 |
|-------------|-------------------------------------------------------------------------|
| `owner`     | Whitelist ERC20 tokens, set platform fee / creation fee / arbiter / treasury, pause/unpause |
| `arbiter`   | Resolve stale-escalated bounties (final, immediate ruling) |
| issuer      | Create/fund bounties, select winners (pays out), flag spam, cancel, edit deadline/allocation/metadata (while unlocked) |
| hunter      | Commit and reveal work, reclaim anti-spam fees on a cancelled/disputed bounty |

## Usage

### Build

```shell
forge build
```

### Test

```shell
forge test
```

### Format

```shell
forge fmt
```

### Gas snapshots

```shell
forge snapshot
```

### Local node

```shell
anvil
```

## Project layout

```
src/Bounty0x.sol       — the contract
test/Bounty0x.t.sol    — Foundry test suite
foundry.toml           — solc 0.8.26, optimizer + via_ir enabled (struct-heavy functions need it)
remappings.txt         — @openzeppelin/contracts/ and forge-std/ import paths
```
