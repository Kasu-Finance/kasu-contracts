// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "forge-std/Test.sol";
import "../../../src/core/upgrade/UpgradeBatchGuard.sol";

/* ========== test doubles: each answers the views the guard reads, set freely by the test ========== */

contract GuardMockController {
    bool public paused;
    address public lendingPoolRegistry;
    mapping(bytes32 => bool) internal _roles;

    function setPaused(bool p) external {
        paused = p;
    }

    function setRegistry(address r) external {
        lendingPoolRegistry = r;
    }

    function setRole(address pool, bytes32 role, address account, bool has) external {
        _roles[keccak256(abi.encode(pool, role, account))] = has;
    }

    function hasLendingPoolRole(address pool, bytes32 role, address account) external view returns (bool) {
        return _roles[keccak256(abi.encode(pool, role, account))];
    }
}

contract GuardMockManager {
    mapping(address => bool) public isLendingPool;
    address public kasuController;

    function setPool(address pool, bool registered) external {
        isLendingPool[pool] = registered;
    }

    function setController(address c) external {
        kasuController = c;
    }
}

contract GuardMockCoordinator {
    mapping(address => uint256) public nextLendingPoolClearingEpoch;
    mapping(address => mapping(uint256 => uint8)) internal _status;

    function set(address pool, uint256 epoch, uint8 status) external {
        nextLendingPoolClearingEpoch[pool] = epoch;
        _status[pool][epoch] = status;
    }

    function lendingPoolClearingStatus(address pool, uint256 epoch) external view returns (uint8) {
        return _status[pool][epoch];
    }
}

contract GuardMockSystemVariables {
    uint256 public currentEpochNumber = 100;
    bool public isClearingTime;
    uint256 public performanceFee = 10_00;
    mapping(address => uint256) internal _trancheFee;

    function setClearingTime(bool c) external {
        isClearingTime = c;
    }

    function setFee(uint256 f) external {
        performanceFee = f;
    }

    function setTrancheFee(address tranche, uint256 f) external {
        _trancheFee[tranche] = f;
    }

    function performanceFeeForEpoch(address, address tranche, uint256) external view returns (uint256) {
        return _trancheFee[tranche] == 0 ? performanceFee : _trancheFee[tranche];
    }

    uint256 internal _ecosystemFeeRate;

    function setEcosystemFeeRate(uint256 r) external {
        _ecosystemFeeRate = r;
    }

    function feeRates() external view returns (uint256, uint256) {
        return (_ecosystemFeeRate, 100_00 - _ecosystemFeeRate);
    }

    // the epoch price snapshot: taken this epoch at 2e18 by default
    uint256 public priceUpdateEpoch = 100;
    uint256 public ksuEpochTokenPrice = 2e18;

    function setSnapshot(uint256 epoch, uint256 price) external {
        priceUpdateEpoch = epoch;
        ksuEpochTokenPrice = price;
    }
}

contract GuardMockClaims {
    uint256 public totalClaimableAssets;

    function setHeld(uint256 h) external {
        totalClaimableAssets = h;
    }
}

contract GuardMockPendingPool is GuardMockClaims {
    uint256 public totalPendingDepositAmount;

    function setPending(uint256 p) external {
        totalPendingDepositAmount = p;
    }
}

contract GuardMockAsset {
    mapping(address => uint256) public balanceOf;

    function set(address a, uint256 b) external {
        balanceOf[a] = b;
    }
}

contract GuardMockLocking {
    uint256 public constant MIN_FEE_LOCK_RKSU = 1e18;
    bool public canDistributeFees;
    uint256 public activeFeeShares;

    function set(bool can, uint256 active) external {
        canDistributeFees = can;
        activeFeeShares = active;
    }
}

contract GuardMockPool is GuardMockClaims {
    address[] internal _tranches;
    address public pendingPool;
    uint256 public totalSupply;
    uint256 public userOwedAmount;

    function setPendingPool(address p) external {
        pendingPool = p;
    }

    function setBooks(uint256 supply, uint256 owed) external {
        totalSupply = supply;
        userOwedAmount = owed;
    }

    function setTranches(address[] memory t) external {
        _tranches = t;
    }

    function lendingPoolTranches() external view returns (address[] memory) {
        return _tranches;
    }
}

contract GuardMockTranche {
    mapping(address => uint256) public balanceOf;
    mapping(address => uint256) public userActiveShares;
    mapping(address => bool) public isTrancheUser;
    uint256 public totalSupply;
    uint256 public trancheUserCount;

    function setBalance(address a, uint256 b) external {
        balanceOf[a] = b;
    }

    function setHolder(address user, uint256 shares, bool listed) external {
        if (listed && !isTrancheUser[user]) trancheUserCount++;
        if (!listed && isTrancheUser[user]) trancheUserCount--;
        totalSupply = totalSupply - userActiveShares[user] + shares;
        userActiveShares[user] = shares;
        isTrancheUser[user] = listed;
    }

    function setTotalSupply(uint256 s) external {
        totalSupply = s;
    }

    function setCount(uint256 c) external {
        trancheUserCount = c;
    }
}

contract GuardMockUserManager {
    mapping(address => mapping(address => bool)) public isUserActiveInTranche;

    function set(address user, address tranche, bool active) external {
        isUserActiveInTranche[user][tranche] = active;
    }
}

contract GuardMockFixedTermDeposit {
    mapping(address => uint256[]) internal _ids;
    mapping(address => mapping(uint256 => IGuardFixedTermDeposit.Lock)) internal _locks;
    mapping(address => mapping(uint256 => address)) public configIdTranche;

    function setConfig(address pool, uint256 configId, address tranche) external {
        configIdTranche[pool][configId] = tranche;
    }

    function addLock(address pool, uint256 id, uint16 configId, uint256 shares) external {
        _ids[pool].push(id);
        _locks[pool][id] = IGuardFixedTermDeposit.Lock(address(0xbeef), configId, 1, 5, false, shares);
    }

    function lendingPoolFixedTermDepositIds(address pool) external view returns (uint256[] memory) {
        return _ids[pool];
    }

    function lendingPoolFixedTermDeposit(address pool, uint256 id)
        external
        view
        returns (IGuardFixedTermDeposit.Lock memory)
    {
        return _locks[pool][id];
    }
}

contract GuardMockExternalTVL {
    uint256 public totalSupply;
    mapping(address => uint256) public externalTVLOfPool;

    function set(address pool, uint256 amount) external {
        totalSupply = totalSupply - externalTVLOfPool[pool] + amount;
        externalTVLOfPool[pool] = amount;
    }

    function setTotalSupply(uint256 s) external {
        totalSupply = s;
    }
}

contract GuardMockPrice {
    uint256 public ksuTokenPrice;

    function set(uint256 p) external {
        ksuTokenPrice = p;
    }
}

contract GuardMockBeacon {
    address public implementation;

    function set(address i) external {
        implementation = i;
    }
}

contract GuardMockProbeTarget {
    error Nope(uint256 x);

    function answer() external pure returns (uint256) {
        return 42;
    }

    function fails() external pure {
        revert Nope(7);
    }
}

/**
 * @notice Batch 2026-11, stage ROLLOUT, part B: every gate of the batch guard passes on a consistent deployment and
 * reverts with its own error when broken.
 */
contract UpgradeBatchGuardTest is Test {
    UpgradeBatchGuard internal guard;
    GuardMockController internal controller;
    GuardMockManager internal manager;
    GuardMockCoordinator internal coordinator;
    GuardMockSystemVariables internal sv;
    GuardMockPool internal pool1;
    GuardMockPool internal pool2;
    GuardMockTranche internal t1a;
    GuardMockTranche internal t1b;
    GuardMockTranche internal t2a;
    GuardMockUserManager internal um;
    GuardMockFixedTermDeposit internal ftd;
    GuardMockExternalTVL internal tvl;
    GuardMockPrice internal price;
    GuardMockBeacon internal beacon;
    GuardMockProbeTarget internal probeTarget;
    GuardMockPendingPool internal pending1;
    GuardMockPendingPool internal pending2;
    GuardMockAsset internal asset;
    GuardMockLocking internal locking;

    address internal constant H1 = address(0x1001);
    address internal constant H2 = address(0x1002);
    address internal constant H3 = address(0x1003);
    address internal constant NEW_IMPL = address(0x1234);
    address internal constant SAFE = address(0x5afe);
    bytes32 internal constant ROLE = keccak256("ROLE_POOL_MANAGER");

    function setUp() public {
        guard = new UpgradeBatchGuard();
        controller = new GuardMockController();
        manager = new GuardMockManager();
        coordinator = new GuardMockCoordinator();
        sv = new GuardMockSystemVariables();
        pool1 = new GuardMockPool();
        pool2 = new GuardMockPool();
        t1a = new GuardMockTranche();
        t1b = new GuardMockTranche();
        t2a = new GuardMockTranche();
        um = new GuardMockUserManager();
        ftd = new GuardMockFixedTermDeposit();
        tvl = new GuardMockExternalTVL();
        price = new GuardMockPrice();
        beacon = new GuardMockBeacon();
        probeTarget = new GuardMockProbeTarget();
        pending1 = new GuardMockPendingPool();
        pending2 = new GuardMockPendingPool();
        asset = new GuardMockAsset();
        locking = new GuardMockLocking();
        pool1.setPendingPool(address(pending1));
        pool2.setPendingPool(address(pending2));
        // cash backs the books: pool1 has supply 1,000, owed 900, holds 5 for lenders and has 105; pool2 is fully
        // drawn (supply = owed = 400, no cash); pending2 holds 3 and 7 of pending deposits, and has exactly 10
        pool1.setBooks(1_000, 900);
        pool1.setHeld(5);
        asset.set(address(pool1), 105);
        pool2.setBooks(400, 400);
        pending2.setHeld(3);
        pending2.setPending(7);
        asset.set(address(pending2), 10);

        address[] memory p1 = new address[](2);
        p1[0] = address(t1a);
        p1[1] = address(t1b);
        pool1.setTranches(p1);
        address[] memory p2 = new address[](1);
        p2[0] = address(t2a);
        pool2.setTranches(p2);

        manager.setPool(address(pool1), true);
        manager.setPool(address(pool2), true);
        manager.setController(address(controller));
        controller.setRegistry(address(manager));
        controller.setRole(address(pool1), ROLE, SAFE, true);
        coordinator.set(address(pool1), 100, 0);
        coordinator.set(address(pool2), 98, 0); // backlog: not mid-clearing

        // holders: t1a {H1, H2}, t1b {H3}, t2a {}
        _hold(t1a, H1, 100);
        _hold(t1a, H2, 50);
        _hold(t1b, H3, 70);

        // fixed term: one lock of 30 shares in t1a, custody exact
        ftd.setConfig(address(pool1), 1, address(t1a));
        ftd.addLock(address(pool1), 0, 1, 30);
        t1a.setBalance(address(ftd), 30);

        tvl.set(address(pool1), 1_000);
        tvl.set(address(pool2), 2_000);

        price.set(2e18);
        beacon.set(NEW_IMPL);
    }

    function _hold(GuardMockTranche t, address user, uint256 shares) internal {
        t.setHolder(user, shares, true);
        um.set(user, address(t), true);
    }

    function _deployment() internal view returns (UpgradeBatchGuard.Deployment memory d) {
        d.controller = address(controller);
        d.lendingPoolManager = address(manager);
        d.clearingCoordinator = address(coordinator);
        d.systemVariables = address(sv);
        d.lendingPools = new address[](2);
        d.lendingPools[0] = address(pool1);
        d.lendingPools[1] = address(pool2);
    }

    function _post() internal view returns (UpgradeBatchGuard.PostConditions memory p) {
        p.userManager = address(um);
        p.fixedTermDeposit = address(ftd);
        p.externalTVL = address(tvl);
        p.ksuPrice = address(price);
        p.expectedKsuPrice = 2e18;
        p.holders = new UpgradeBatchGuard.TrancheHolders[](3);
        p.holders[0].tranche = address(t1a);
        p.holders[0].holders = new address[](2);
        p.holders[0].holders[0] = H1;
        p.holders[0].holders[1] = H2;
        p.holders[1].tranche = address(t1b);
        p.holders[1].holders = new address[](1);
        p.holders[1].holders[0] = H3;
        p.holders[2].tranche = address(t2a);
        p.holders[2].holders = new address[](0);
        p.exactCustodyTranches = new address[](1);
        p.exactCustodyTranches[0] = address(t1a);
        p.beacons = new UpgradeBatchGuard.BeaconImplementation[](1);
        p.beacons[0] = UpgradeBatchGuard.BeaconImplementation(address(beacon), NEW_IMPL);
        p.probes = new UpgradeBatchGuard.Probe[](2);
        p.probes[0] = UpgradeBatchGuard.Probe(
            address(probeTarget), abi.encodeCall(GuardMockProbeTarget.answer, ()), false, keccak256(abi.encode(42))
        );
        p.probes[1] = UpgradeBatchGuard.Probe(
            address(probeTarget),
            abi.encodeCall(GuardMockProbeTarget.fails, ()),
            true,
            keccak256(abi.encodeWithSelector(GuardMockProbeTarget.Nope.selector, 7))
        );
        p.roles = new UpgradeBatchGuard.RoleCheck[](1);
        p.roles[0] = UpgradeBatchGuard.RoleCheck(address(pool1), ROLE, SAFE);
        p.expectPaused = false;
        p.underlyingAsset = address(asset);
        p.ksuLocking = address(locking);
    }

    // ――――――――――――――――――――――――――――――――― happy paths ―――――――――――――――――――――――――――――――――

    function test_checkBefore_passes() public view {
        guard.checkBefore(_deployment(), false);
    }

    function test_checkBefore_pausedWhenExpected() public {
        controller.setPaused(true);
        guard.checkBefore(_deployment(), true);
    }

    function test_checkAfter_passes() public view {
        guard.checkAfter(_deployment(), _post());
    }

    function test_checkAfter_liteSkipsPrice() public {
        price.set(0);
        UpgradeBatchGuard.PostConditions memory p = _post();
        p.ksuPrice = address(0);
        guard.checkAfter(_deployment(), p);
    }

    function test_guard_hasNoStorageAndIsCallable() public {
        // stateless: a call through a plain CALL (as from MultiSend) works and changes nothing
        (bool ok,) = address(guard).call(abi.encodeCall(UpgradeBatchGuard.checkBefore, (_deployment(), false)));
        assertTrue(ok);
        assertEq(vm.load(address(guard), bytes32(0)), bytes32(0));
    }

    // ――――――――――――――――――――――――――――――――― pool gates ―――――――――――――――――――――――――――――――――

    function test_gate_emptyPoolList() public {
        UpgradeBatchGuard.Deployment memory d = _deployment();
        d.lendingPools = new address[](0);
        vm.expectRevert(UpgradeBatchGuard.EmptyPoolList.selector);
        guard.checkBefore(d, false);
    }

    function test_gate_notALendingPool() public {
        manager.setPool(address(pool2), false);
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.NotALendingPool.selector, address(pool2)));
        guard.checkBefore(_deployment(), false);
    }

    function test_gate_duplicatePool() public {
        UpgradeBatchGuard.Deployment memory d = _deployment();
        d.lendingPools[1] = address(pool1);
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.DuplicateLendingPool.selector, address(pool1)));
        guard.checkBefore(d, false);
    }

    function test_gate_poolMidClearing_everyStep() public {
        for (uint8 status = 1; status <= 5; ++status) {
            coordinator.set(address(pool2), 98, status);
            vm.expectRevert(
                abi.encodeWithSelector(UpgradeBatchGuard.PoolMidClearing.selector, address(pool2), 98, status)
            );
            guard.checkBefore(_deployment(), false);
            vm.expectRevert(
                abi.encodeWithSelector(UpgradeBatchGuard.PoolMidClearing.selector, address(pool2), 98, status)
            );
            guard.checkAfter(_deployment(), _post());
        }
    }

    function test_gate_clearingTime() public {
        sv.setClearingTime(true);
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.ClearingTime.selector, 100));
        guard.checkBefore(_deployment(), false);
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.ClearingTime.selector, 100));
        guard.checkAfter(_deployment(), _post());
    }

    function test_gate_pauseState() public {
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.PauseStateUnexpected.selector, true));
        guard.checkBefore(_deployment(), true);
        controller.setPaused(true);
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.PauseStateUnexpected.selector, false));
        guard.checkBefore(_deployment(), false);
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.PauseStateUnexpected.selector, false));
        guard.checkAfter(_deployment(), _post());
    }

    // ――――――――――――――――――――――――――――――――― fees ―――――――――――――――――――――――――――――――――

    function test_gate_performanceFeeAboveCap_before() public {
        sv.setFee(MAX_PERFORMANCE_FEE);
        guard.checkBefore(_deployment(), false);
        sv.setFee(MAX_PERFORMANCE_FEE + 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                UpgradeBatchGuard.PerformanceFeeAboveCap.selector,
                address(0),
                address(0),
                MAX_PERFORMANCE_FEE + 1,
                MAX_PERFORMANCE_FEE
            )
        );
        guard.checkBefore(_deployment(), false);
    }

    function test_gate_performanceFeeAboveCap_perTrancheAfter() public {
        sv.setTrancheFee(address(t2a), MAX_PERFORMANCE_FEE + 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                UpgradeBatchGuard.PerformanceFeeAboveCap.selector,
                address(pool2),
                address(t2a),
                MAX_PERFORMANCE_FEE + 1,
                MAX_PERFORMANCE_FEE
            )
        );
        guard.checkAfter(_deployment(), _post());
    }

    // ――――――――――――――――――――――――――――――――― registry, tvl ―――――――――――――――――――――――――――――――――

    function test_gate_registryNotSet() public {
        controller.setRegistry(address(0));
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.RegistryNotSet.selector, address(0), address(manager)));
        guard.checkAfter(_deployment(), _post());
    }

    function test_gate_registryNotPointingBack() public {
        manager.setController(address(0xdead));
        vm.expectRevert(
            abi.encodeWithSelector(
                UpgradeBatchGuard.RegistryNotPointingBack.selector, address(0xdead), address(controller)
            )
        );
        guard.checkAfter(_deployment(), _post());
    }

    function test_gate_externalTVLMismatch() public {
        tvl.setTotalSupply(3_001); // one unit under an address that is not a listed pool
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.ExternalTVLMismatch.selector, 3_001, 3_000));
        guard.checkAfter(_deployment(), _post());
    }

    function test_gate_externalTVL_missingPoolInTheList() public {
        // a registered pool left out of the list with TVL makes the total disagree
        UpgradeBatchGuard.Deployment memory d = _deployment();
        d.lendingPools = new address[](1);
        d.lendingPools[0] = address(pool1);
        UpgradeBatchGuard.PostConditions memory p = _post();
        UpgradeBatchGuard.TrancheHolders[] memory h = new UpgradeBatchGuard.TrancheHolders[](2);
        h[0] = p.holders[0];
        h[1] = p.holders[1];
        p.holders = h;
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.ExternalTVLMismatch.selector, 3_000, 1_000));
        guard.checkAfter(d, p);
    }

    // ――――――――――――――――――――――――――――――――― holders (migration complete) ―――――――――――――――――――――――――――――――――

    function test_gate_trancheListMismatch_order() public {
        UpgradeBatchGuard.PostConditions memory p = _post();
        (p.holders[0], p.holders[1]) = (p.holders[1], p.holders[0]);
        vm.expectRevert(
            abi.encodeWithSelector(UpgradeBatchGuard.TrancheListMismatch.selector, 0, address(t1b), address(t1a))
        );
        guard.checkAfter(_deployment(), p);
    }

    function test_gate_trancheListMismatch_missingAndExtra() public {
        UpgradeBatchGuard.PostConditions memory p = _post();
        UpgradeBatchGuard.TrancheHolders[] memory shorter = new UpgradeBatchGuard.TrancheHolders[](2);
        shorter[0] = p.holders[0];
        shorter[1] = p.holders[1];
        UpgradeBatchGuard.PostConditions memory p2 = _post();
        p2.holders = shorter;
        vm.expectRevert(
            abi.encodeWithSelector(UpgradeBatchGuard.TrancheListMismatch.selector, 2, address(0), address(t2a))
        );
        guard.checkAfter(_deployment(), p2);

        UpgradeBatchGuard.TrancheHolders[] memory longer = new UpgradeBatchGuard.TrancheHolders[](4);
        for (uint256 i; i < 3; ++i) {
            longer[i] = p.holders[i];
        }
        longer[3].tranche = address(0xabc);
        longer[3].holders = new address[](0);
        p.holders = longer;
        vm.expectRevert(
            abi.encodeWithSelector(UpgradeBatchGuard.TrancheListMismatch.selector, 3, address(0xabc), address(0))
        );
        guard.checkAfter(_deployment(), p);
    }

    function test_gate_holderCountMismatch() public {
        t1a.setCount(3); // a listed user the input does not name
        vm.expectRevert(
            abi.encodeWithSelector(UpgradeBatchGuard.TrancheHolderCountMismatch.selector, address(t1a), 3, 2)
        );
        guard.checkAfter(_deployment(), _post());
    }

    function test_gate_holderNotRecorded_flag() public {
        um.set(H2, address(t1a), false);
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.TrancheHolderNotRecorded.selector, address(t1a), H2));
        guard.checkAfter(_deployment(), _post());
    }

    function test_gate_holderNotRecorded_notListed() public {
        t1a.setHolder(H2, 50, false);
        t1a.setCount(2);
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.TrancheHolderNotRecorded.selector, address(t1a), H2));
        guard.checkAfter(_deployment(), _post());
    }

    function test_gate_holderNotRecorded_noShares() public {
        t1a.setHolder(H2, 0, true);
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.TrancheHolderNotRecorded.selector, address(t1a), H2));
        guard.checkAfter(_deployment(), _post());
    }

    function test_gate_holdersNotSorted() public {
        UpgradeBatchGuard.PostConditions memory p = _post();
        p.holders[0].holders[0] = H2;
        p.holders[0].holders[1] = H1;
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.TrancheHoldersNotSorted.selector, address(t1a), H1));
        guard.checkAfter(_deployment(), p);
    }

    function test_gate_holdersDuplicate() public {
        UpgradeBatchGuard.PostConditions memory p = _post();
        p.holders[0].holders[1] = H1;
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.TrancheHoldersNotSorted.selector, address(t1a), H1));
        guard.checkAfter(_deployment(), p);
    }

    function test_gate_trancheSharesMismatch() public {
        t1b.setTotalSupply(71); // a holder missing from the input
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.TrancheSharesMismatch.selector, address(t1b), 70, 71));
        guard.checkAfter(_deployment(), _post());
    }

    // ――――――――――――――――――――――――――――――――― fixed term custody ―――――――――――――――――――――――――――――――――

    function test_gate_fixedTermCustodyShort() public {
        t1a.setBalance(address(ftd), 29);
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.FixedTermCustodyShort.selector, address(t1a), 29, 30));
        guard.checkAfter(_deployment(), _post());
    }

    function test_gate_fixedTermCustodyNotExact() public {
        t1a.setBalance(address(ftd), 31);
        vm.expectRevert(
            abi.encodeWithSelector(UpgradeBatchGuard.FixedTermCustodyNotExact.selector, address(t1a), 31, 30)
        );
        guard.checkAfter(_deployment(), _post());
        // not asked to be exact: an excess is allowed, a shortfall never
        UpgradeBatchGuard.PostConditions memory p = _post();
        p.exactCustodyTranches = new address[](0);
        guard.checkAfter(_deployment(), p);
    }

    function test_gate_fixedTermCustody_locksOfOtherTranchesDoNotCount() public {
        ftd.setConfig(address(pool1), 2, address(t1b));
        ftd.addLock(address(pool1), 1, 2, 5);
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.FixedTermCustodyShort.selector, address(t1b), 0, 5));
        guard.checkAfter(_deployment(), _post());
    }

    function test_gate_unknownCustodyTranche() public {
        UpgradeBatchGuard.PostConditions memory p = _post();
        p.exactCustodyTranches = new address[](2);
        p.exactCustodyTranches[0] = address(t1a);
        p.exactCustodyTranches[1] = address(0xabc);
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.UnknownCustodyTranche.selector, address(0xabc)));
        guard.checkAfter(_deployment(), p);
    }

    // ――――――――――――――――――――――――――――――――― implementations, roles, price ―――――――――――――――――――――――――――――――――

    function test_gate_beaconImplementationMismatch() public {
        beacon.set(address(0x9999));
        vm.expectRevert(
            abi.encodeWithSelector(
                UpgradeBatchGuard.BeaconImplementationMismatch.selector, address(beacon), address(0x9999), NEW_IMPL
            )
        );
        guard.checkAfter(_deployment(), _post());
    }

    function test_gate_probeFailed_wrongResult() public {
        UpgradeBatchGuard.PostConditions memory p = _post();
        p.probes[0].resultHash = keccak256(abi.encode(43));
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.ProbeFailed.selector, 0, address(probeTarget)));
        guard.checkAfter(_deployment(), p);
    }

    function test_gate_probeFailed_revertedWhenSuccessExpected() public {
        UpgradeBatchGuard.PostConditions memory p = _post();
        p.probes[1].expectRevert = false;
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.ProbeFailed.selector, 1, address(probeTarget)));
        guard.checkAfter(_deployment(), p);
    }

    function test_gate_probeFailed_succeededWhenRevertExpected() public {
        UpgradeBatchGuard.PostConditions memory p = _post();
        p.probes[0].expectRevert = true;
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.ProbeFailed.selector, 0, address(probeTarget)));
        guard.checkAfter(_deployment(), p);
    }

    function test_gate_probeFailed_noCode() public {
        // an old implementation without the function: empty revert data, not the expected answer
        UpgradeBatchGuard.PostConditions memory p = _post();
        p.probes[0].target = address(0x7777);
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.ProbeFailed.selector, 0, address(0x7777)));
        guard.checkAfter(_deployment(), p);
    }

    function test_gate_lendingPoolRoleMissing() public {
        controller.setRole(address(pool1), ROLE, SAFE, false);
        vm.expectRevert(
            abi.encodeWithSelector(UpgradeBatchGuard.LendingPoolRoleMissing.selector, address(pool1), ROLE, SAFE)
        );
        guard.checkAfter(_deployment(), _post());
    }

    function test_gate_ksuPriceUnexpected() public {
        price.set(3e18);
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.KsuPriceUnexpected.selector, 3e18, 2e18));
        guard.checkAfter(_deployment(), _post());
    }

    function test_gate_ksuPriceOutOfRange() public {
        UpgradeBatchGuard.PostConditions memory p = _post();
        price.set(KSU_PRICE_MIN - 1);
        p.expectedKsuPrice = KSU_PRICE_MIN - 1;
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.KsuPriceOutOfRange.selector, KSU_PRICE_MIN - 1));
        guard.checkAfter(_deployment(), p);
        price.set(KSU_PRICE_MAX + 1);
        p.expectedKsuPrice = KSU_PRICE_MAX + 1;
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.KsuPriceOutOfRange.selector, KSU_PRICE_MAX + 1));
        guard.checkAfter(_deployment(), p);
        // the bounds themselves are usable (this epoch's snapshot not taken yet)
        sv.setSnapshot(99, 2e18);
        price.set(KSU_PRICE_MAX);
        p.expectedKsuPrice = KSU_PRICE_MAX;
        guard.checkAfter(_deployment(), p);
    }

    // ――――――――――――――――――――――――― fee sharing off, free cash, held claims, fee routing ―――――――――――――――――――――――――

    function test_ecosystemFeeRate_mustBeZero_beforeAndAfter() public {
        sv.setEcosystemFeeRate(1);
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.EcosystemFeeRateNotZero.selector, 1));
        guard.checkBefore(_deployment(), false);
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.EcosystemFeeRateNotZero.selector, 1));
        guard.checkAfter(_deployment(), _post());
    }

    // L-G3: the books never show more owed than supplied (the state the old `availableFunds()` underflowed on)
    function test_cash_owedAboveSupply_reverts() public {
        pool2.setBooks(400, 401);
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.OwedAboveSupply.selector, address(pool2), 401, 400));
        guard.checkAfter(_deployment(), _post());
    }

    // L-G3: the asset balance covers the booked free funds plus the held claims; one unit short reverts
    function test_cash_lendingPoolShort_reverts() public {
        asset.set(address(pool1), 104);
        vm.expectRevert(
            abi.encodeWithSelector(UpgradeBatchGuard.LendingPoolCashShort.selector, address(pool1), 104, 100, 5)
        );
        guard.checkAfter(_deployment(), _post());
        // held claims alone above the balance (the old gate) still reverts
        pool1.setBooks(1_000, 1_000);
        pool1.setHeld(6);
        asset.set(address(pool1), 5);
        vm.expectRevert(
            abi.encodeWithSelector(UpgradeBatchGuard.LendingPoolCashShort.selector, address(pool1), 5, 0, 6)
        );
        guard.checkAfter(_deployment(), _post());
    }

    function test_cash_donationAbove_passes() public {
        asset.set(address(pool1), 1_000_000);
        asset.set(address(pending1), 1);
        guard.checkAfter(_deployment(), _post());
    }

    // L-G4: the pending pool's balance covers held claims plus pending deposits, which share it
    function test_cash_pendingPool_heldPlusPendingDeposits() public {
        pending2.setPending(8);
        vm.expectRevert(
            abi.encodeWithSelector(UpgradeBatchGuard.PendingPoolCashShort.selector, address(pending2), 10, 3, 8)
        );
        guard.checkAfter(_deployment(), _post());
        pending2.setPending(7);
        pending1.setHeld(1);
        vm.expectRevert(
            abi.encodeWithSelector(UpgradeBatchGuard.PendingPoolCashShort.selector, address(pending1), 0, 1, 0)
        );
        guard.checkAfter(_deployment(), _post());
    }

    // L-G6 (not a gate): a pool whose next clearing is epochs behind passes, before and after. A late clearing applies
    // interest and the fixed-term step only, so it reads no loyalty level; several live Base pools sit behind for good.
    function test_pools_clearingBacklogPasses() public {
        coordinator.set(address(pool2), 2, 0);
        guard.checkBefore(_deployment(), false);
        guard.checkAfter(_deployment(), _post());
    }

    // ――――――――――――――――――――――――― D-1: the epoch price snapshot ―――――――――――――――――――――――――

    function test_ksuSnapshot_takenAtExpectedPrice_passes() public view {
        guard.checkAfter(_deployment(), _post());
    }

    function test_ksuSnapshot_notTakenThisEpoch_passesWhateverItHeld() public {
        sv.setSnapshot(99, 1e24);
        guard.checkAfter(_deployment(), _post());
    }

    function test_ksuSnapshot_takenAtAnotherPrice_reverts() public {
        sv.setSnapshot(100, 1e24);
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.KsuEpochPriceUnexpected.selector, 100, 1e24, 2e18));
        guard.checkAfter(_deployment(), _post());
        sv.setSnapshot(100, 2e18 - 1);
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.KsuEpochPriceUnexpected.selector, 100, 2e18 - 1, 2e18));
        guard.checkAfter(_deployment(), _post());
    }

    function test_ksuSnapshot_liteSkips() public {
        sv.setSnapshot(100, 1e24);
        UpgradeBatchGuard.PostConditions memory p = _post();
        p.ksuPrice = address(0);
        guard.checkAfter(_deployment(), p);
    }

    function test_feeRouting_consistent_passesBothWays() public {
        locking.set(true, 1e18);
        guard.checkAfter(_deployment(), _post());
        locking.set(false, 1e18 - 1);
        guard.checkAfter(_deployment(), _post());
    }

    function test_feeRouting_inconsistent_reverts() public {
        locking.set(true, 1e18 - 1);
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.FeeRoutingInconsistent.selector, true, 1e18 - 1));
        guard.checkAfter(_deployment(), _post());
        locking.set(false, 2e18);
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.FeeRoutingInconsistent.selector, false, 2e18));
        guard.checkAfter(_deployment(), _post());
    }

    function test_feeRouting_oldLockingWithoutTheView_reverts_andZeroSkips() public {
        UpgradeBatchGuard.PostConditions memory p = _post();
        p.ksuLocking = address(probeTarget); // no canDistributeFees(): the old code
        vm.expectRevert();
        guard.checkAfter(_deployment(), p);
        p.ksuLocking = address(0);
        guard.checkAfter(_deployment(), p);
    }
}
