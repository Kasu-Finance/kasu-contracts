// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "forge-std/Test.sol";
import "../../../src/core/clearing/AcceptedRequestsExecution.sol";
import "../../../src/core/interfaces/clearing/IClearingStepsData.sol";
import "../../../src/core/interfaces/lendingPool/IPendingPool.sol";
import "../../../src/core/lendingPool/UserRequestIds.sol";

/// @dev Tranche mock with a configurable share price (assets = shares * num / den, both conversions round down)
/// that can drift up while step 4 runs, as ERC4626 rounding does in the real tranche.
contract PricedTrancheMock {
    uint256 public num = 1;
    uint256 public den = 1;

    function setPrice(uint256 num_, uint256 den_) external {
        num = num_;
        den = den_;
    }

    function convertToAssets(uint256 shares) external view returns (uint256) {
        return shares * num / den;
    }

    function convertToShares(uint256 assets) external view returns (uint256) {
        return assets * den / num;
    }

    function isPendingLossMint() external pure returns (bool) {
        return false;
    }
}

/// @dev Concrete step-4 harness: requests and step-2/3 clearing data are planted directly; accepted and rejected
/// amounts are recorded instead of moving funds.
contract Step4Harness is AcceptedRequestsExecution {
    uint256[] internal _pendingIds;
    mapping(uint256 => DepositNftDetails) internal _deposits;
    mapping(uint256 => WithdrawalNftDetails) internal _withdrawals;
    address[] internal _tranches;
    ClearingData internal _cd;

    // recorded results
    mapping(uint256 => uint256) public acceptedDepositPerTranche; // target tranche index => amount
    mapping(uint256 => uint256) public acceptedPerRequest; // dNft => amount
    mapping(uint256 => mapping(uint256 => uint256)) public acceptedPerRequestTranche; // dNft => tranche index => amount
    mapping(uint256 => uint256) public rejectedAmount; // dNft => refunded amount
    mapping(uint256 => uint256) public rejectCount;
    uint256 public withdrawalAssetsPaid;
    mapping(uint256 => uint256) public acceptedSharesPerRequest;
    uint256 public driftNumPerAccept; // share price drift after every withdrawal accept

    function setTranches(address[] memory tranches_) external {
        _tranches = tranches_;
    }

    function setDrift(uint256 drift) external {
        driftNumPerAccept = drift;
    }

    function setDepositData(uint256[][] memory requested, uint256[][][] memory accepted) external {
        _cd.pendingDeposits.tranchePriorityDepositsAmounts = requested;
        _cd.tranchePriorityDepositsAccepted = accepted;
    }

    function setWithdrawalData(uint256[] memory requested, uint256[] memory accepted) external {
        _cd.pendingWithdrawals.priorityWithdrawalAmounts = requested;
        _cd.acceptedPriorityWithdrawalAmounts = accepted;
    }

    function setTotalRequests(uint256 n) external {
        _cd.totalPendingRequestsToProcess = n;
    }

    function addDeposit(uint256 id, DepositNftDetails memory d) external {
        _pendingIds.push(id);
        _deposits[id] = d;
    }

    function addWithdrawal(uint256 id, WithdrawalNftDetails memory w) external {
        _pendingIds.push(id);
        _withdrawals[id] = w;
    }

    function _totalPendingRequests() internal view override returns (uint256) {
        return _pendingIds.length;
    }

    function _pendingRequestIdByIndex(uint256 index) internal view override returns (uint256) {
        return _pendingIds[index];
    }

    function _pendingRequestOwner(uint256) internal pure override returns (address) {
        return address(0);
    }

    function trancheDepositNftDetails(uint256 id) public view override returns (DepositNftDetails memory) {
        return _deposits[id];
    }

    function trancheWithdrawalNftDetails(uint256 id) public view override returns (WithdrawalNftDetails memory) {
        return _withdrawals[id];
    }

    function _lendingPoolTranches() internal view override returns (address[] memory) {
        return _tranches;
    }

    function _trancheIndex(address[] memory tranches, address tranche) internal pure override returns (uint256) {
        for (uint256 i; i < tranches.length; ++i) {
            if (tranches[i] == tranche) return i;
        }
        revert("unknown tranche");
    }

    function _trancheAddress(address[] memory tranches, uint256 index) internal pure override returns (address) {
        return tranches[index];
    }

    function _acceptDepositRequest(uint256 id, address tranche, uint256 amount) internal override {
        require(amount > 0, "zero accept");
        DepositNftDetails storage d = _deposits[id];
        require(d.assetAmount >= amount, "accept > request left");
        d.assetAmount -= amount;
        uint256 k = _trancheIndex(_tranches, tranche);
        acceptedDepositPerTranche[k] += amount;
        acceptedPerRequest[id] += amount;
        acceptedPerRequestTranche[id][k] += amount;
    }

    function _rejectDepositRequest(uint256 id) internal override {
        rejectedAmount[id] += _deposits[id].assetAmount;
        _deposits[id].assetAmount = 0;
        ++rejectCount[id];
    }

    function _acceptWithdrawalRequest(uint256 id, uint256 shares) internal override {
        WithdrawalNftDetails storage w = _withdrawals[id];
        require(w.sharesAmount >= shares, "accept > request left");
        w.sharesAmount -= shares;
        PricedTrancheMock tranche = PricedTrancheMock(w.tranche);
        withdrawalAssetsPaid += tranche.convertToAssets(shares);
        acceptedSharesPerRequest[id] += shares;
        if (driftNumPerAccept > 0) tranche.setPrice(tranche.num() + driftNumPerAccept, tranche.den());
    }

    function _clearingDataStorage(uint256) internal view override returns (ClearingData storage) {
        return _cd;
    }

    function _clearingDataMemory(uint256) internal view override returns (ClearingData memory) {
        return _cd;
    }

    function _onlyClearingCoordinator() internal pure override {}

    function depositLeft(uint256 id) external view returns (uint256) {
        return _deposits[id].assetAmount;
    }
}

/// @notice F3 — step 4 never pays more than step 3 accepted, and accepts exactly the step-3 deposit amounts.
contract ClearingStep4BudgetTest is Test {
    uint256 internal constant N_TRANCHES = 3;
    uint256 internal constant N_PRIORITIES = 2;

    Step4Harness internal harness;
    address[] internal tranches;

    function setUp() public {
        harness = new Step4Harness();
        for (uint256 i; i < N_TRANCHES; ++i) {
            tranches.push(address(new PricedTrancheMock()));
        }
        harness.setTranches(tranches);
    }

    function _runAll(uint256 n, uint256 batchSeed) internal {
        for (uint256 r; r < 4 * n + 4; ++r) {
            if (harness.acceptedRequestsExecutionPerEpochStatus(0) == TaskStatus.ENDED) return;
            uint256 batch = 1 + uint256(keccak256(abi.encode(batchSeed, r))) % 4;
            harness.executeAcceptedRequestsBatch(0, batch);
        }
        assertEq(uint8(harness.acceptedRequestsExecutionPerEpochStatus(0)), uint8(TaskStatus.ENDED), "step 4 ended");
    }

    // ――――――――――――――――――――――――――― deposits ―――――――――――――――――――――――――――

    struct DepositCase {
        uint256 requestTranche;
        uint8 priority;
        uint256 amount;
        uint256 id;
    }

    /// @dev Builds random deposit requests and a step-3 result that accepts at most the requested amount per group.
    function _setUpDeposits(uint256 seed, uint256 n)
        internal
        returns (DepositCase[] memory cases, uint256[][] memory requested, uint256[][][] memory accepted)
    {
        cases = new DepositCase[](n);
        requested = new uint256[][](N_TRANCHES);
        accepted = new uint256[][][](N_TRANCHES);
        for (uint256 i; i < N_TRANCHES; ++i) {
            requested[i] = new uint256[](N_PRIORITIES);
            accepted[i] = new uint256[][](N_PRIORITIES);
            for (uint256 j; j < N_PRIORITIES; ++j) {
                accepted[i][j] = new uint256[](N_TRANCHES);
            }
        }

        for (uint256 r; r < n; ++r) {
            uint256 s = uint256(keccak256(abi.encode(seed, "d", r)));
            DepositCase memory c;
            c.requestTranche = s % N_TRANCHES;
            c.priority = uint8((s >> 8) % N_PRIORITIES);
            // mix dust and large amounts
            c.amount = (s >> 16) % 4 == 0 ? 1 + (s >> 24) % 7 : 1 + (s >> 24) % 1e12;
            c.id = UserRequestIds.composeDepositId(tranches[c.requestTranche], r + 1);
            cases[r] = c;
            requested[c.requestTranche][c.priority] += c.amount;
            harness.addDeposit(c.id, DepositNftDetails(c.amount, tranches[c.requestTranche], 0, c.priority));
        }

        // step 3: each group accepts a random part of its request, spread over its own and higher tranches
        for (uint256 i; i < N_TRANCHES; ++i) {
            for (uint256 j; j < N_PRIORITIES; ++j) {
                uint256 left = requested[i][j];
                uint256 s = uint256(keccak256(abi.encode(seed, "a", i, j)));
                uint256 total = s % 3 == 0 ? left : left * ((s >> 8) % 101) / 100;
                for (uint256 k = i; k < N_TRANCHES && total > 0; ++k) {
                    uint256 part = k == N_TRANCHES - 1 ? total : total * ((s >> (16 + 8 * k)) % 101) / 100;
                    accepted[i][j][k] = part;
                    total -= part;
                }
            }
        }

        harness.setDepositData(requested, accepted);
        harness.setTotalRequests(n);
    }

    /// @dev Property: per group and target tranche, step 4 accepts exactly the step-3 amount; no request is
    /// accepted for more than it asked, each request's total is within one unit of its pro-rata share, its split
    /// over the target tranches is within a few units of pro-rata, and the rest is refunded.
    /// forge-config: default.fuzz.runs = 2000
    /// forge-config: fuzz.fuzz.runs = 2000
    function testFuzz_deposits_acceptExactlyStep3(uint256 seed, uint8 nRaw) public {
        uint256 n = 1 + uint256(nRaw) % 24;
        (DepositCase[] memory cases, uint256[][] memory requested, uint256[][][] memory accepted) =
            _setUpDeposits(seed, n);

        _runAll(n, seed);

        // exact per target tranche (sums over all groups)
        for (uint256 k; k < N_TRANCHES; ++k) {
            uint256 planned;
            for (uint256 i; i < N_TRANCHES; ++i) {
                for (uint256 j; j < N_PRIORITIES; ++j) {
                    planned += accepted[i][j][k];
                }
            }
            assertEq(harness.acceptedDepositPerTranche(k), planned, "tranche accepted != step 3");
        }

        for (uint256 r; r < n; ++r) {
            DepositCase memory c = cases[r];
            uint256 groupAccepted;
            for (uint256 k; k < N_TRANCHES; ++k) {
                groupAccepted += accepted[c.requestTranche][c.priority][k];
            }
            uint256 got = harness.acceptedPerRequest(c.id);
            uint256 proRataFloor = groupAccepted * c.amount / requested[c.requestTranche][c.priority];

            assertLe(got, c.amount, "accepted more than requested");
            assertLe(got, proRataFloor + 1, "more than pro-rata + 1");
            assertGe(got + 1, proRataFloor, "less than pro-rata - 1");
            assertEq(got + harness.rejectedAmount(c.id), c.amount, "accepted + refunded != request");
            assertEq(harness.rejectCount(c.id), got < c.amount ? 1 : 0, "refund iff not fully accepted");

            // per tranche split stays near pro-rata
            for (uint256 k = c.requestTranche; k < N_TRANCHES; ++k) {
                uint256 trancheProRata =
                    accepted[c.requestTranche][c.priority][k] * c.amount / requested[c.requestTranche][c.priority];
                uint256 gotK = harness.acceptedPerRequestTranche(c.id, k);
                assertLe(gotK, trancheProRata + N_TRANCHES + 1, "tranche split above pro-rata");
                assertGe(gotK + N_TRANCHES + 1, trancheProRata, "tranche split below pro-rata");
            }
        }
    }

    /// @dev Fully accepted group: every request is accepted in full, nobody is refunded.
    function test_deposits_fullyAcceptedGroupNoRefund() public {
        uint256[3] memory amounts = [uint256(1), 3, 1_000_000];
        uint256[][] memory requested = new uint256[][](N_TRANCHES);
        uint256[][][] memory accepted = new uint256[][][](N_TRANCHES);
        for (uint256 i; i < N_TRANCHES; ++i) {
            requested[i] = new uint256[](1);
            accepted[i] = new uint256[][](1);
            accepted[i][0] = new uint256[](N_TRANCHES);
        }
        uint256 total = amounts[0] + amounts[1] + amounts[2];
        requested[0][0] = total;
        // junior group spills: 10% junior, 20% mezzanine, rest senior
        accepted[0][0][0] = total / 10;
        accepted[0][0][1] = total / 5;
        accepted[0][0][2] = total - total / 10 - total / 5;
        for (uint256 r; r < 3; ++r) {
            harness.addDeposit(
                UserRequestIds.composeDepositId(tranches[0], r + 1), DepositNftDetails(amounts[r], tranches[0], 0, 0)
            );
        }
        harness.setDepositData(requested, accepted);
        harness.setTotalRequests(3);

        _runAll(3, 7);

        for (uint256 r; r < 3; ++r) {
            uint256 id = UserRequestIds.composeDepositId(tranches[0], r + 1);
            assertEq(harness.acceptedPerRequest(id), amounts[r], "fully accepted");
            assertEq(harness.rejectCount(id), 0, "no refund");
        }
        assertEq(harness.acceptedDepositPerTranche(0), accepted[0][0][0]);
        assertEq(harness.acceptedDepositPerTranche(1), accepted[0][0][1]);
        assertEq(harness.acceptedDepositPerTranche(2), accepted[0][0][2]);
    }

    /// @dev Regression for the lead `deposit-round-up-over-accept`: with the old per-request round-up, three
    /// requests of 1 unit each in a group accepted 1 of 3 units all rounded up and 3 units were accepted.
    function test_deposits_partialGroupNeverOverAccepts() public {
        uint256[][] memory requested = new uint256[][](N_TRANCHES);
        uint256[][][] memory accepted = new uint256[][][](N_TRANCHES);
        for (uint256 i; i < N_TRANCHES; ++i) {
            requested[i] = new uint256[](1);
            accepted[i] = new uint256[][](1);
            accepted[i][0] = new uint256[](N_TRANCHES);
        }
        requested[2][0] = 3;
        accepted[2][0][2] = 1;
        for (uint256 r; r < 3; ++r) {
            harness.addDeposit(
                UserRequestIds.composeDepositId(tranches[2], r + 1), DepositNftDetails(1, tranches[2], 0, 0)
            );
        }
        harness.setDepositData(requested, accepted);
        harness.setTotalRequests(3);

        harness.executeAcceptedRequestsBatch(0, 3);

        assertEq(harness.acceptedDepositPerTranche(2), 1, "exactly the step-3 amount");
        uint256 refunded;
        for (uint256 r; r < 3; ++r) {
            refunded += harness.rejectedAmount(UserRequestIds.composeDepositId(tranches[2], r + 1));
        }
        assertEq(refunded, 2, "the rest is refunded");
    }

    /// @dev Nothing accepted for a group: every request is refunded in full and nothing is accepted.
    function test_deposits_nothingAcceptedAllRefunded() public {
        uint256[][] memory requested = new uint256[][](N_TRANCHES);
        uint256[][][] memory accepted = new uint256[][][](N_TRANCHES);
        for (uint256 i; i < N_TRANCHES; ++i) {
            requested[i] = new uint256[](1);
            accepted[i] = new uint256[][](1);
            accepted[i][0] = new uint256[](N_TRANCHES);
        }
        requested[1][0] = 500;
        harness.addDeposit(UserRequestIds.composeDepositId(tranches[1], 1), DepositNftDetails(200, tranches[1], 0, 0));
        harness.addDeposit(UserRequestIds.composeDepositId(tranches[1], 2), DepositNftDetails(300, tranches[1], 0, 0));
        harness.setDepositData(requested, accepted);
        harness.setTotalRequests(2);

        harness.executeAcceptedRequestsBatch(0, 2);

        assertEq(harness.rejectedAmount(UserRequestIds.composeDepositId(tranches[1], 1)), 200);
        assertEq(harness.rejectedAmount(UserRequestIds.composeDepositId(tranches[1], 2)), 300);
        assertEq(harness.acceptedDepositPerTranche(1), 0);
    }

    // ――――――――――――――――――――――――――― withdrawals ―――――――――――――――――――――――――――

    /// @dev Regression (GL-14/15/18): the share price drifts up between step 2 and the payouts (ERC4626 rounding),
    /// which made the pro-rata payouts of a fully accepted priority exceed the step-3 amount.
    function test_withdrawals_priceDriftCannotOverpay() public {
        PricedTrancheMock tranche = PricedTrancheMock(tranches[0]);
        tranche.setPrice(1_000_001, 1_000_000);

        uint256[] memory shares = new uint256[](3);
        shares[0] = 3_000_000;
        shares[1] = 5_000_000;
        shares[2] = 7_000_000;
        uint256 totalShares = shares[0] + shares[1] + shares[2];
        uint256 budget = tranche.convertToAssets(totalShares); // step 2/3: everything accepted

        uint256[] memory requested = new uint256[](1);
        requested[0] = budget;
        uint256[] memory acceptedAmounts = new uint256[](1);
        acceptedAmounts[0] = budget;
        harness.setWithdrawalData(requested, acceptedAmounts);
        for (uint256 r; r < 3; ++r) {
            harness.addWithdrawal(
                UserRequestIds.composeWithdrawalId(address(tranche), r + 1),
                WithdrawalNftDetails(shares[r], address(tranche), 0, 0, RequestedFrom.USER)
            );
        }
        harness.setTotalRequests(3);
        harness.setDrift(1); // price rises by 1e-6 after each payout

        harness.executeAcceptedRequestsBatch(0, 3);

        assertLe(harness.withdrawalAssetsPaid(), budget, "paid more than step 3 accepted");
        assertGe(harness.withdrawalAssetsPaid() + 3, budget, "shorted by more than dust");
    }

    /// @dev Property: for random requests, prices, acceptance and drift, the asset value paid per priority never
    /// exceeds the step-3 amount, no request gets more than its pro-rata shares, and the payouts fall short of the
    /// budget by rounding dust only.
    /// forge-config: default.fuzz.runs = 2000
    /// forge-config: fuzz.fuzz.runs = 2000
    function testFuzz_withdrawals_neverExceedBudget(uint256 seed, uint8 nRaw, uint16 drift, uint8 pct) public {
        uint256 n = 1 + uint256(nRaw) % 16;
        uint256 acceptPct = uint256(pct) % 101;
        for (uint256 i; i < N_TRANCHES; ++i) {
            uint256 s = uint256(keccak256(abi.encode(seed, "p", i)));
            PricedTrancheMock(tranches[i]).setPrice(1e6 + s % 1e6, 1e18); // assets per 1e12 shares in [1, 2)
        }

        uint256[] memory requested = new uint256[](N_PRIORITIES);
        uint256[][] memory sharesPerPriorityTranche = new uint256[][](N_PRIORITIES);
        for (uint256 j; j < N_PRIORITIES; ++j) {
            sharesPerPriorityTranche[j] = new uint256[](N_TRANCHES);
        }
        uint256[] memory ids = new uint256[](n);
        uint256[] memory requestShares = new uint256[](n);
        uint8[] memory priorities = new uint8[](n);
        for (uint256 r; r < n; ++r) {
            uint256 s = uint256(keccak256(abi.encode(seed, "w", r)));
            uint256 k = s % N_TRANCHES;
            priorities[r] = uint8((s >> 8) % N_PRIORITIES);
            requestShares[r] = (s >> 16) % 4 == 0 ? 1 + (s >> 24) % 1e9 : 1 + (s >> 24) % 1e24;
            ids[r] = UserRequestIds.composeWithdrawalId(tranches[k], r + 1);
            sharesPerPriorityTranche[priorities[r]][k] += requestShares[r];
            harness.addWithdrawal(
                ids[r], WithdrawalNftDetails(requestShares[r], tranches[k], 0, priorities[r], RequestedFrom.USER)
            );
        }
        // step 2: assets per priority = Σ over tranches of convertToAssets(shares)
        for (uint256 j; j < N_PRIORITIES; ++j) {
            for (uint256 k; k < N_TRANCHES; ++k) {
                requested[j] += PricedTrancheMock(tranches[k]).convertToAssets(sharesPerPriorityTranche[j][k]);
            }
        }
        uint256[] memory acceptedAmounts = new uint256[](N_PRIORITIES);
        uint256 budget;
        for (uint256 j; j < N_PRIORITIES; ++j) {
            acceptedAmounts[j] = requested[j] * acceptPct / 100;
            budget += acceptedAmounts[j];
        }
        harness.setWithdrawalData(requested, acceptedAmounts);
        harness.setTotalRequests(n);
        harness.setDrift(uint256(drift) % 1000);

        _runAll(n, seed);

        assertLe(harness.withdrawalAssetsPaid(), budget, "paid more than step 3 accepted");
        for (uint256 r; r < n; ++r) {
            uint256 proRata = requested[priorities[r]] == 0
                ? 0
                : requestShares[r] * acceptedAmounts[priorities[r]] / requested[priorities[r]];
            uint256 got = harness.acceptedSharesPerRequest(ids[r]);
            // the dust fallback may accept a whole tiny request whose pro-rata share rounds to zero
            if (proRata > 0) assertLe(got, proRata, "more shares than pro-rata");
        }
        // without drift the shortfall is rounding dust only (one unit per request plus one per tranche)
        if (drift % 1000 == 0) {
            assertGe(
                harness.withdrawalAssetsPaid() + 2 * n + N_TRANCHES * N_PRIORITIES, budget, "shorted by more than dust"
            );
        }
    }
}
