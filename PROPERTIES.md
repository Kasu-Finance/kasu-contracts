# Kasu lending protocol: fuzz properties

Suite: `test/fizz/` (Medusa/Echidna entry `FuzzTester`, Foundry replay `FoundryTester`).
System under test: one Base (full) deployment built exactly as `test/unit/_utils/LendingPoolTestUtils.sol`,
one 3-tranche pool (junior / mezzanine / senior, ratios 10/20/70), two fixed-term configs (mezzanine at a
premium, senior at a discount), four lenders, KSU locking with fee distribution, a blocklisting stablecoin mock.

Guarantee tags: `SHOULD-HOLD` = exact accounting identity or documented behaviour; `EXPLORATORY` = inferred
design expectation. Expected outcome from the audit: HOLD or BREAK.

## Tranche share accounting

- [x] **GL-01** SHOULD-HOLD, expect HOLD. For every tranche, the sum of `userActiveShares` over all lenders equals `totalSupply()` (X-1).
- [x] **GL-02** SHOULD-HOLD, expect BREAK. The tranche user list contains exactly the lenders with `userActiveShares > 0` (zero-share redeem / forced withdrawal removes another lender; audit H-21/H-30).
- [x] **GL-03** SHOULD-HOLD, expect BREAK. UserManager's active-tranche count of each lender equals the number of tranches in which it holds shares (checked only while `reinitialize` was never called).

## Pool token and cash

- [x] **GL-04** SHOULD-HOLD, expect HOLD. Pool token supply = first-loss capital + sum of tranche balances; the pool holds exactly FLC of its own token (I-2).
- [x] **GL-05** SHOULD-HOLD, expect HOLD. Pool stablecoin balance >= pool token supply - userOwedAmount (I-1).

## Pending pool

- [x] **GL-06** SHOULD-HOLD, expect HOLD. `totalPendingDepositAmount` = sum of live deposit-NFT amounts, and the PendingPool holds at least that much cash (I-3).
- [x] **GL-07** SHOULD-HOLD, expect HOLD. PendingPool tranche shares = sum of live withdrawal-NFT shares per tranche (I-5).
- [x] **GL-22** SHOULD-HOLD, expect HOLD. After an in-window clearing of epoch E ends, no deposit request of epoch <= E remains (request iteration never skips one; H-13).

## Fixed-term deposits

- [x] **GL-08** SHOULD-HOLD, expect HOLD. FixedTermDeposit holds exactly the sum of live lock shares per tranche, and every listed id is live (I-6/I-7).
- [x] **GL-09** EXPLORATORY, expect BREAK. No fixed-term lock of zero shares can be created.
- [x] **GL-10** SHOULD-HOLD, expect BREAK. A stopped pool books no interest or fees (`userOwedAmount + feesOwedAmount` stays 0 after stop).
- [x] **GL-11** SHOULD-HOLD, expect BREAK. No fixed-term lock can be opened in a stopped pool.
- [x] **GL-12** EXPLORATORY, expect BREAK. The fixed rate is not applied for the epoch in which a lock was made (manual locks).

## Clearing liveness and step-4 budget

- [x] **GL-13** SHOULD-HOLD, expect BREAK. A single recipient whose transfer reverts (blocklisted) cannot make clearing revert.
- [x] **GL-14** SHOULD-HOLD, expect BREAK. Once step 3 has fixed the draw, the step-5 draw never reverts with `DrawAmountCantBeGreaterThanAvailableAmount`.
- [x] **GL-15** SHOULD-HOLD, expect BREAK. Step 4 pays withdrawals within the step-3 accepted withdrawal amount (I-23/E-5).
- [x] **GL-16** SHOULD-HOLD, expect BREAK. Clearing never reverts with a Solidity panic (K-1 count underflow).
- [x] **GL-17** SHOULD-HOLD, expect BREAK. A lender's full exit (withdrawal request, forced withdrawal, forced accept) never reverts with a panic (K-1).
- [x] **GL-18** EXPLORATORY, expect HOLD. Clearing reverts only with known input/configuration errors.
- [x] **GL-33** EXPLORATORY, expect HOLD (audit Lead only). A pending loss-token mint does not make clearing revert (step 4 mints pending tokens itself).

## Losses

- [x] **GL-19** SHOULD-HOLD, expect HOLD. Loss waterfall: first-loss capital is exhausted first, then tranche 0 (junior) upward (E-4).
- [x] **GL-20** SHOULD-HOLD, expect HOLD. Once minting completes, each lender's loss tokens equal its active shares at registration, and they sum to `totalLossShares` (I-13/H-21).
- [x] **GL-21** SHOULD-HOLD, expect HOLD. Per loss: claimed <= recovered <= loss amount (I-13).

## Lender value and fees

- [x] **GL-23** SHOULD-HOLD, expect HOLD. No lender is paid by the pool more than its accepted deposits plus the interest credited to it (signed, incl. fixed-term diffs), plus rounding slack.
- [x] **GL-24** SHOULD-HOLD, expect HOLD. `feesOwed + fees paid` = fees booked in clearing; booked fees <= performance fee x gross interest (E-3).
- [x] **GL-31** SHOULD-HOLD, expect HOLD. FeeManager holds at least the unclaimed protocol fees (I-10).
- [x] **GL-32** SHOULD-HOLD, expect HOLD. A tranche's share price never falls during clearing.

## KSU locking fee distribution

- [x] **GL-25** SHOULD-HOLD, expect BREAK. The sum of claimable fees <= stablecoin held by KSULocking (7a).
- [x] **GL-26** SHOULD-HOLD, expect BREAK. Fees paid out + claimable <= fees received (7a, E-6).
- [x] **GL-27** HOLD (re-expressed in S-final). At every ecosystem fee emission at least 1 rKSU of fee shares is active, measured by the token tap when the fee reaches KSULocking (7b).
- [x] **GL-28** HOLD (re-expressed in S-final). A lender credited by an emission has held rKSU since at least `FEE_WARMUP_PERIOD` before it: no just-in-time capture, keyed on the emission time (a late clearing may pay an older epoch's fee to a lock that matured before it ran) (7c).
- [x] **GL-29** SHOULD-HOLD, expect HOLD. `eligibleRKSUForFees` = sum of rKSU of fee-enabled users (I-8).
- [x] **GL-30** SHOULD-HOLD, expect HOLD. `userTotalDeposits` = sum of lock amounts; KSU held >= sum of deposits (I-9).
