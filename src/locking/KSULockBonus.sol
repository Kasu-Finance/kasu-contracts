// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.23;

import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import "./interfaces/IKSULockBonus.sol";
import "../shared/AddressLib.sol";

/**
 * @title KSULockBonus contract
 * @notice Contract to distribute KSU lock bonuses.
 * @dev Send KSU bonus tokens to this contract to distribute them to the KSU lockers
 * when requested by the KSU locking contract.
 * The locking contract pulls an exact amount through `sendBonus`; this contract grants no allowance.
 */
contract KSULockBonus is IKSULockBonus, Initializable {
    using SafeERC20 for IERC20;

    /// @notice KSU locking contract, the only caller of `sendBonus`.
    address public ksuLocking;

    /// @notice KSU token distributed as bonus.
    IERC20 public ksuToken;

    /* ========== CONSTRUCTOR ========== */

    constructor() {
        _disableInitializers();
    }

    /* ========== INITIALIZER ========== */

    /**
     * @notice Initializes the KSULockBonus contract.
     * @dev Callable only atomically: from the proxy constructor (fresh deployment with init data) or by the
     * proxy admin through `ProxyAdmin.upgradeAndCall` (live proxy). A transparent proxy never forwards a call
     * from its admin to the implementation, so a `msg.sender` equal to the admin can only come from
     * `upgradeToAndCall`. During the proxy constructor the proxy has no code yet.
     * Version 2: a proxy whose previous implementation was already initialized (version 1, open initializer)
     * can still be initialized here, once.
     * @param ksuLocking_ Address of the KSU locking contract.
     * @param ksuToken_ Address of the KSU token.
     */
    function initialize(address ksuLocking_, IERC20 ksuToken_) external reinitializer(2) {
        if (address(this).code.length != 0 && msg.sender != ERC1967Utils.getAdmin()) {
            revert OnlyProxyAdmin(msg.sender);
        }

        AddressLib.checkIfZero(ksuLocking_);
        AddressLib.checkIfZero(address(ksuToken_));

        ksuLocking = ksuLocking_;
        ksuToken = ksuToken_;
    }

    /* ========== EXTERNAL MUTATIVE FUNCTIONS ========== */

    /**
     * @notice Sends bonus KSU to the locking contract.
     * @dev Only the KSU locking contract. Sends the requested amount, or the whole balance if it is smaller.
     * @param requestedAmount Requested bonus amount.
     * @return sentAmount Bonus amount sent.
     */
    function sendBonus(uint256 requestedAmount) external returns (uint256 sentAmount) {
        address ksuLocking_ = ksuLocking;
        if (msg.sender != ksuLocking_) {
            revert OnlyKSULocking(msg.sender);
        }

        uint256 balance = ksuToken.balanceOf(address(this));
        sentAmount = requestedAmount < balance ? requestedAmount : balance;

        if (sentAmount > 0) {
            ksuToken.safeTransfer(ksuLocking_, sentAmount);
        }
    }
}
