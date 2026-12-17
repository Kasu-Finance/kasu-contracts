// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "../../src/core/interfaces/lendingPool/ILendingPool.sol";
import "../../src/core/interfaces/lendingPool/ILendingPoolManager.sol";
import "../../src/core/interfaces/ISystemVariables.sol";
import "../../src/core/interfaces/IUserManager.sol";
import "../../src/shared/access/Roles.sol";

/// The bridged token (Optimism standard bridge, OptimismMintableERC20).
interface IBridgedToken {
    function l1Token() external view returns (address);
    function l2Bridge() external view returns (address);
    function mint(address to, uint256 amount) external;
    function burn(address from, uint256 amount) external;
    function symbol() external view returns (string memory);
    function decimals() external view returns (uint8);
}

interface IUsdtController {
    function grantLendingPoolRole(address lendingPool, bytes32 role, address account) external;
}

interface IUsdtAllowList {
    function allowUser(address user) external;
}

interface IUsdtClearing {
    function nextLendingPoolClearingEpoch(address lendingPool) external view returns (uint256);
}

interface IUsdtTranche {
    function userActiveShares(address) external view returns (uint256);
}

interface IUsdtFeeManager {
    function totalProtocolFeeAmount() external view returns (uint256);
    function claimProtocolFees() external;
}

/// Refuses every call: a token with transfer hooks (ERC-777 style) could not move to or from it.
contract RejectsEveryCall {
    fallback() external payable {
        revert("called");
    }
}

/**
 * @dev USDT checks on a fork of the rehearsed `base-usdt` deployment, the counterpart of BaseEurcTokenFork.t.sol. The
 * token is USDT bridged from Ethereum by the Base standard bridge, not issued by Tether: no blacklist, pause, permit or
 * upgrade, so what matters is standard ERC-20 behaviour, exact amounts and who can mint or burn. Creates a TEST pool on
 * forge's own copy of the fork (nothing is written to the node).
 *
 * Skipped unless `FORK=1`. Env (written by scripts/deploy/rehearseStack.ts): `USDT_FORK_URL`, `USDT_TOKEN` (from
 * chains.ts, the only place the address is configured), `USDT_LPM`, `USDT_CONTROLLER`, `USDT_ALLOWLIST`,
 * `USDT_CLEARING`, `USDT_SV`, `USDT_USER_MANAGER`, `USDT_FEE_MANAGER`, `USDT_FEE_RECEIVER`, `USDT_KASU_SAFE`,
 * `USDT_POOL_ADMIN_SAFE`, `USDT_POOL_MANAGER_SAFE`.
 */
contract BaseUsdtTokenForkTest is Test {
    address internal constant L2_STANDARD_BRIDGE = 0x4200000000000000000000000000000000000010;
    address internal constant ETHEREUM_USDT = 0xdAC17F958D2ee523a2206206994597C13D831ec7;

    IERC20 internal usdt;
    ILendingPoolManager internal lpm;
    IUsdtController internal controller;
    IUsdtClearing internal clearing;
    ISystemVariables internal sv;
    IUsdtFeeManager internal feeManager;
    address internal userManager;
    address internal feeReceiver;
    address internal poolAdminSafe;
    address internal poolManagerSafe;

    address internal pool;
    address internal junior;
    address internal borrower = makeAddr("borrower");
    address internal lender = makeAddr("usdtLender");

    function setUp() public {
        if (!vm.envOr("FORK", false)) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(vm.envString("USDT_FORK_URL"));
        usdt = IERC20(vm.envAddress("USDT_TOKEN"));
        lpm = ILendingPoolManager(vm.envAddress("USDT_LPM"));
        controller = IUsdtController(vm.envAddress("USDT_CONTROLLER"));
        clearing = IUsdtClearing(vm.envAddress("USDT_CLEARING"));
        sv = ISystemVariables(vm.envAddress("USDT_SV"));
        feeManager = IUsdtFeeManager(vm.envAddress("USDT_FEE_MANAGER"));
        userManager = vm.envAddress("USDT_USER_MANAGER");
        feeReceiver = vm.envAddress("USDT_FEE_RECEIVER");
        poolAdminSafe = vm.envAddress("USDT_POOL_ADMIN_SAFE");
        poolManagerSafe = vm.envAddress("USDT_POOL_MANAGER_SAFE");

        CreateTrancheConfig[] memory t = new CreateTrancheConfig[](3);
        t[0] = CreateTrancheConfig(10_00, 0.0025e18, 10e6, 1_000_000e6);
        t[1] = CreateTrancheConfig(20_00, 0.002e18, 10e6, 1_000_000e6);
        t[2] = CreateTrancheConfig(70_00, 0.0015e18, 10e6, 1_000_000e6);
        vm.prank(poolAdminSafe);
        LendingPoolDeployment memory d = lpm.createPool(
            CreatePoolConfig("USDT fork test pool", "UFT", 10_00, 0, t, poolAdminSafe, borrower, 1_000_000e6)
        );
        pool = d.lendingPool;
        junior = d.tranches[0];
        vm.startPrank(poolAdminSafe);
        controller.grantLendingPoolRole(pool, ROLE_POOL_CLEARING_MANAGER, poolAdminSafe);
        controller.grantLendingPoolRole(pool, ROLE_POOL_MANAGER, poolManagerSafe);
        controller.grantLendingPoolRole(pool, ROLE_POOL_FUNDS_MANAGER, poolManagerSafe);
        vm.stopPrank();
        address allowList = vm.envAddress("USDT_ALLOWLIST");
        vm.prank(vm.envAddress("USDT_KASU_SAFE"));
        IUsdtAllowList(allowList).allowUser(lender);
    }

    // ---------------------------------------------------------------- helpers

    /// As a real deposit from Ethereum does it: the bridge mints.
    function _fund(address to, uint256 amount) internal {
        vm.prank(L2_STANDARD_BRIDGE);
        IBridgedToken(address(usdt)).mint(to, amount);
    }

    /// The call succeeds and returns exactly one 32-byte `true` (Ethereum USDT returns nothing).
    function _returnsTrue(address from, bytes memory data) internal {
        vm.prank(from);
        (bool ok, bytes memory ret) = address(usdt).call(data);
        assertTrue(ok, "call succeeds");
        assertEq(ret.length, 32, "returns one word");
        assertEq(abi.decode(ret, (uint256)), 1, "returns true");
    }

    function _warp(uint256 ts) internal {
        vm.warp(ts);
        vm.roll(block.number + 1);
    }

    /// One clearing of the pool by its clearing manager (100% junior, as kasu-clearing runs it).
    function _clear(uint256 drawAmount) internal {
        if (clearing.nextLendingPoolClearingEpoch(pool) > sv.currentEpochNumber()) {
            _warp(sv.nextEpochStartTimestamp() + 1 hours);
        }
        if (!sv.isClearingTime()) _warp(sv.nextEpochStartTimestamp() - sv.clearingPeriodLength() + 1 hours);
        IUserManager(userManager).batchCalculateUserLoyaltyLevels(10_000);
        uint256[] memory ratios = new uint256[](3);
        ratios[0] = 10_000;
        uint256 target = clearing.nextLendingPoolClearingEpoch(pool);
        vm.prank(poolAdminSafe);
        lpm.doClearing(
            pool,
            target,
            type(uint256).max,
            type(uint256).max,
            type(uint256).max,
            ClearingConfiguration(drawAmount, ratios, 0, 0),
            true
        );
    }

    // ---------------------------------------------------------------- the token itself

    function test_token_isBridgedUsdt() public {
        IBridgedToken t = IBridgedToken(address(usdt));
        assertEq(t.symbol(), "USDT");
        assertEq(t.decimals(), 6);
        assertEq(t.l1Token(), ETHEREUM_USDT, "backed by Ethereum USDT");
        assertEq(t.l2Bridge(), L2_STANDARD_BRIDGE, "minted by the Base standard bridge");
    }

    /// Walks the opcodes: the token cannot delegate (no upgrade path), call out (no hooks), or destroy itself.
    function test_token_codeCannotChangeOrCallOut() public {
        bytes memory code = address(usdt).code;
        // the last two bytes are the length of the CBOR metadata before them
        uint256 end = code.length - 2 - (uint256(uint8(code[code.length - 2])) << 8 | uint8(code[code.length - 1]));
        assertGt(end, 1_000, "metadata length read");
        for (uint256 i; i < end; ++i) {
            uint8 op = uint8(code[i]);
            if (op >= 0x60 && op <= 0x7f) i += op - 0x5f; // PUSH data
            assertFalse(op >= 0xf0 && op != 0xf3 && op != 0xfd && op != 0xfe, "CREATE, CALL or SELFDESTRUCT opcode");
        }
        // EIP-1967 implementation and beacon slots
        assertEq(uint256(vm.load(address(usdt), 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc)), 0);
        assertEq(uint256(vm.load(address(usdt), 0xa3f0ad74e5423aebfd80d3ef4346578335a9a72aeaee59ff6cb3582b35133d50)), 0);
    }

    function test_token_standardBoolReturns() public {
        address a = makeAddr("a");
        address b = makeAddr("b");
        _fund(a, 10e6);
        _returnsTrue(a, abi.encodeCall(IERC20.transfer, (b, 1e6)));
        _returnsTrue(a, abi.encodeCall(IERC20.approve, (b, 2e6)));
        _returnsTrue(b, abi.encodeCall(IERC20.transferFrom, (a, b, 2e6)));
        assertEq(usdt.balanceOf(b), 3e6);
        assertEq(usdt.allowance(a, b), 0, "exact allowance used up");
    }

    function testFuzz_token_transfersAreExact(uint256 amount) public {
        amount = bound(amount, 1, 1_000_000_000e6);
        address a = makeAddr("a");
        address b = makeAddr("b");
        uint256 supply = usdt.totalSupply();
        _fund(a, amount);
        vm.prank(a);
        assertTrue(usdt.transfer(b, amount));
        assertEq(usdt.balanceOf(a), 0, "sender pays the amount, no more");
        assertEq(usdt.balanceOf(b), amount, "recipient gets the amount, no fee");
        vm.prank(b);
        assertTrue(usdt.approve(address(this), amount));
        assertTrue(usdt.transferFrom(b, a, amount));
        assertEq(usdt.balanceOf(a), amount);
        assertEq(usdt.totalSupply(), supply + amount, "nothing minted or burned on the way");
    }

    /// Ethereum USDT refuses this; the bridged one must not, or an exact approval could not replace a leftover one.
    function test_token_approveFromNonZeroToNonZero() public {
        address a = makeAddr("a");
        vm.startPrank(a);
        assertTrue(usdt.approve(address(lpm), 5e6));
        assertTrue(usdt.approve(address(lpm), 7e6));
        vm.stopPrank();
        assertEq(usdt.allowance(a, address(lpm)), 7e6, "replaced, not added");
    }

    function test_token_noHooks() public {
        address c = address(new RejectsEveryCall());
        _fund(address(this), 3e6);
        vm.startStateDiffRecording();
        assertTrue(usdt.transfer(c, 3e6));
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        assertEq(accesses.length, 1, "the transfer calls nobody");
        assertEq(accesses[0].account, address(usdt));
        vm.prank(c);
        assertTrue(usdt.transfer(address(this), 3e6));
        assertEq(usdt.balanceOf(c), 0);
    }

    function test_token_transferToFeeReceiver() public {
        _fund(address(this), 5e6);
        uint256 before = usdt.balanceOf(feeReceiver);
        assertTrue(usdt.transfer(feeReceiver, 5e6));
        assertEq(usdt.balanceOf(feeReceiver) - before, 5e6);
    }

    function testFuzz_token_onlyTheBridgeMintsAndBurns(address caller) public {
        vm.assume(caller != L2_STANDARD_BRIDGE);
        IBridgedToken t = IBridgedToken(address(usdt));
        _fund(lender, 10e6);
        uint256 supply = usdt.totalSupply();
        vm.startPrank(caller);
        vm.expectRevert();
        t.mint(caller, 1e6);
        vm.expectRevert();
        t.burn(lender, 1e6);
        vm.stopPrank();
        assertEq(usdt.totalSupply(), supply);
        // the bridge itself can burn from any holder without an approval: the trust a holder puts in the bridge
        vm.prank(L2_STANDARD_BRIDGE);
        t.burn(lender, 4e6);
        assertEq(usdt.balanceOf(lender), 6e6);
        assertEq(usdt.totalSupply(), supply - 4e6);
    }

    // ---------------------------------------------------------------- the protocol on USDT

    /// Lend, clearing (draw), withdraw request, repayment, clearing, fee claim: everyone is paid in USDT.
    function test_flow_lendClearWithdrawAndFees() public {
        uint256 amount = 1_000e6;
        _fund(lender, amount);
        vm.startPrank(lender);
        usdt.approve(address(lpm), amount);
        lpm.requestDeposit(pool, junior, amount, "", 0, "");
        vm.stopPrank();
        _clear(amount);
        uint256 shares = IUsdtTranche(junior).userActiveShares(lender);
        assertGt(shares, 0, "deposit accepted");
        assertEq(usdt.balanceOf(borrower), amount, "drawn to the borrower in USDT");
        assertEq(usdt.allowance(lender, address(lpm)), 0, "exact approval used up");

        vm.prank(lender);
        lpm.requestWithdrawal(pool, junior, shares);
        _clear(0); // one epoch of interest and fees accrues; nothing to pay out yet
        uint256 repay = ILendingPool(pool).userOwedAmount() + ILendingPool(pool).feesOwedAmount();
        _fund(poolManagerSafe, repay);
        vm.startPrank(poolManagerSafe);
        usdt.approve(address(lpm), repay);
        lpm.repayOwedFunds(pool, repay, poolManagerSafe);
        vm.stopPrank();
        _clear(0);
        emit log_named_uint("lender USDT after withdrawal", usdt.balanceOf(lender));
        assertGt(usdt.balanceOf(lender), amount, "principal and interest paid");
        assertEq(lpm.userClaimableAssets(pool, lender), 0, "paid, not held");

        uint256 fees = feeManager.totalProtocolFeeAmount();
        emit log_named_uint("protocol fees (USDT)", fees);
        assertGt(fees, 0, "fees accrued");
        uint256 before = usdt.balanceOf(feeReceiver);
        vm.prank(feeReceiver); // also the fee claimer
        feeManager.claimProtocolFees();
        assertEq(usdt.balanceOf(feeReceiver) - before, fees, "fee receiver paid in full");
    }
}
