// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import "../../src/core/interfaces/lendingPool/ILendingPool.sol";
import "../../src/core/interfaces/lendingPool/ILendingPoolManager.sol";
import "../../src/core/interfaces/ISystemVariables.sol";
import "../../src/core/interfaces/IUserManager.sol";
import "../../src/shared/access/Roles.sol";

interface IEurc {
    function blacklist(address account) external;
    function unBlacklist(address account) external;
    function isBlacklisted(address account) external view returns (bool);
    function pause() external;
    function unpause() external;
    function blacklister() external view returns (address);
    function pauser() external view returns (address);
    function name() external view returns (string memory);
    function version() external view returns (string memory);
    function DOMAIN_SEPARATOR() external view returns (bytes32);
}

interface IEurcController {
    function grantLendingPoolRole(address lendingPool, bytes32 role, address account) external;
    function hasRole(bytes32 role, address account) external view returns (bool);
}

interface IEurcAllowList {
    function allowUser(address user) external;
}

interface IEurcClearing {
    function nextLendingPoolClearingEpoch(address lendingPool) external view returns (uint256);
}

interface IEurcTranche {
    function userActiveShares(address) external view returns (uint256);
    function convertToAssets(uint256) external view returns (uint256);
}

/**
 * @dev EURC token checks on a fork of the rehearsed `base-eurc` deployment (docs/batch-2026-11/S-refix.md, REFIX-3
 * items 1-4, and ops/plans/eurc-base-deployment.md §4.1): how Circle's FiatTokenV2_2 refuses a transfer, and what lend,
 * clearing and withdraw do with a blacklisted recipient, a blacklisted sender and a paused token. Creates a TEST pool on
 * forge's own copy of the fork (nothing is written to the node; the real pool waits for Apxium).
 *
 * Skipped unless `FORK=1`. Env (written by scripts/deploy/rehearseBaseEurc.ts): `EURC_FORK_URL`, `EURC_LPM`,
 * `EURC_CONTROLLER`, `EURC_ALLOWLIST`, `EURC_CLEARING`, `EURC_SV`, `EURC_USER_MANAGER`, `EURC_KASU_SAFE`,
 * `EURC_POOL_ADMIN_SAFE`, `EURC_POOL_MANAGER_SAFE`.
 */
contract BaseEurcTokenForkTest is Test {
    IERC20 internal constant EURC = IERC20(0x60a3E35Cc302bFA44Cb288Bc5a4F316Fdb1adb42);
    /// FiatTokenV2_2 `balanceAndBlacklistStates` mapping (bit 255 = blacklisted, the rest = balance).
    uint256 internal constant BALANCE_SLOT = 9;

    ILendingPoolManager internal lpm;
    IEurcController internal controller;
    address internal allowList;
    IEurcClearing internal clearing;
    ISystemVariables internal sv;
    address internal userManager;
    address internal kasuSafe;
    address internal poolAdminSafe;
    address internal poolManagerSafe;

    address internal pool;
    address internal pendingPool;
    address internal junior;
    address internal borrower = makeAddr("borrower");
    address internal lender = makeAddr("eurcLender");

    function setUp() public {
        if (!vm.envOr("FORK", false)) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(vm.envString("EURC_FORK_URL"));
        lpm = ILendingPoolManager(vm.envAddress("EURC_LPM"));
        controller = IEurcController(vm.envAddress("EURC_CONTROLLER"));
        allowList = vm.envAddress("EURC_ALLOWLIST");
        clearing = IEurcClearing(vm.envAddress("EURC_CLEARING"));
        sv = ISystemVariables(vm.envAddress("EURC_SV"));
        userManager = vm.envAddress("EURC_USER_MANAGER");
        kasuSafe = vm.envAddress("EURC_KASU_SAFE");
        poolAdminSafe = vm.envAddress("EURC_POOL_ADMIN_SAFE");
        poolManagerSafe = vm.envAddress("EURC_POOL_MANAGER_SAFE");

        // a 3-tranche test pool, as on Base USDC, created by the pool admin Safe (ROLE_LENDING_POOL_CREATOR)
        CreateTrancheConfig[] memory t = new CreateTrancheConfig[](3);
        t[0] = CreateTrancheConfig(10_00, 0.0025e18, 10e6, 1_000_000e6);
        t[1] = CreateTrancheConfig(20_00, 0.002e18, 10e6, 1_000_000e6);
        t[2] = CreateTrancheConfig(70_00, 0.0015e18, 10e6, 1_000_000e6);
        vm.prank(poolAdminSafe);
        LendingPoolDeployment memory d = lpm.createPool(
            CreatePoolConfig("EURC fork test pool", "EFT", 10_00, 0, t, poolAdminSafe, borrower, 1_000_000e6)
        );
        pool = d.lendingPool;
        pendingPool = d.pendingPool;
        junior = d.tranches[0];
        vm.startPrank(poolAdminSafe);
        controller.grantLendingPoolRole(pool, ROLE_POOL_CLEARING_MANAGER, poolAdminSafe);
        controller.grantLendingPoolRole(pool, ROLE_POOL_MANAGER, poolManagerSafe);
        controller.grantLendingPoolRole(pool, ROLE_POOL_FUNDS_MANAGER, poolManagerSafe);
        vm.stopPrank();
        vm.prank(kasuSafe);
        IEurcAllowList(allowList).allowUser(lender);
    }

    // ---------------------------------------------------------------- helpers

    function _fund(address to, uint256 amount) internal {
        bytes32 slot = keccak256(abi.encode(to, BALANCE_SLOT));
        uint256 raw = uint256(vm.load(address(EURC), slot));
        uint256 flags = raw & (uint256(1) << 255);
        vm.store(address(EURC), slot, bytes32(flags | ((raw & ~(uint256(1) << 255)) + amount)));
        assertGe(EURC.balanceOf(to), amount, "funding failed");
    }

    function _blacklist(address a) internal {
        vm.prank(IEurc(address(EURC)).blacklister());
        IEurc(address(EURC)).blacklist(a);
    }

    function _unBlacklist(address a) internal {
        vm.prank(IEurc(address(EURC)).blacklister());
        IEurc(address(EURC)).unBlacklist(a);
    }

    function _pause() internal {
        vm.prank(IEurc(address(EURC)).pauser());
        IEurc(address(EURC)).pause();
    }

    function _unpause() internal {
        vm.prank(IEurc(address(EURC)).pauser());
        IEurc(address(EURC)).unpause();
    }

    function _warp(uint256 ts) internal {
        vm.warp(ts);
        vm.roll(block.number + 1);
    }

    function _requestDeposit(uint256 amount) internal returns (uint256 dNft) {
        _fund(lender, amount);
        vm.startPrank(lender);
        EURC.approve(address(lpm), amount);
        dNft = lpm.requestDeposit(pool, junior, amount, "", 0, "");
        vm.stopPrank();
    }

    /// One clearing of the pool by its clearing manager (100% junior, as kasu-clearing runs it).
    function _clear(uint256 drawAmount) internal returns (bool ok, bytes memory ret) {
        if (clearing.nextLendingPoolClearingEpoch(pool) > sv.currentEpochNumber()) {
            _warp(sv.nextEpochStartTimestamp() + 1 hours);
        }
        if (!sv.isClearingTime()) _warp(sv.nextEpochStartTimestamp() - sv.clearingPeriodLength() + 1 hours);
        IUserManager(userManager).batchCalculateUserLoyaltyLevels(10_000);
        uint256[] memory ratios = new uint256[](3);
        ratios[0] = 10_000;
        uint256 target = clearing.nextLendingPoolClearingEpoch(pool);
        vm.prank(poolAdminSafe);
        (ok, ret) = address(lpm)
            .call(
                abi.encodeCall(
                    ILendingPoolManager.doClearing,
                    (
                        pool,
                        target,
                        type(uint256).max,
                        type(uint256).max,
                        type(uint256).max,
                        ClearingConfiguration(drawAmount, ratios, 0, 0),
                        true
                    )
                )
            );
    }

    /// Deposit accepted and drawn to the borrower; returns the lender's junior shares.
    function _lendAndClear(uint256 amount) internal returns (uint256 shares) {
        _requestDeposit(amount);
        (bool ok, bytes memory ret) = _clear(amount);
        if (!ok) emit log_named_bytes("clearing revert", ret);
        assertTrue(ok, "deposit clearing");
        shares = IEurcTranche(junior).userActiveShares(lender);
        assertGt(shares, 0, "deposit accepted");
        assertEq(EURC.balanceOf(borrower), amount, "drawn to the borrower in EURC");
    }

    /// The funds manager repays everything the pool owes (drawn principal, interest and fees), so the pool holds the
    /// excess that pays withdrawals.
    function _repayAll() internal {
        uint256 repay = ILendingPool(pool).userOwedAmount() + ILendingPool(pool).feesOwedAmount();
        emit log_named_uint("repaid by the funds manager (EURC)", repay);
        _fund(poolManagerSafe, repay);
        vm.startPrank(poolManagerSafe);
        EURC.approve(address(lpm), repay);
        lpm.repayOwedFunds(pool, repay, poolManagerSafe);
        vm.stopPrank();
    }

    function _held(address user) internal view returns (uint256) {
        return lpm.userClaimableAssets(pool, user);
    }

    // ---------------------------------------------------------------- the token itself (REFIX-3 items 1-4)

    function test_token_identityAndDomain() public {
        IEurc e = IEurc(address(EURC));
        assertEq(e.name(), "EURC");
        assertEq(e.version(), "2");
        bytes32 expected = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("EURC"),
                keccak256("2"),
                block.chainid,
                address(EURC)
            )
        );
        assertEq(e.DOMAIN_SEPARATOR(), expected, "EIP-712 domain: name EURC, version 2");
        address impl = address(
            uint160(uint256(vm.load(address(EURC), 0x7050c9e0f4ca769c69bd3a8ef740bc37934f8e2c036e5a723fd8ee048ed3f8c3)))
        );
        emit log_named_address("EURC implementation (legacy zos slot)", impl);
        assertEq(impl, 0x2Ce6311ddAE708829bc0784C967b7d77D19FD779, "FiatTokenV2_2, the same impl as Base USDC");
        assertEq(uint256(vm.load(address(EURC), 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc)), 0);
    }

    function _measureTransfer(address from, address to) internal returns (bool ok, bytes memory ret, uint256 used) {
        vm.prank(from);
        uint256 g = gasleft();
        (ok, ret) = address(EURC).call{gas: 1_000_000}(abi.encodeCall(IERC20.transfer, (to, 1e6)));
        used = g - gasleft();
    }

    function test_token_refusalsAreCheapRequireReverts() public {
        address a = makeAddr("a");
        address b = makeAddr("b");
        _fund(a, 10e6);

        _blacklist(b);
        (bool ok, bytes memory ret, uint256 used) = _measureTransfer(a, b);
        emit log_named_uint("blacklisted recipient: gas used", used);
        emit log_named_bytes("blacklisted recipient: revert data", ret);
        assertFalse(ok);
        assertGt(ret.length, 0, "revert with data");
        assertLt(used, 100_000, "cheap revert, not all gas");
        _unBlacklist(b);

        _blacklist(a);
        (ok, ret, used) = _measureTransfer(a, b);
        emit log_named_uint("blacklisted sender: gas used", used);
        emit log_named_bytes("blacklisted sender: revert data", ret);
        assertFalse(ok);
        assertGt(ret.length, 0);
        assertLt(used, 100_000);
        _unBlacklist(a);

        _pause();
        (ok, ret, used) = _measureTransfer(a, b);
        emit log_named_uint("paused: gas used", used);
        emit log_named_bytes("paused: revert data", ret);
        assertFalse(ok);
        assertGt(ret.length, 0);
        assertLt(used, 100_000);
    }

    // ---------------------------------------------------------------- the protocol on EURC

    /// Lend, clearing (draw), withdraw request, repayment, clearing: the lender is paid in EURC.
    function test_flow_lendClearWithdraw() public {
        uint256 amount = 1_000e6;
        uint256 shares = _lendAndClear(amount);
        vm.prank(lender);
        lpm.requestWithdrawal(pool, junior, shares);
        _repayAll();
        (bool ok, bytes memory ret) = _clear(0);
        if (!ok) emit log_named_bytes("clearing revert", ret);
        assertTrue(ok, "withdrawal clearing");
        emit log_named_uint("lender EURC after withdrawal", EURC.balanceOf(lender));
        assertGe(EURC.balanceOf(lender) + _held(lender), amount - 1, "paid back at least the principal");
        assertEq(_held(lender), 0, "paid, not held");
    }

    /// Blacklisted recipient at payout: pay-or-hold keeps the clearing running and holds the lender's EURC; after the
    /// issuer lifts the blacklist the lender claims it.
    function test_blacklistedLender_withdrawalHeldThenClaimed() public {
        uint256 amount = 1_000e6;
        uint256 shares = _lendAndClear(amount);
        vm.prank(lender);
        lpm.requestWithdrawal(pool, junior, shares);
        _repayAll();
        _blacklist(lender);
        (bool ok, bytes memory ret) = _clear(0);
        if (!ok) emit log_named_bytes("clearing revert", ret);
        assertTrue(ok, "clearing does not stop on a blacklisted lender");
        uint256 held = _held(lender);
        emit log_named_uint("held for the blacklisted lender", held);
        assertGe(held, amount - 1, "payout held, not lost");
        assertEq(EURC.balanceOf(lender), 0);

        vm.prank(lender);
        vm.expectRevert();
        lpm.claimAssets(pool); // still blacklisted: the claim reverts, the hold stays

        _unBlacklist(lender);
        vm.prank(lender);
        uint256 claimed = lpm.claimAssets(pool);
        assertEq(claimed, held);
        assertEq(EURC.balanceOf(lender), held, "claimed after the blacklist is lifted");
    }

    /// A blacklisted lender cannot lend (the deposit transferFrom is strict) nor get a refund of a pending deposit.
    function test_blacklistedLender_cannotLendOrCancel() public {
        uint256 dNft = _requestDeposit(100e6);
        _blacklist(lender);
        vm.prank(lender);
        vm.expectRevert();
        lpm.cancelDepositRequest(pool, dNft);
        _fund(lender, 100e6);
        vm.startPrank(lender);
        vm.expectRevert();
        lpm.requestDeposit(pool, junior, 50e6, "", 0, "");
        vm.stopPrank();
    }

    /// Blacklisted pending pool (the sender of the draw): the clearing that accepts deposits reverts as a whole.
    function test_blacklistedPendingPool_clearingReverts() public {
        _requestDeposit(1_000e6);
        _blacklist(pendingPool);
        (bool ok, bytes memory ret) = _clear(1_000e6);
        emit log_named_bytes("clearing revert data", ret);
        assertFalse(ok, "deposit acceptance is strict");
        _unBlacklist(pendingPool);
        (ok,) = _clear(1_000e6);
        assertTrue(ok, "the same clearing runs once the blacklist is lifted");
    }

    /// Blacklisted lending pool: the draw to the borrower and the withdrawal payout both come from it.
    function test_blacklistedLendingPool_clearingReverts() public {
        _requestDeposit(1_000e6);
        _blacklist(pool);
        (bool ok, bytes memory ret) = _clear(1_000e6);
        emit log_named_bytes("clearing revert data", ret);
        assertFalse(ok, "draw from a blacklisted pool reverts");
    }

    /// Blacklisted draw recipient: the draw is strict, the clearing reverts.
    function test_blacklistedBorrower_drawReverts() public {
        _requestDeposit(1_000e6);
        _blacklist(borrower);
        (bool ok, bytes memory ret) = _clear(1_000e6);
        emit log_named_bytes("clearing revert data", ret);
        assertFalse(ok, "draw to a blacklisted recipient reverts");
        // without a draw the deposit stays in the pool as excess and the clearing runs
        (ok,) = _clear(0);
        emit log_named_string("clearing without draw, blacklisted borrower", ok ? "runs" : "reverts");
    }

    /// Paused token: no lending, no clearing, no claim; requests that move no token still work.
    function test_pausedToken() public {
        uint256 amount = 1_000e6;
        uint256 shares = _lendAndClear(amount);
        _requestDeposit(100e6); // pending deposit for the next clearing
        _fund(lender, 50e6);
        vm.prank(lender);
        EURC.approve(address(lpm), 50e6);
        _pause();

        vm.startPrank(lender);
        vm.expectRevert(bytes("Pausable: paused"));
        EURC.approve(address(lpm), 1); // approvals are paused too
        vm.expectRevert();
        lpm.requestDeposit(pool, junior, 50e6, "", 0, "");
        // a withdrawal request moves no token
        (bool wOk,) = address(lpm).call(abi.encodeCall(ILendingPoolManager.requestWithdrawal, (pool, junior, shares)));
        vm.stopPrank();
        emit log_named_string("requestWithdrawal while paused", wOk ? "accepted" : "reverts");

        (bool ok, bytes memory ret) = _clear(100e6);
        emit log_named_bytes("clearing revert data (paused)", ret);
        emit log_named_string("clearing with a draw while paused", ok ? "runs" : "reverts");
        assertFalse(ok, "a clearing that moves EURC reverts while the token is paused");

        _unpause();
        (ok,) = _clear(100e6);
        assertTrue(ok, "the clearing runs once the token is unpaused");
    }
}
