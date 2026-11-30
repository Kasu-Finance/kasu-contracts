// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";

interface IActiveFeeShares {
    function activeFeeShares() external view returns (uint256);
}

/// @notice 6-decimal stablecoin mock with an issuer blocklist, modelled on USDC/AUDD:
///         a blocked address can neither send nor receive. It also counts every
///         transfer between protocol contracts and lenders so the suite can measure
///         exactly what clearing paid out.
contract BlocklistUSDC is ERC20 {
    error Blocked(address account);

    address public immutable issuer;
    mapping(address => bool) public isBlocked;

    // ― accounting taps (written by the fuzz harness once at setup) ―
    mapping(address => bool) public isTracked; // lenders (actors)
    address public lendingPool;
    address public pendingPool;
    address public ksuLocking;
    address public feeManager;

    uint256 public lpToLenders; // LendingPool -> lender (withdrawals, forced withdrawals)
    uint256 public ppToLenders; // PendingPool -> lender (rejected/cancelled deposits)
    uint256 public lendersToProtocol; // lender -> LPM/PP (deposits)
    uint256 public trancheToLenders; // tranche -> lender (loss recoveries)
    uint256 public toKsuLocking; // anyone -> KSULocking (ecosystem fees)
    uint256 public ksuLockingToLenders; // KSULocking -> lender (fee claims)
    uint256 public lpToFeeManager; // LendingPool -> FeeManager (fees paid)
    mapping(address => uint256) public lpPaidTo; // per lender
    mapping(address => uint256) public ppPaidTo; // per lender
    mapping(address => uint256) public sentBy; // per lender
    // ― ecosystem fee emissions, measured at the emission (FeeManager -> KSULocking inside `KSULocking.emitFees`, after
    // its activation and eligibility check and before it divides the amount by `activeFeeShares`) ―
    uint256 public feeEmissions; // emissions with a non-zero amount
    uint256 public feeEmissionsBelowOneActiveRksu; // of which: fewer than 1 rKSU of fee shares active at the emission

    constructor() ERC20("USD Coin (blocklist mock)", "USDC") {
        issuer = msg.sender;
    }

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address account, uint256 value) external {
        _mint(account, value);
    }

    function setBlocked(address account, bool blocked) external {
        require(msg.sender == issuer, "issuer");
        isBlocked[account] = blocked;
    }

    function setTaps(address lendingPool_, address pendingPool_, address ksuLocking_, address feeManager_) external {
        require(msg.sender == issuer, "issuer");
        lendingPool = lendingPool_;
        pendingPool = pendingPool_;
        ksuLocking = ksuLocking_;
        feeManager = feeManager_;
    }

    function setTracked(address account, bool tracked) external {
        require(msg.sender == issuer, "issuer");
        isTracked[account] = tracked;
    }

    mapping(address => bool) public isTranche;

    function setTranche(address tranche) external {
        require(msg.sender == issuer, "issuer");
        isTranche[tranche] = true;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && isBlocked[from]) revert Blocked(from);
        if (to != address(0) && isBlocked[to]) revert Blocked(to);
        super._update(from, to, value);

        if (isTracked[to]) {
            if (from == lendingPool) {
                lpToLenders += value;
                lpPaidTo[to] += value;
            } else if (from == pendingPool) {
                ppToLenders += value;
                ppPaidTo[to] += value;
            } else if (isTranche[from]) {
                trancheToLenders += value;
            } else if (from == ksuLocking) {
                ksuLockingToLenders += value;
            }
        }
        if (isTracked[from] && to != address(0)) {
            lendersToProtocol += value;
            sentBy[from] += value;
        }
        if (to == ksuLocking && to != address(0)) {
            toKsuLocking += value;
            if (from == feeManager && from != address(0) && value > 0) {
                ++feeEmissions;
                if (IActiveFeeShares(to).activeFeeShares() < 1e18) ++feeEmissionsBelowOneActiveRksu;
            }
        }
        if (from == lendingPool && to == feeManager && to != address(0)) lpToFeeManager += value;
    }
}
