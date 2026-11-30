// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.23;

import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import "./interfaces/IKsuPrice.sol";
import "../shared/interfaces/IKasuController.sol";
import "../shared/access/Roles.sol";
import "../shared/AddressLib.sol";
import "./Constants.sol";

/**
 * @title Manually set KSU token price
 * @notice Production price source for the KSU token, set by a dedicated price setter.
 * @dev Storage layout matches the `ManualKsuPrice` test mock (the price is a single uint256 at slot 0),
 * so a proxy that runs the mock can be upgraded in place and keep its price.
 * For that reason this contract does not inherit `KasuAccessControllable` (its storage gap would
 * occupy slot 0); it checks roles against the Kasu controller directly.
 *
 * Two write paths:
 * - `setKsuTokenPrice` (ROLE_KSU_PRICE_SETTER): at most one update per `MIN_UPDATE_INTERVAL`, and each
 *   update moves the price by at most `MAX_PRICE_CHANGE` relative to the current price. A compromised
 *   setter key can therefore move the price by at most 20% a day, which leaves the admin days to revoke
 *   the role before loyalty rewards (paid in KSU per USD of liquidity) move materially.
 * - `resetKsuTokenPrice` (ROLE_KASU_ADMIN, the Kasu multisig): sets any price inside the absolute range,
 *   for a market move larger than the setter's step.
 * Both paths keep the price inside [`MIN_KSU_PRICE`, `MAX_KSU_PRICE`].
 *
 * `initializePrice` sets a trusted price atomically with the upgrade (`ProxyAdmin.upgradeAndCall`) or the proxy
 * deployment, so no price written to the proxy before the upgrade survives it.
 */
contract KsuPriceManual is IKsuPrice, Initializable {
    /// @notice Lowest accepted price: 0.000001 USD per KSU (price has 18 decimals, KSU_PRICE_MULTIPLIER).
    uint256 public constant MIN_KSU_PRICE = KSU_PRICE_MIN;
    /// @notice Highest accepted price: 1,000,000 USD per KSU.
    uint256 public constant MAX_KSU_PRICE = KSU_PRICE_MAX;
    /// @notice Largest relative change of one setter update: 20% (FULL_PERCENT = 100%).
    uint256 public constant MAX_PRICE_CHANGE = 20_00;
    /// @notice Smallest time between two setter updates.
    uint256 public constant MIN_UPDATE_INTERVAL = 1 days;

    /// @dev KSU token price. Slot 0, same slot as in the `ManualKsuPrice` mock.
    uint256 private _ksuTokenPrice;

    /// @notice Timestamp of the last setter update.
    uint256 public lastPriceUpdate;

    /// @dev Kasu access control manager.
    IKasuController private immutable _controller;

    /* ========== EVENTS ========== */

    event KsuTokenPriceSet(address indexed setter, uint256 oldPrice, uint256 newPrice);

    /* ========== ERRORS ========== */

    error KsuPriceOutOfRange(uint256 price);
    error KsuPriceChangeTooLarge(uint256 oldPrice, uint256 newPrice);
    error KsuPriceUpdateTooSoon(uint256 nextUpdateTime);
    error KsuPriceNotSet();
    error OnlyProxyAdmin(address caller);

    /* ========== CONSTRUCTOR ========== */

    /**
     * @notice Constructor.
     * @param controller_ Kasu controller address.
     */
    constructor(IKasuController controller_) {
        AddressLib.checkIfZero(address(controller_));

        _controller = controller_;

        _disableInitializers();
    }

    /* ========== INITIALIZER ========== */

    /**
     * @notice Sets the starting price and restarts the setter's update interval.
     * @dev Callable once, and only atomically: from the proxy constructor (fresh deployment with init data) or by
     * the proxy admin through `ProxyAdmin.upgradeAndCall` (live proxy). A transparent proxy never forwards a call
     * from its admin to the implementation, so a `msg.sender` equal to the admin can only come from
     * `upgradeToAndCall`. During the proxy constructor the proxy has no code yet.
     * Overwrites whatever price the proxy held before the upgrade.
     * @param ksuTokenPrice_ Starting KSU token price in USD with 18 decimals, inside the absolute range.
     */
    function initializePrice(uint256 ksuTokenPrice_) external initializer {
        if (address(this).code.length != 0 && msg.sender != ERC1967Utils.getAdmin()) {
            revert OnlyProxyAdmin(msg.sender);
        }

        lastPriceUpdate = block.timestamp;
        _setPrice(_ksuTokenPrice, ksuTokenPrice_);
    }

    /* ========== EXTERNAL VIEW FUNCTIONS ========== */

    /**
     * @notice Get the current price of the KSU token.
     * @return Price of the KSU token in USD with 18 decimals.
     */
    function ksuTokenPrice() external view returns (uint256) {
        return _ksuTokenPrice;
    }

    /* ========== EXTERNAL MUTATIVE FUNCTIONS ========== */

    /**
     * @notice Updates the KSU token price within the per-update bounds.
     * @dev Only ROLE_KSU_PRICE_SETTER. The current price must be set (see `resetKsuTokenPrice`).
     * @param ksuTokenPrice_ New KSU token price in USD with 18 decimals.
     */
    function setKsuTokenPrice(uint256 ksuTokenPrice_) external {
        _checkRole(ROLE_KSU_PRICE_SETTER);

        uint256 oldPrice = _ksuTokenPrice;
        if (oldPrice == 0) {
            revert KsuPriceNotSet();
        }

        uint256 nextUpdateTime = lastPriceUpdate + MIN_UPDATE_INTERVAL;
        if (block.timestamp < nextUpdateTime) {
            revert KsuPriceUpdateTooSoon(nextUpdateTime);
        }

        uint256 maxChange = oldPrice * MAX_PRICE_CHANGE / FULL_PERCENT;
        if (ksuTokenPrice_ > oldPrice + maxChange || ksuTokenPrice_ < oldPrice - maxChange) {
            revert KsuPriceChangeTooLarge(oldPrice, ksuTokenPrice_);
        }

        lastPriceUpdate = block.timestamp;
        _setPrice(oldPrice, ksuTokenPrice_);
    }

    /**
     * @notice Sets the KSU token price with only the absolute range check.
     * @dev Only ROLE_KASU_ADMIN. Used for moves larger than the setter step. Restarts the setter's interval.
     * @param ksuTokenPrice_ New KSU token price in USD with 18 decimals.
     */
    function resetKsuTokenPrice(uint256 ksuTokenPrice_) external {
        _checkRole(ROLE_KASU_ADMIN);

        lastPriceUpdate = block.timestamp;
        _setPrice(_ksuTokenPrice, ksuTokenPrice_);
    }

    /* ========== INTERNAL FUNCTIONS ========== */

    function _setPrice(uint256 oldPrice, uint256 newPrice) private {
        if (newPrice < MIN_KSU_PRICE || newPrice > MAX_KSU_PRICE) {
            revert KsuPriceOutOfRange(newPrice);
        }

        _ksuTokenPrice = newPrice;

        emit KsuTokenPriceSet(msg.sender, oldPrice, newPrice);
    }

    function _checkRole(bytes32 role) private view {
        if (!_controller.hasRole(role, msg.sender)) {
            revert IAccessControl.AccessControlUnauthorizedAccount(msg.sender, role);
        }
    }
}
