// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.23;

import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";

/**
 * @title One-shot implementation that moves a fresh SystemVariables proxy onto the canonical epoch anchor.
 * @notice Not protocol code. A new deployment cannot pass the canonical anchor (Thu 6 Jun 2024 06:00 UTC) to
 * `SystemVariables.initialize`, which refuses an anchor older than one week, so deploy_1 initializes at the latest
 * epoch boundary of that anchor (same start times, epoch number 0). The proxy admin then, in two transactions of
 * `scripts/deploy/alignEpochAnchor.ts`:
 *   1. `ProxyAdmin.upgradeAndCall(proxy, this, alignEpochAnchor())` — writes the canonical anchor;
 *   2. `ProxyAdmin.upgradeAndCall(proxy, <the same production implementation>, "")` — back to production.
 * Only the anchor slot changes: epoch start times stay identical to the second (the move is a whole number of weeks),
 * the epoch number becomes the one of every other Kasu deployment. It must run before anything depends on the epoch
 * number (no pool, no fee schedule, no funds) and while the deployer still owns the ProxyAdmin (before deploy_3).
 * Replaces the 6aa0f91 `SystemVariablesMigration` flow, which re-ran `initialize` on a proxy left uninitialized;
 * deploy_1 now initializes every proxy in its constructor.
 */
contract SystemVariablesEpochAnchorMigration {
    /// @notice Canonical Kasu epoch 0 start: Thu, 6 Jun 2024 06:00:00 UTC (Base USDC, XDC AUDD, XDC USDC).
    uint256 public constant CANONICAL_EPOCH_ANCHOR = 1717653600;

    uint256 private constant EPOCH_DURATION = 1 weeks;

    /// @notice Storage slot of `SystemVariables._initialEpochStartTimestamp` (`forge inspect SystemVariables
    /// storageLayout`: slot 50, after `uint256[50] __gap`). Pinned by `SystemVariablesEpochAnchorMigrationTest`.
    uint256 public constant INITIAL_EPOCH_START_SLOT = 50;

    event EpochAnchorAligned(uint256 previousAnchor, uint256 newAnchor);

    error OnlyProxyAdmin(address caller);
    error AnchorNotOnCanonicalBoundary(uint256 currentAnchor);

    /**
     * @notice Writes the canonical anchor into the proxy's storage.
     * @dev Callable only through `ProxyAdmin.upgradeAndCall`: a transparent proxy never forwards a call from its admin
     * to the implementation, so `msg.sender` equal to the admin can only come from `upgradeToAndCall`. Refuses a
     * current anchor that is not a whole number of weeks after the canonical one (start times would move) and is a
     * no-op when it is already canonical.
     */
    function alignEpochAnchor() external {
        if (msg.sender != ERC1967Utils.getAdmin()) revert OnlyProxyAdmin(msg.sender);

        uint256 current;
        assembly {
            current := sload(INITIAL_EPOCH_START_SLOT)
        }
        if (current < CANONICAL_EPOCH_ANCHOR || (current - CANONICAL_EPOCH_ANCHOR) % EPOCH_DURATION != 0) {
            revert AnchorNotOnCanonicalBoundary(current);
        }

        assembly {
            sstore(INITIAL_EPOCH_START_SLOT, CANONICAL_EPOCH_ANCHOR)
        }
        emit EpochAnchorAligned(current, CANONICAL_EPOCH_ANCHOR);
    }
}
