# Tranche performance fees — December 2026

Sets the performance fee per tranche level on the three Apxium strategies, on Base and on XDC AUDD:
Junior 20% (2000), Mezzanine 17% (1700), Senior, shown as Upper Mezzanine, 15% (1500). Fees are in
FULL_PERCENT (10000 = 100%). Every other pool and tranche stays on the global 10%.

Each batch is nine calls of `SystemVariables.setTranchePerformanceFee(address tranche, uint256 fee)`,
which only the Kasu multisig (ROLE_KASU_ADMIN) can make. A fee set in epoch N is charged from epoch N + 1:
executed during epoch 131 (10–17 Dec 2026) the fees apply from epoch 132, which starts 2026-12-17 06:00 UTC.
A fixed-term lock in its term is charged the new fee of its tranche from that epoch as well.

Import each JSON in the Safe Transaction Builder of the matching Safe. After execution run
`tranche-performance-fees-2026-12.check.sh`.

To undo before the start epoch: `clearTranchePerformanceFee(tranche)` for each tranche (same signer).

## Base (chain id 8453)

- Safe (Kasu multisig): `0xC3128d734563E0d034d3ea177129657408C09D35`
- SystemVariables: `0x193Bb02A24F5562b58fEB86550e6f09Bb6c41f69`
- File: `base-tranche-performance-fees-2026-12.json`

| # | Strategy | Level | Tranche | Fee | Calldata |
|---|---|---|---|---|---|
| 1 | Taxation Funding (Tax Pay) | Junior | `0x018eE6de5F5BdC6FEb047Ffda25d69B41CFbBe9D` | 2000 (20%) | `0x85f68349000000000000000000000000018ee6de5f5bdc6feb047ffda25d69b41cfbbe9d00000000000000000000000000000000000000000000000000000000000007d0` |
| 2 | Taxation Funding (Tax Pay) | Mezzanine | `0xe2024d80C5dCc1E2F552F7685B9E957Da3d2817E` | 1700 (17%) | `0x85f68349000000000000000000000000e2024d80c5dcc1e2f552f7685b9e957da3d2817e00000000000000000000000000000000000000000000000000000000000006a4` |
| 3 | Taxation Funding (Tax Pay) | Senior (Upper Mezzanine) | `0x70c5Bc8D18366Fb7C190514dd9BBaff937Fe2F38` | 1500 (15%) | `0x85f6834900000000000000000000000070c5bc8d18366fb7c190514dd9bbaff937fe2f3800000000000000000000000000000000000000000000000000000000000005dc` |
| 4 | Professional Fee Funding | Junior | `0xD29745A57802303c994E5F6CC83E68224989Ae09` | 2000 (20%) | `0x85f68349000000000000000000000000d29745a57802303c994e5f6cc83e68224989ae0900000000000000000000000000000000000000000000000000000000000007d0` |
| 5 | Professional Fee Funding | Mezzanine | `0xD59275cEB52D97aF56c1883188ea8fB5F369e9d8` | 1700 (17%) | `0x85f68349000000000000000000000000d59275ceb52d97af56c1883188ea8fb5f369e9d800000000000000000000000000000000000000000000000000000000000006a4` |
| 6 | Professional Fee Funding | Senior (Upper Mezzanine) | `0x396E79FFbb9aFc503c045b4f88ca7F393557aa59` | 1500 (15%) | `0x85f68349000000000000000000000000396e79ffbb9afc503c045b4f88ca7f393557aa5900000000000000000000000000000000000000000000000000000000000005dc` |
| 7 | Whole Ledger Funding | Junior | `0x413FD1DcdeF10971E087A47d94DA727A974EEF8F` | 2000 (20%) | `0x85f68349000000000000000000000000413fd1dcdef10971e087a47d94da727a974eef8f00000000000000000000000000000000000000000000000000000000000007d0` |
| 8 | Whole Ledger Funding | Mezzanine | `0x493024ec48671B8eeC3737946d7412E437CEE343` | 1700 (17%) | `0x85f68349000000000000000000000000493024ec48671b8eec3737946d7412e437cee34300000000000000000000000000000000000000000000000000000000000006a4` |
| 9 | Whole Ledger Funding | Senior (Upper Mezzanine) | `0xDDF4DbD570024f22FFc235Ae582fC2fB6E4222b8` | 1500 (15%) | `0x85f68349000000000000000000000000ddf4dbd570024f22ffc235ae582fc2fb6e4222b800000000000000000000000000000000000000000000000000000000000005dc` |

## XDC AUDD (chain id 50)

- Safe (Kasu multisig): `0x1E9ed74140DA7B81a1612AA5df33F98Eb5Ea0B4D`
- SystemVariables: `0x34d17c9DD1f31Fb34757DE923EC083601d0eDFFe`
- File: `xdc-audd-tranche-performance-fees-2026-12.json`

| # | Strategy | Level | Tranche | Fee | Calldata |
|---|---|---|---|---|---|
| 1 | Taxation Funding (Tax Pay) | Junior | `0x08271eedcee53c38fAf423CF0A14582dA64C2d4F` | 2000 (20%) | `0x85f6834900000000000000000000000008271eedcee53c38faf423cf0a14582da64c2d4f00000000000000000000000000000000000000000000000000000000000007d0` |
| 2 | Taxation Funding (Tax Pay) | Mezzanine | `0xdd18A8fFDA3d307CA500ED29679876cdace7b91A` | 1700 (17%) | `0x85f68349000000000000000000000000dd18a8ffda3d307ca500ed29679876cdace7b91a00000000000000000000000000000000000000000000000000000000000006a4` |
| 3 | Taxation Funding (Tax Pay) | Senior (Upper Mezzanine) | `0x4e3BBFCC8508e139f7Eb7b2C0a62320558EB8429` | 1500 (15%) | `0x85f683490000000000000000000000004e3bbfcc8508e139f7eb7b2c0a62320558eb842900000000000000000000000000000000000000000000000000000000000005dc` |
| 4 | Whole Ledger Funding | Junior | `0x8AB288DCdA530aDdd731e3C8667B391b211428fD` | 2000 (20%) | `0x85f683490000000000000000000000008ab288dcda530addd731e3c8667b391b211428fd00000000000000000000000000000000000000000000000000000000000007d0` |
| 5 | Whole Ledger Funding | Mezzanine | `0xC4C38826AbEDd417d4931DC78C19388850982bff` | 1700 (17%) | `0x85f68349000000000000000000000000c4c38826abedd417d4931dc78c19388850982bff00000000000000000000000000000000000000000000000000000000000006a4` |
| 6 | Whole Ledger Funding | Senior (Upper Mezzanine) | `0xCa89043ac73Ef444DECac74F6BE16c73E24e1591` | 1500 (15%) | `0x85f68349000000000000000000000000ca89043ac73ef444decac74f6be16c73e24e159100000000000000000000000000000000000000000000000000000000000005dc` |
| 7 | Professional Fee Funding | Junior | `0x28a96CCb218dC3ddEAcf2D025EDc26c870D156Ec` | 2000 (20%) | `0x85f6834900000000000000000000000028a96ccb218dc3ddeacf2d025edc26c870d156ec00000000000000000000000000000000000000000000000000000000000007d0` |
| 8 | Professional Fee Funding | Mezzanine | `0x1B2a9546f276c80f84aD683Ab150B074ABC17EE4` | 1700 (17%) | `0x85f683490000000000000000000000001b2a9546f276c80f84ad683ab150b074abc17ee400000000000000000000000000000000000000000000000000000000000006a4` |
| 9 | Professional Fee Funding | Senior (Upper Mezzanine) | `0x5C7C5AfEfBa74F2EF24BB65D10c52622850DA4Fa` | 1500 (15%) | `0x85f683490000000000000000000000005c7c5afefba74f2ef24bb65d10c52622850da4fa00000000000000000000000000000000000000000000000000000000000005dc` |


## Rehearsal (fork, 2026-12-10)

`test/fork/TranchePerformanceFeeBatchFork.t.sol` reads each JSON from disk and runs its nine transactions as listed
from the impersonated Kasu multisig, then clears epoch 131 and epoch 132 on the live pools (as kasu-clearing does:
the pool's clearing manager, 100% junior override, draw 0), and replays both clearings on a snapshot taken before the
batch. Run:

```bash
FORK=1 FEE_BATCH_BASE_FORK_URL=<base rpc> forge test --mc BaseTranchePerformanceFeeBatchForkTest -vv
FORK=1 FEE_BATCH_XDC_FORK_URL=https://rpc.ankr.com/xdc forge test --mc XdcAuddTranchePerformanceFeeBatchForkTest -vv
```

Forks: Base block 68554963 (public `mainnet.base.org`), XDC block 110216245 (`rpc.ankr.com/xdc`), 10 blocks behind
the head. Result: 3/3 tests pass on each chain.

What is asserted (all passed on both chains):

1. Batch file: chain id and Safe, nine calls, every target is that chain's SystemVariables, calldata built from
   `contractMethod` + `contractInputsValues` equals `setTranchePerformanceFee(tranche, fee)`, each tranche of the three
   pools exactly once with 2000 / 1700 / 1500 by tranche index, every call succeeds and emits
   `TranchePerformanceFeeScheduled(tranche, fee, true, 132)`; the same call from a non-admin reverts.
2. Right after: every fee still 1000 for epoch 131, 2000 / 1700 / 1500 for 132 and later, the pending view reports the
   change from 132; the untouched pool (Base Payment Finance, XDC Designated Purpose) resolves 1000 for 131 and 132.
3. Epoch 131 with the batch: every snapshot and accrual event carries 1000; identical to the run without the batch
   (events, fees, credits, lock results, pool and tranche state, every tranche user's shares).
4. Epoch 132 with the batch: snapshot 2000 / 1700 / 1500 on all nine tranches; base gross = balance x rate, fee =
   gross x fee, tranche balance moved by exactly gross - fee; every fixed-term lock's events equal a wei-exact replay
   of `_applyFixedRateInterests` (ERC4626 rounding, offset 12), fee = |gross| x fee with the sign, and the lock's
   result for the epoch = fixed gross x (1 - tranche fee) within 3 units of the token (observed 0 to 2); fees owed +
   fees paid moved by exactly the sum of the accrual fees.
5. Counterfactual: per tranche, credit without - credit with = fee with - fee without; fees owed, user owed, cash,
   pool supply, tranche balances and supplies, lock shares and every tranche user's shares differ by exactly what the
   fee difference explains; the untouched pool is identical with and without.

Epoch 132, lenders' credit per tranche (base step; token units, with the batch / without):

| Chain | Pool | Level | Balance | Gross | Fee new / 10% | Credit new / 10% |
|---|---|---|---|---|---|---|
| Base | Tax Pay | Junior | 412,081.97 | 1,573.43 | 314.69 / 157.34 | 1,258.74 / 1,416.08 |
| Base | Tax Pay | Mezzanine | 217,065.32 | 618.31 | 105.11 / 61.83 | 513.20 / 556.48 |
| Base | Tax Pay | Senior | 2,623,989.77 | 6,597.51 | 989.63 / 659.75 | 5,607.89 / 5,937.76 |
| Base | Professional Fee | Junior | 87,830.56 | 250.19 | 50.04 / 25.02 | 200.15 / 225.17 |
| Base | Professional Fee | Mezzanine | 562,458.46 | 1,414.19 | 240.41 / 141.42 | 1,173.78 / 1,272.77 |
| Base | Professional Fee | Senior | 526,872.90 | 1,145.58 | 171.84 / 114.56 | 973.74 / 1,031.02 |
| Base | Whole Ledger | Mezzanine | 598,410.37 | 1,504.59 | 255.78 / 150.46 | 1,248.81 / 1,354.13 |
| XDC AUDD | Tax Pay | Junior | 100,343.64 | 383.14 | 76.63 / 38.31 | 306.51 / 344.82 |
| XDC AUDD | Tax Pay | Mezzanine | 633,313.23 | 1,804.00 | 306.68 / 180.40 | 1,497.32 / 1,623.60 |
| XDC AUDD | Tax Pay | Senior | 2,149,084.88 | 5,403.46 | 810.52 / 540.35 | 4,592.94 / 4,863.11 |
| XDC AUDD | Whole Ledger | Junior | 211,649.80 | 740.84 | 148.17 / 74.08 | 592.67 / 666.75 |
| XDC AUDD | Whole Ledger | Mezzanine | 1,672,376.04 | 4,204.87 | 714.83 / 420.49 | 3,490.04 / 3,784.38 |

Base Whole Ledger Junior and Senior hold 0.000001 each (no interest); XDC Whole Ledger Senior and every XDC
Professional Fee tranche are empty.

Epoch 132, fixed-term locks (all are top-ups: fixed rate above the tranche rate; the lock's result is its whole yield
for the epoch, base plus top-up, with the batch / without):

| Chain | Pool | Lock | Level | Ends | Value | Top-up fee new / 10% | Lock result new / 10% |
|---|---|---|---|---|---|---|---|
| Base | Tax Pay | 6 | Senior | 135 | 429,533.93 | 21.53 / 14.36 | 1,040.00 / 1,101.18 |
| Base | Tax Pay | 4 | Senior | 134 | 394,817.37 | 19.79 / 13.20 | 955.95 / 1,012.18 |
| Base | Tax Pay | 9 | Senior | 144 | 384,213.75 | 9.67 / 6.45 | 875.93 / 927.46 |
| Base | Tax Pay | 2 | Senior | 132 | 173,853.76 | 8.72 / 5.81 | 420.94 / 445.70 |
| Base | Tax Pay | 10 | Senior | 156 | 53,525.21 | 2.68 / 1.79 | 129.60 / 137.22 |
| Base | Tax Pay | 5 | Senior | 135 | 928.98 | 0.05 / 0.03 | 2.25 / 2.38 |
| Base | Whole Ledger | 0 | Mezzanine | 142 | 330,151.38 | 4.72 / 2.78 | 712.03 / 772.08 |
| Base | Whole Ledger | 1 | Mezzanine | 152 | 252,647.71 | 3.61 / 2.12 | 544.88 / 590.83 |
| XDC AUDD | Tax Pay | 0 | Senior | 148 | 1,093,751.26 | 54.83 / 36.55 | 2,648.23 / 2,804.01 |
| XDC AUDD | Tax Pay | 2 | Senior | 165 | 785,374.01 | 39.37 / 26.25 | 1,901.58 / 2,013.43 |
| XDC AUDD | Tax Pay | 1 | Senior | 153 | 269,959.60 | 13.53 / 9.02 | 653.64 / 692.08 |
| XDC AUDD | Whole Ledger | 0 | Mezzanine | 182 | 300,769.10 | 17.09 / 10.05 | 711.10 / 771.07 |

Fees booked in epoch 132 (new / 10%): Base Tax Pay 1,471.87 / 920.55, Professional Fee 462.29 / 281.00, Whole Ledger
264.11 / 155.36; XDC AUDD Tax Pay 1,301.56 / 830.88, Whole Ledger 880.08 / 504.62. No pool had free funds, so every
fee stays owed (`feesOwedAmount`), none is paid out in the clearing.

Live state worth knowing: Base Payment Finance is two clearings behind (next clearing epoch 129 on 2026-12-10; the
rehearsal clears 129 and 130 late first). Base Tax Pay lock 0 ends in epoch 131 and lock 2 in epoch 132, both with a
withdrawal requested: lock 2's last epoch is charged the new 15%.
