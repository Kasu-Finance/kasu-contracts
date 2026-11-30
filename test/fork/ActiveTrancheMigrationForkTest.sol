// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import "../../src/core/UserManager.sol";
import "../../src/core/lendingPool/LendingPoolTranche.sol";
import "../../src/core/interfaces/lendingPool/ILendingPoolManager.sol";
import "../../src/core/interfaces/ISystemVariables.sol";

/**
 * @dev Base mainnet fork: the active-tranche migration (`UserManager.migrateActiveTranches`) replayed on the live
 * state, proving it accepts the live holder snapshot.
 *
 * Skipped unless `FORK=1`. RPC: `BASE_RPC_URL`, else the public Base RPC. Block: `FORK_BLOCK`, else latest.
 * Snapshot: `K1_SNAPSHOT`, else `scripts/recovery/k1/out/base-active-tranches.json` (written, gitignored, by the
 * batch builder; never committed).
 *   FORK=1 forge test --mc ActiveTrancheMigrationForkTest -vv
 *
 * Clearing after the upgrade is not replayed here: this test installs only the tranche and UserManager code, which
 * is not what ships. Post-batch clearing on live state is covered by `PostRolloutSmokeForkTest` and
 * `RolloutForkInvariantsTest`, which run after the real Safe batch.
 */
contract ActiveTrancheMigrationForkTest is Test {
    address private constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address private constant LPM = 0xE1Be322323a412579b4A09fB08ff4bfcA12096B5;
    address private constant SYS_VARS = 0x193Bb02A24F5562b58fEB86550e6f09Bb6c41f69;
    address private constant USER_MANAGER = 0x5Dc8D315a80fd99AbEF0f327B9a52a3FBC3C93f3;
    address private constant KSU_LOCKING = 0xB145C061684C701c2C018A3f322aa14F5A553CE1;
    address private constant USER_LOYALTY_REWARDS = 0xB4784f69Bb1F1076F50907cB0a815908a719D635;
    address private constant FIXED_TERM_DEPOSIT = 0x757AB3139E09Beb9cCdf59762aD00825EfAE5ED3;
    address private constant TRANCHE_BEACON = 0xA2e9992B73BE340eC7134e751A4E5358374Fb1d0;

    function setUp() public {
        if (!vm.envOr("FORK", false)) {
            vm.skip(true);
            return;
        }
        string memory rpc = vm.envOr("BASE_RPC_URL", string("https://mainnet.base.org"));
        uint256 blockNumber = vm.envOr("FORK_BLOCK", uint256(0));
        if (blockNumber == 0) vm.createSelectFork(rpc);
        else vm.createSelectFork(rpc, blockNumber);
    }

    // ------------------------------------------------------------------ helpers

    struct Pair {
        address lendingPool;
        address tranche;
        address user;
    }

    struct PoolEntry {
        address lendingPool;
        address[] tranches;
    }

    /// @dev Holders (`pairs`), plus listed users without shares (`listedWithoutShares`, present only when non-empty),
    /// which the migration removes.
    function _snapshot() private view returns (Pair[] memory pairs, PoolEntry[] memory pools, Pair[] memory stale) {
        string memory json =
            vm.readFile(vm.envOr("K1_SNAPSHOT", string("scripts/recovery/k1/out/base-active-tranches.json")));
        pairs = abi.decode(vm.parseJson(json, ".pairs"), (Pair[]));
        pools = abi.decode(vm.parseJson(json, ".pools"), (PoolEntry[]));
        if (vm.keyExists(json, ".listedWithoutShares")) {
            stale = abi.decode(vm.parseJson(json, ".listedWithoutShares"), (Pair[]));
        }
    }

    function _concat(Pair[] memory a, Pair[] memory b) private pure returns (Pair[] memory c) {
        c = new Pair[](a.length + b.length);
        for (uint256 i; i < a.length; ++i) {
            c[i] = a[i];
        }
        for (uint256 i; i < b.length; ++i) {
            c[a.length + i] = b[i];
        }
    }

    /// @dev The `migrateActiveTranches` argument `buildActiveTrancheRepairBatch.ts` encodes: every pool and tranche
    /// of the snapshot, entries in ascending address order.
    function _migration(Pair[] memory pairs, PoolEntry[] memory pools)
        private
        pure
        returns (ActiveTrancheMigrationPool[] memory migration)
    {
        migration = new ActiveTrancheMigrationPool[](pools.length);
        for (uint256 p; p < pools.length; ++p) {
            migration[p].lendingPool = pools[p].lendingPool;
            migration[p].tranches = new ActiveTrancheHolders[](pools[p].tranches.length);
            for (uint256 t; t < pools[p].tranches.length; ++t) {
                address tranche = pools[p].tranches[t];
                uint256 n;
                for (uint256 i; i < pairs.length; ++i) {
                    if (pairs[i].tranche == tranche) ++n;
                }
                address[] memory holders = new address[](n);
                n = 0;
                for (uint256 i; i < pairs.length; ++i) {
                    if (pairs[i].tranche == tranche) holders[n++] = pairs[i].user;
                }
                for (uint256 i = 1; i < holders.length; ++i) {
                    for (uint256 j = i; j > 0 && holders[j - 1] > holders[j]; --j) {
                        (holders[j - 1], holders[j]) = (holders[j], holders[j - 1]);
                    }
                }
                migration[p].tranches[t] = ActiveTrancheHolders({tranche: tranche, holders: holders});
            }
        }
    }

    /// @dev The tranche beacon first (the migration calls the new `syncTrancheUser`), then the UserManager
    /// `upgradeAndCall` carrying `migrationData`, in the batch's order for these two contracts.
    function _upgrade(bytes memory migrationData) private {
        LendingPoolTranche trImpl =
            new LendingPoolTranche(IUserManager(USER_MANAGER), FIXED_TERM_DEPOSIT, ILendingPoolManager(LPM), USDC);
        UpgradeableBeacon beacon = UpgradeableBeacon(TRANCHE_BEACON);
        vm.prank(beacon.owner());
        beacon.upgradeTo(address(trImpl));

        UserManager umImpl = new UserManager(
            ISystemVariables(SYS_VARS), IKSULocking(KSU_LOCKING), IUserLoyaltyRewards(USER_LOYALTY_REWARDS)
        );
        ProxyAdmin pa = ProxyAdmin(address(uint160(uint256(vm.load(USER_MANAGER, ERC1967Utils.ADMIN_SLOT)))));
        vm.prank(pa.owner());
        pa.upgradeAndCall(ITransparentUpgradeableProxy(USER_MANAGER), address(umImpl), migrationData);
    }

    // ------------------------------------------------------------------ tests

    /// Upgrade with the in-call migration (backfill + completeness proof). The migration reverts the whole upgrade if
    /// the snapshot is stale.
    function test_fork_upgradeAndBackfill() public {
        (Pair[] memory pairs, PoolEntry[] memory pools, Pair[] memory stale) = _snapshot();
        bytes memory migrationData =
            abi.encodeCall(IUserManager.migrateActiveTranches, (_migration(_concat(pairs, stale), pools)));
        uint256 gasBefore = gasleft();
        _upgrade(migrationData);
        emit log_named_uint("upgrade + migration gas", gasBefore - gasleft());
        emit log_named_uint("backfill pairs", pairs.length);

        // every holder recorded and listed, and the listing is complete
        for (uint256 i; i < pairs.length; ++i) {
            assertTrue(IUserManager(USER_MANAGER).isUserActiveInTranche(pairs[i].user, pairs[i].tranche));
            assertTrue(ILendingPoolTranche(pairs[i].tranche).isTrancheUser(pairs[i].user));
        }
        for (uint256 p; p < pools.length; ++p) {
            for (uint256 t; t < pools[p].tranches.length; ++t) {
                ILendingPoolTranche tranche = ILendingPoolTranche(pools[p].tranches[t]);
                uint256 holders;
                uint256 sum;
                for (uint256 i; i < pairs.length; ++i) {
                    if (pairs[i].tranche != address(tranche)) continue;
                    ++holders;
                    sum += tranche.userActiveShares(pairs[i].user);
                }
                assertEq(sum, tranche.totalSupply(), "snapshot complete (re-generate it if a holder was added)");
                assertEq(tranche.trancheUserCount(), holders, "every holder listed once");
            }
        }
    }
}
