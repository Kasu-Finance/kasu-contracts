// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.23;

import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts/utils/math/SafeCast.sol";

import "../interfaces/lendingPool/ILendingPoolErrors.sol";
import "../interfaces/lendingPool/IFixedTermDeposit.sol";
import "../interfaces/lendingPool/ILendingPoolManager.sol";
import "../interfaces/lendingPool/ILendingPoolTranche.sol";
import "../interfaces/lendingPool/ILendingPoolStoppable.sol";
import "../interfaces/clearing/IClearingCoordinator.sol";
import "../interfaces/ISystemVariables.sol";
import {TaskStatus} from "../interfaces/clearing/IClearingStepsData.sol";
import "../../shared/AddressLib.sol";
import "../../shared/CommonErrors.sol";

/**
 * @notice Struct to track fixed term deposit clearing per epoch.
 * @custom:member nextIndexToProcess Index of the next fixed term deposit to process for the lending pool.
 * @custom:member status Status of the fixed term deposit clearing for the lending pool.
 */
struct FixedTermDepositsEpoch {
    uint256 nextIndexToProcess;
    TaskStatus status;
}

/**
 * @title FixedTermDeposit contract.
 * @notice Contract to set and lock users' lending pool tranche fixed term deposits.
 * @dev Fixed term deposits are locked for a specific duration in return for a fixed interest rate.
 * Users can request to withdraw their fixed term deposits before the lock duration ends.
 * If the user requests a withdrawal, the withdrawal is triggered during the clearing process with the highest priority.
 * If the user does not request a withdrawal, the fixed term deposit is unlocked after the lock duration ends and tranche tokens are returned to the user.
 * The clearing process calculates the interest rate difference and mints or burns tranche shares accordingly.
 */
contract FixedTermDeposit is Initializable, IFixedTermDeposit {
    /// @notice System variables contract.
    ISystemVariables private immutable _systemVariables;

    /// @notice Lending pool manager contract.
    ILendingPoolManager private _lendingPoolManager;

    /// @notice Clearing coordinator contract.
    IClearingCoordinator private _clearingCoordinator;

    /// @dev Lending pool fixed term deposit configurations.
    mapping(address lendingPool => mapping(uint256 configId => FixedTermDepositConfig)) private
        _lendingPoolFixedTermDepositConfigurations;

    /// @dev Count of fixed term deposit configurations for a lending pool.
    mapping(address lendingPool => uint256 configCount) public lendingPoolFixedTermDepositConfigCount;

    /// @dev Withdrawal configuration for a lending pool.
    mapping(address lendingPool => LendingPoolWithdrawalConfiguration) private _lendingPoolWithdrawalConfiguration;

    /// @dev Ids of active locked fixed term deposits for a lending pool.
    mapping(address lendingPool => uint256[] fixedTermDepositIds) private _lendingPoolFixedTermDepositIds;

    /// @dev Id to fixed term deposit lock mapping.
    mapping(address lendingPool => mapping(uint256 id => UserLendingPoolFixedTermDeposit)) private
        _lendingPoolFixedTermDepositIdToLock;

    /// @dev Next fixed term deposit id for a lending pool.
    mapping(address lendingPool => uint256 nextId) private _lendingPoolFixedTermDepositNextId;

    /// @dev Allowlist of users for fixed term deposit configuration for a lending pool.
    mapping(address lendingPool => mapping(uint256 configId => mapping(address user => bool isAllowed))) public
        fixedTermDepositsAllowlist;

    /// @dev Clearing data for lending pool fixed term deposits per epoch.
    mapping(address lendingPool => mapping(uint256 epoch => FixedTermDepositsEpoch)) private
        _fixedTermDepositsClearingPerEpoch;

    /* ========== CONSTRUCTOR ========== */

    /**
     * @notice Constructor.
     * @param systemVariables_ System variables contract address.
     */
    constructor(ISystemVariables systemVariables_) {
        AddressLib.checkIfZero(address(systemVariables_));
        _systemVariables = systemVariables_;

        _disableInitializers();
    }

    /**
     * @notice Initializes the fixed term deposit contract.
     * @param lendingPoolManager_ Lending pool manager address.
     * @param clearingCoordinator_ Clearing coordinator address.
     */
    function initialize(ILendingPoolManager lendingPoolManager_, IClearingCoordinator clearingCoordinator_)
        external
        initializer
    {
        AddressLib.checkIfZero(address(lendingPoolManager_));
        AddressLib.checkIfZero(address(clearingCoordinator_));
        _lendingPoolManager = lendingPoolManager_;
        _clearingCoordinator = clearingCoordinator_;
    }

    /* ========== EXTERNAL VIEW FUNCTIONS ========== */

    /**
     * @notice Status of the lending pool fixed term deposit clearing for an epoch.
     * @param lendingPool Lending pool address.
     * @param epoch Epoch number.
     * @return TaskStatus Status of the fixed term deposit clearing for the lending pool.
     */
    function fixedTermDepositsClearingPerEpochStatus(address lendingPool, uint256 epoch)
        external
        view
        returns (TaskStatus)
    {
        return _fixedTermDepositsClearingPerEpoch[lendingPool][epoch].status;
    }

    /**
     * @notice Lending pool fixed term deposit details.
     * @param lendingPool Lending pool address.
     * @param fixedTermDepositId Id of the fixed term deposit.
     * @return Lending pool fixed term deposit details of the id.
     */
    function lendingPoolFixedTermDeposit(address lendingPool, uint256 fixedTermDepositId)
        external
        view
        returns (UserLendingPoolFixedTermDeposit memory)
    {
        return _lendingPoolFixedTermDeposit(lendingPool, fixedTermDepositId);
    }

    /**
     * @notice Count of fixed term deposit configurations for a lending pool.
     * @param lendingPool Lending pool address.
     * @return Count of fixed term deposit configurations for a lending pool..
     */
    function lendingPoolFixedTermDepositsCount(address lendingPool) external view returns (uint256) {
        return _lendingPoolFixedTermDepositIds[lendingPool].length;
    }

    /**
     * @notice List of active locked fixed term deposit ids for a lending pool.
     * @param lendingPool Lending pool address.
     * @return List of active locked fixed term deposit ids for a lending pool.
     */
    function lendingPoolFixedTermDepositIds(address lendingPool) external view returns (uint256[] memory) {
        return _lendingPoolFixedTermDepositIds[lendingPool];
    }

    /**
     * @notice Tranche address for a fixed term deposit configuration.
     * @param lendingPool Lending pool address.
     * @param configId Id of the fixed term deposit configuration.
     * @return tranche Tranche address.
     */
    function configIdTranche(address lendingPool, uint256 configId) external view returns (address tranche) {
        return _lendingPoolFixedTermDepositConfigurations[lendingPool][configId].tranche;
    }

    /**
     * @notice Fixed term deposit configuration for a lending pool.
     * @param lendingPool Lending pool address.
     * @param configId Id of the fixed term deposit configuration.
     * @return Fixed term deposit configuration.
     */
    function lendingPoolFixedTermConfig(address lendingPool, uint256 configId)
        external
        view
        returns (FixedTermDepositConfig memory)
    {
        return _lendingPoolFixedTermDepositConfigurations[lendingPool][configId];
    }

    /**
     * @notice Withdrawal configuration details for the lending pool.
     * @dev Number of epochs in advance to request a withdrawal and cancel a withdrawal request.
     * @param lendingPool Lending pool address.
     * @return Withdrawal configuration details.
     */
    function lendingPoolWithdrawalConfiguration(address lendingPool)
        external
        view
        returns (LendingPoolWithdrawalConfiguration memory)
    {
        return _lendingPoolWithdrawalConfiguration[lendingPool];
    }

    /**
     * @notice Verify the fixed term deposit parameters.
     * @dev Revert if the parameters are invalid, including when the tranche has no minimum deposit
     * (`FixedTermDepositNoMinimum`). Called when a fixed-term deposit is requested and on a manual lock.
     * @param user User address.
     * @param lendingPool Lending pool address.
     * @param tranche Tranche address.
     * @param configId Id of the fixed term deposit configuration.
     */
    function verifyFixedTermDepositParameters(address user, address lendingPool, address tranche, uint256 configId)
        public
        view
    {
        _verifyConfigId(lendingPool, configId);

        FixedTermDepositConfig storage fixedTermDepositConfig =
            _lendingPoolFixedTermDepositConfigurations[lendingPool][configId];

        if (fixedTermDepositConfig.fixedTermDepositStatus == FixedTermDepositStatus.WHITELISTED_ONLY) {
            if (!fixedTermDepositsAllowlist[lendingPool][configId][user]) {
                revert UserNotWhitelistedForFixedTermDeposit(lendingPool, configId, user);
            }
        } else if (fixedTermDepositConfig.fixedTermDepositStatus == FixedTermDepositStatus.DISABLED) {
            revert FixedTermDepositDisabled(lendingPool, configId);
        }

        if (fixedTermDepositConfig.tranche != tranche) {
            revert InvalidTrancheForFixedTermDeposit(lendingPool, configId, fixedTermDepositConfig.tranche, tranche);
        }

        // a fixed term needs a minimum deposit: without one the automatic lock at clearing is always skipped, so the
        // request is refused up front instead of quietly becoming a flexible position
        (uint256 minDepositAmount,) = ILendingPool(lendingPool).trancheConfigurationDepositLimits(tranche);
        if (minDepositAmount == 0) revert FixedTermDepositNoMinimum(lendingPool, tranche);
    }

    /* ========== EXTERNAL MUTATIVE FUNCTIONS ========== */

    /**
     * @notice Add a fixed term deposit configuration to a lending pool.
     * @param lendingPool Lending pool address.
     * @param tranche Tranche address.
     * @param epochLockDuration Duration of the lock in epochs.
     * @param epochInterestRate Interest rate for the lock.
     * @param whitelistedOnly Flag to allow only whitelisted users to lock. If false everyone can lock.
     * @return fixedTermConfigId Fixed term deposit configuration id.
     */
    function addLendingPoolTrancheFixedTermDeposit(
        address lendingPool,
        address tranche,
        uint256 epochLockDuration,
        uint256 epochInterestRate,
        bool whitelistedOnly
    ) external onlyLendingPoolManager verifyTranche(lendingPool, tranche) returns (uint256 fixedTermConfigId) {
        _verifyTrancheInterestRate(epochInterestRate);

        if (epochLockDuration == 0) {
            revert InvalidConfiguration();
        }

        FixedTermDepositStatus fixedTermDepositStatus =
            whitelistedOnly ? FixedTermDepositStatus.WHITELISTED_ONLY : FixedTermDepositStatus.EVERYONE;

        lendingPoolFixedTermDepositConfigCount[lendingPool]++;
        fixedTermConfigId = lendingPoolFixedTermDepositConfigCount[lendingPool];

        _lendingPoolFixedTermDepositConfigurations[lendingPool][fixedTermConfigId] = FixedTermDepositConfig({
            tranche: tranche,
            epochInterestRate: SafeCast.toUint64(epochInterestRate),
            epochLockDuration: SafeCast.toUint16(epochLockDuration),
            fixedTermDepositStatus: fixedTermDepositStatus
        });

        emit LendingPoolTrancheFixedTermDepositConfigAdded(
            lendingPool, tranche, fixedTermConfigId, epochLockDuration, epochInterestRate, fixedTermDepositStatus
        );
    }

    /**
     * @notice Update the fixed term deposit status for a lending pool.
     * @param lendingPool Lending pool address.
     * @param fixedTermConfigId Id of the fixed term deposit configuration.
     * @param fixedTermDepositStatus New status of the fixed term deposit.
     */
    function updateLendingPoolTrancheFixedInterestStatus(
        address lendingPool,
        uint256 fixedTermConfigId,
        FixedTermDepositStatus fixedTermDepositStatus
    ) external onlyLendingPoolManager {
        _verifyConfigId(lendingPool, fixedTermConfigId);

        FixedTermDepositConfig storage fixedTermDepositConfig =
            _lendingPoolFixedTermDepositConfigurations[lendingPool][fixedTermConfigId];

        if (fixedTermDepositConfig.fixedTermDepositStatus != fixedTermDepositStatus) {
            fixedTermDepositConfig.fixedTermDepositStatus = fixedTermDepositStatus;

            emit LendingPoolTrancheFixedTermDepositConfigStatusUpdated(
                lendingPool, fixedTermConfigId, fixedTermDepositStatus
            );
        }
    }

    /**
     * @notice Update the withdrawal configuration for a lending pool.
     * @param lendingPool Lending pool address.
     * @param withdrawalConfiguration Withdrawal configuration details.
     */
    function updateLendingPoolWithdrawalConfiguration(
        address lendingPool,
        LendingPoolWithdrawalConfiguration calldata withdrawalConfiguration
    ) external onlyLendingPoolManager {
        if (withdrawalConfiguration.cancelRequestEpochsInAdvance > withdrawalConfiguration.requestEpochsInAdvance) {
            revert InvalidConfiguration();
        }

        _lendingPoolWithdrawalConfiguration[lendingPool] = withdrawalConfiguration;

        emit LendingPoolWithdrawalConfigurationUpdated(lendingPool, withdrawalConfiguration);
    }

    /**
     * @notice Update the fixed term deposit allowlist for a lending pool.
     * @dev This is only applicable for fixed term deposits with status WHITELISTED_ONLY.
     * @param lendingPool Lending pool address.
     * @param configId Id of the fixed term deposit configuration.
     * @param users List of users to update the allowlist.
     * @param isAllowedList List of booleans to set the allowlist status.
     */
    function updateFixedTermDepositAllowlist(
        address lendingPool,
        uint256 configId,
        address[] calldata users,
        bool[] calldata isAllowedList
    ) external onlyLendingPoolManager {
        _verifyConfigId(lendingPool, configId);

        if (users.length != isAllowedList.length) {
            revert InvalidArrayLength();
        }

        for (uint256 i; i < users.length; ++i) {
            if (fixedTermDepositsAllowlist[lendingPool][configId][users[i]] != isAllowedList[i]) {
                fixedTermDepositsAllowlist[lendingPool][configId][users[i]] = isAllowedList[i];

                emit FixedTermDepositUserAllowlistUpdated(lendingPool, configId, users[i], isAllowedList[i]);
            }
        }
    }

    /**
     * @notice End a fixed term deposit for a lending pool early.
     * @dev Cannot be called during clearing time.
     * This should only be called by the lending pool manager.
     * User gets returned the tranche shares.
     * @param lendingPool Lending pool address.
     * @param fixedTermDepositId Id of the fixed term deposit.
     * @param arrayIndex Index of the fixed term deposit in the array.
     */
    function endFixedTermDeposit(address lendingPool, uint256 fixedTermDepositId, uint256 arrayIndex)
        external
        onlyLendingPoolManager
        verifyFixedDepositId(lendingPool, fixedTermDepositId)
        verifyClearingNotPending(lendingPool)
    {
        _endFixedTermDepositById(lendingPool, fixedTermDepositId, arrayIndex);
    }

    /**
     * @notice Exit a fixed term deposit of a stopped lending pool.
     * @dev Called through the lending pool manager by the lender who owns the lock.
     * A stopped pool pays no interest, so the lock has nothing left to earn: the lender receives exactly the locked
     * tranche shares, with no penalty and no premium. Interest already applied by completed clearings stays applied.
     * Allowed at any time except while the fixed term step (clearing step 1) of the pool is half processed, because
     * removing a lock moves another lock inside the array that step iterates.
     * @param user Lender that owns the lock.
     * @param lendingPool Lending pool address.
     * @param fixedTermDepositId Id of the fixed term deposit.
     * @param arrayIndex Index of the fixed term deposit in the array (a hint; searched when wrong).
     */
    function exitStoppedPoolFixedTermDeposit(
        address user,
        address lendingPool,
        uint256 fixedTermDepositId,
        uint256 arrayIndex
    )
        external
        onlyLendingPoolManager
        verifyFixedDepositId(lendingPool, fixedTermDepositId)
        verifyFixedDepositUser(user, lendingPool, fixedTermDepositId)
    {
        if (!_isLendingPoolStopped(lendingPool)) {
            revert ILendingPoolErrors.LendingPoolIsNotStopped();
        }

        uint256 clearingEpoch = _clearingCoordinator.nextLendingPoolClearingEpoch(lendingPool);
        if (_fixedTermDepositsClearingPerEpoch[lendingPool][clearingEpoch].status == TaskStatus.PENDING) {
            revert ILendingPoolErrors.ClearingIsPending();
        }

        _endFixedTermDepositById(lendingPool, fixedTermDepositId, arrayIndex);
    }

    /**
     * @notice Lock a fixed term deposit automatically.
     * @dev This should only be called by the pending pool contract during the clearing process when user deposit is accepted.
     * The lock starts at the epoch being cleared, which is the epoch its shares are created in: it is paid the fixed
     * rate for the next `epochLockDuration` clearings. A deposit request that waited through a late clearing and is
     * accepted in a later epoch therefore still gets its full term. The part of a request a clearing does not accept is
     * rejected and refunded: it is never carried to the next clearing.
     * Zero shares (a dust acceptance that rounds down) create no lock, without reverting the clearing.
     * Shares worth less than `requestMinimumDepositAmount`, the tranche minimum the request was checked against when it
     * was made, create no lock either (REFIX-2, D-2), without reverting the clearing: the accepted shares stay with the
     * lender as flexible shares and `FixedTermDepositAutoLockSkipped` is emitted. Step 4 can accept any part of a
     * request (pro-rata acceptance, split over target tranches), so the floor keeps every automatic lock worth at least
     * a minimum-sized deposit. The live minimum is not read: a change of the tranche minimum after the request (to any
     * value, zero included) does not change whether its accepted shares are locked, and every lender of a clearing is
     * judged by the rule of their own request. A request made before the upgrade carries zero: no floor applies, as
     * under the code it was made with.
     * @param user User address.
     * @param lendingPool Lending pool address.
     * @param tranche Tranche address.
     * @param trancheShares Amount of tranche shares to lock.
     * @param configId Id of the fixed term deposit configuration.
     * @param requestMinimumDepositAmount Tranche minimum deposit amount the request was checked against.
     * The sixth parameter (epoch number of the deposit request) is kept for the interface and not used.
     */
    function lockFixedTermDepositAutomatically(
        address user,
        address lendingPool,
        address tranche,
        uint256 trancheShares,
        uint256 configId,
        uint256, /* epochNumber */
        uint256 requestMinimumDepositAmount
    ) external verifyPendingPool(lendingPool, msg.sender) {
        if (trancheShares == 0) return;

        // checked before the floor so a stopped pool still reverts, as before
        if (_isLendingPoolStopped(lendingPool)) revert ILendingPoolErrors.LendingPoolIsStopped();

        if (_skipAutoLockBelowMinimum(user, lendingPool, tranche, trancheShares, configId, requestMinimumDepositAmount))
        {
            return;
        }

        _lockFixTermDeposit(
            user,
            lendingPool,
            tranche,
            trancheShares,
            configId,
            _clearingCoordinator.nextLendingPoolClearingEpoch(lendingPool)
        );
    }

    /**
     * @notice Lock a fixed term deposit manually.
     * @dev This is called by the user to manually lock already owned tranche shares for a fixed term deposit.
     * Cannot be called while the pool's clearing is pending, so the current epoch's clearing has either not started
     * or has ended. The lock starts at the current epoch and is paid the fixed rate only from the next epoch's clearing
     * on, for `epochLockDuration` clearings: the epochs it is locked for the whole of.
     * Reverts in a stopped pool (checked first), for zero shares, when the tranche's minimum deposit amount is zero
     * (fail closed: no floor configured), and for shares worth less than that minimum at lock time. The minimum bounds the number of locks a given amount of capital can add to the per-clearing loop; it
     * applies to the whole lock, also when it is the lender's entire position. The value is `previewMint(shares)`,
     * the asset amount the shares stand for rounded up, as on the automatic path (L-FT2): a position of exactly the
     * minimum can be locked.
     * @param user User address.
     * @param lendingPool Lending pool address.
     * @param tranche Tranche address.
     * @param trancheShares Amount of tranche shares to lock.
     * @param configId Id of the fixed term deposit configuration.
     */
    function lockFixedTermDepositManually(
        address user,
        address lendingPool,
        address tranche,
        uint256 trancheShares,
        uint256 configId
    ) external onlyLendingPoolManager verifyTranche(lendingPool, tranche) verifyClearingNotPending(lendingPool) {
        if (_isLendingPoolStopped(lendingPool)) revert ILendingPoolErrors.LendingPoolIsStopped();

        verifyFixedTermDepositParameters(user, lendingPool, tranche, configId);

        if (trancheShares == 0) {
            revert FixedTermDepositZeroShares(lendingPool);
        }

        (uint256 minDepositAmount,) = ILendingPool(lendingPool).trancheConfigurationDepositLimits(tranche);
        if (minDepositAmount == 0) {
            revert FixedTermDepositNoMinimum(lendingPool, tranche);
        }
        uint256 lockAssets = ILendingPoolTranche(tranche).previewMint(trancheShares);
        if (lockAssets < minDepositAmount) {
            revert FixedTermDepositBelowMinimum(lendingPool, tranche, minDepositAmount, lockAssets);
        }

        _lockFixTermDeposit(user, lendingPool, tranche, trancheShares, configId, _systemVariables.currentEpochNumber());
    }

    /**
     * @notice Apply fixed term interests to the fixed term deposits.
     * @dev This should only be called by the clearing coordinator.
     * Calls lending pool to apply the fixed rate interests to the fixed term deposits.
     * Lending pool calculated the difference of the base interest rate and the fixed rate interest and mints or burns tranche shares accordingly.
     * Rule (F7): the clearing of epoch `t` applies the fixed rate to a lock only if
     * `epochLockNumber < t <= epochUnlockNumber`, i.e. for the epochs the lock was held for the whole of. A lock is
     * therefore paid exactly `epochLockDuration` times, whether it was made automatically or manually.
     * Rule (F1): in a stopped pool no fixed rate difference is applied; matured locks are still released.
     * @param lendingPool Lending pool address.
     * @param targetEpoch Epoch number to apply the interests.
     * @param batchSize Amount of fixed term deposits to process in this transaction.
     */
    function applyFixedTermInterests(address lendingPool, uint256 targetEpoch, uint256 batchSize)
        external
        onlyClearingCoordinator
    {
        if (_fixedTermDepositsClearingPerEpoch[lendingPool][targetEpoch].status == TaskStatus.UNINITIALIZED) {
            _initializeLendingPoolFixedTermDepositsProcessing(lendingPool, targetEpoch);

            if (_fixedTermDepositsClearingPerEpoch[lendingPool][targetEpoch].status == TaskStatus.ENDED) {
                return;
            }
        } else if (_fixedTermDepositsClearingPerEpoch[lendingPool][targetEpoch].status == TaskStatus.ENDED) {
            revert FixedTermDepositsAlreadyProcessed(lendingPool, targetEpoch);
        }

        if (batchSize == 0) {
            return;
        }

        uint256 endingIndexInclusive;
        uint256 i;
        {
            uint256 nextIndexToProcess = _fixedTermDepositsClearingPerEpoch[lendingPool][targetEpoch].nextIndexToProcess;
            if (batchSize <= nextIndexToProcess) {
                unchecked {
                    endingIndexInclusive = nextIndexToProcess - (batchSize - 1);
                }
            }
            i = nextIndexToProcess;
        }

        // a stopped pool pays no interest of any kind: locks are only released at maturity
        bool isStopped = _isLendingPoolStopped(lendingPool);

        while (i >= endingIndexInclusive) {
            _processFixedTermDeposit(lendingPool, i, targetEpoch, isStopped);

            // if we've processed all requests, we can end the task
            if (i == 0) {
                _fixedTermDepositsClearingPerEpoch[lendingPool][targetEpoch].status = TaskStatus.ENDED;
                break;
            }

            unchecked {
                --i;
            }
        }

        _fixedTermDepositsClearingPerEpoch[lendingPool][targetEpoch].nextIndexToProcess = i;
    }

    /**
     * @notice Request a fixed term deposit withdrawal.
     * @dev The request can be made only if the withdrawal request is not too late according to the withdrawal configuration.
     * @param user User address.
     * @param lendingPool Lending pool address.
     * @param fixedTermDepositId Id of the fixed term deposit.
     */
    function requestFixedTermDepositWithdrawal(address user, address lendingPool, uint256 fixedTermDepositId)
        external
        onlyLendingPoolManager
        verifyFixedDepositId(lendingPool, fixedTermDepositId)
        verifyFixedDepositUser(user, lendingPool, fixedTermDepositId)
    {
        UserLendingPoolFixedTermDeposit storage deposit =
            _lendingPoolFixedTermDepositIdToLock[lendingPool][fixedTermDepositId];

        if (deposit.withdrawRequested) {
            revert FixedTermDepositWithdrawalAlreadyRequested(lendingPool, fixedTermDepositId);
        }

        // check if the withdrawal request is too late
        uint256 currentEpoch = _systemVariables.currentRequestEpoch();
        if (_verifyWithdrawalActionTime(
                currentEpoch,
                deposit.epochUnlockNumber,
                _lendingPoolWithdrawalConfiguration[lendingPool].requestEpochsInAdvance
            )) {
            revert FixedTermDepositWithdrawalRequestTooLate(
                lendingPool,
                fixedTermDepositId,
                _lendingPoolWithdrawalConfiguration[lendingPool].requestEpochsInAdvance,
                deposit.epochUnlockNumber,
                currentEpoch
            );
        }

        deposit.withdrawRequested = true;

        emit FixedTermDepositWithdrawalRequested(user, lendingPool, fixedTermDepositId);
    }

    /**
     * @notice Cancel a fixed term deposit withdrawal request.
     * @dev The request can be canceled only if the withdrawal request is not too late according to the withdrawal configuration.
     * @param user User address.
     * @param lendingPool Lending pool address.
     * @param fixedTermDepositId Id of the fixed term deposit.
     */
    function cancelFixedTermDepositWithdrawalRequest(address user, address lendingPool, uint256 fixedTermDepositId)
        external
        onlyLendingPoolManager
        verifyFixedDepositId(lendingPool, fixedTermDepositId)
        verifyFixedDepositUser(user, lendingPool, fixedTermDepositId)
    {
        UserLendingPoolFixedTermDeposit storage deposit =
            _lendingPoolFixedTermDepositIdToLock[lendingPool][fixedTermDepositId];

        if (!deposit.withdrawRequested) {
            revert FixedTermDepositWithdrawalNotRequested(lendingPool, fixedTermDepositId);
        }

        // check if the user can still cancel the request
        uint256 currentEpoch = _systemVariables.currentRequestEpoch();
        if (_verifyWithdrawalActionTime(
                currentEpoch,
                deposit.epochUnlockNumber,
                _lendingPoolWithdrawalConfiguration[lendingPool].cancelRequestEpochsInAdvance
            )) {
            revert FixedTermDepositWithdrawalRequestCancelTooLate(
                lendingPool,
                fixedTermDepositId,
                _lendingPoolWithdrawalConfiguration[lendingPool].cancelRequestEpochsInAdvance,
                deposit.epochUnlockNumber,
                currentEpoch
            );
        }

        deposit.withdrawRequested = false;

        emit FixedTermDepositWithdrawalRequestCancelled(user, lendingPool, fixedTermDepositId);
    }

    /* ========== INTERNAL MUTATIVE FUNCTIONS ========== */

    /// @dev REFIX-2, D-2: true (and emits `FixedTermDepositAutoLockSkipped`) if the automatic lock would be worth less
    /// than the minimum the request was checked against. Zero (a request made before the upgrade) is no floor. The
    /// value is the asset amount the shares were minted for, rounded up, so a deposit of exactly the minimum is not
    /// lost to the share conversion's rounding.
    function _skipAutoLockBelowMinimum(
        address user,
        address lendingPool,
        address tranche,
        uint256 trancheShares,
        uint256 configId,
        uint256 requestMinimumDepositAmount
    ) private returns (bool) {
        if (requestMinimumDepositAmount == 0) return false;
        uint256 lockAssets = ILendingPoolTranche(tranche).previewMint(trancheShares);
        if (lockAssets >= requestMinimumDepositAmount) return false;

        emit FixedTermDepositAutoLockSkipped(
            user, lendingPool, tranche, configId, trancheShares, lockAssets, requestMinimumDepositAmount
        );
        return true;
    }

    function _lockFixTermDeposit(
        address user,
        address lendingPool,
        address tranche,
        uint256 trancheShares,
        uint256 configId,
        uint256 epochNumber
    ) private {
        if (_isLendingPoolStopped(lendingPool)) {
            revert ILendingPoolErrors.LendingPoolIsStopped();
        }

        ILendingPoolTranche(tranche).transferFrom(user, address(this), trancheShares);

        uint256 epochLockEnd =
            epochNumber + _lendingPoolFixedTermDepositConfigurations[lendingPool][configId].epochLockDuration;

        uint256 fixedTermDepositId = _lendingPoolFixedTermDepositNextId[lendingPool];
        _lendingPoolFixedTermDepositNextId[lendingPool]++;

        _lendingPoolFixedTermDepositIdToLock[lendingPool][fixedTermDepositId] = UserLendingPoolFixedTermDeposit({
            user: user,
            fixedTermDepositConfigId: uint16(configId),
            epochLockNumber: uint32(epochNumber),
            epochUnlockNumber: uint32(epochLockEnd),
            withdrawRequested: false,
            trancheShares: trancheShares
        });

        _lendingPoolFixedTermDepositIds[lendingPool].push(fixedTermDepositId);

        emit FixedTermDepositLocked(
            user, lendingPool, fixedTermDepositId, configId, tranche, trancheShares, epochNumber, epochLockEnd
        );
    }

    /// @dev Clearing step 1 for the lock at `i`: fixed rate difference (F1, F7 rules), then release at maturity.
    function _processFixedTermDeposit(address lendingPool, uint256 i, uint256 targetEpoch, bool isStopped) private {
        uint256[] storage depositIds = _lendingPoolFixedTermDepositIds[lendingPool];

        UserLendingPoolFixedTermDeposit memory deposit = _lendingPoolFixedTermDepositFromArrayIndex(lendingPool, i);

        FixedTermDepositConfig memory depositConfig =
            _lendingPoolFixedTermDepositConfigurations[lendingPool][deposit.fixedTermDepositConfigId];

        // user locked tranche shares
        uint256 trancheShares = deposit.trancheShares;

        uint256 trancheBalanceBefore = ILendingPoolTranche(depositConfig.tranche).balanceOf(address(this));

        if (!isStopped && _isFixedRateEpoch(deposit, targetEpoch)) {
            ILendingPool(lendingPool)
                .applyFixedRateInterests(
                    deposit.user, depositConfig.tranche, trancheShares, depositConfig.epochInterestRate, targetEpoch
                );
        }

        uint256 trancheBalanceAfter = ILendingPoolTranche(depositConfig.tranche).balanceOf(address(this));

        uint256 userTrancheSharesAfter = trancheShares;
        if (trancheBalanceAfter > trancheBalanceBefore) {
            // add tranche shares to the user lock

            userTrancheSharesAfter = trancheShares + trancheBalanceAfter - trancheBalanceBefore;
        } else if (trancheBalanceAfter < trancheBalanceBefore) {
            // remove tranche shares from the user lock
            uint256 trancheSharesToReturn = trancheBalanceBefore - trancheBalanceAfter;

            if (trancheSharesToReturn > trancheShares) {
                // revert cannot burn more shares that the user deposit owns
                // this should never happen
                revert BadFixedTermDepositSharesBurned(lendingPool, depositIds[i], trancheSharesToReturn, trancheShares);
            }

            userTrancheSharesAfter = trancheShares - trancheSharesToReturn;
        }

        if (trancheShares != userTrancheSharesAfter) {
            // update user locked tranche shares
            _lendingPoolFixedTermDepositIdToLock[lendingPool][depositIds[i]].trancheShares = userTrancheSharesAfter;

            emit FixedTermDepositInterestApplied(lendingPool, depositIds[i], targetEpoch, userTrancheSharesAfter);
        }

        // check if the locked time has expired
        if (deposit.epochUnlockNumber <= targetEpoch) {
            // update memory deposit with the new tranche shares
            deposit.trancheShares = userTrancheSharesAfter;
            _endFixedTermDeposit(deposit, lendingPool, depositConfig.tranche, i);

            // check if the user has signaled to withdraw
            if (deposit.withdrawRequested && userTrancheSharesAfter > 0) {
                // request a priority withdraw
                IPendingPool(ILendingPool(lendingPool).pendingPool())
                    .requestPriorityWithdrawal(deposit.user, depositConfig.tranche, userTrancheSharesAfter, targetEpoch);
            }
        }
    }

    function _initializeLendingPoolFixedTermDepositsProcessing(address lendingPool, uint256 targetEpoch) private {
        uint256 totalFixedTermDeposits = _lendingPoolFixedTermDepositIds[lendingPool].length;

        FixedTermDepositsEpoch storage fixedTermDepositsEpoch =
            _fixedTermDepositsClearingPerEpoch[lendingPool][targetEpoch];
        if (totalFixedTermDeposits == 0) {
            fixedTermDepositsEpoch.status = TaskStatus.ENDED;
        } else {
            unchecked {
                fixedTermDepositsEpoch.nextIndexToProcess = totalFixedTermDeposits - 1;
            }
            fixedTermDepositsEpoch.status = TaskStatus.PENDING;
        }
    }

    function _endFixedTermDepositById(address lendingPool, uint256 fixedTermDepositId, uint256 arrayIndex) private {
        uint256 lendingPoolFixedTermDepositIdsLength = _lendingPoolFixedTermDepositIds[lendingPool].length;
        if (
            arrayIndex >= lendingPoolFixedTermDepositIdsLength
                || _lendingPoolFixedTermDepositIds[lendingPool][arrayIndex] != fixedTermDepositId
        ) {
            for (uint256 i; i < lendingPoolFixedTermDepositIdsLength; ++i) {
                if (_lendingPoolFixedTermDepositIds[lendingPool][i] == fixedTermDepositId) {
                    arrayIndex = i;
                    break;
                }
            }
        }

        UserLendingPoolFixedTermDeposit memory deposit =
            _lendingPoolFixedTermDepositFromArrayIndex(lendingPool, arrayIndex);

        FixedTermDepositConfig memory depositConfig =
            _lendingPoolFixedTermDepositConfigurations[lendingPool][deposit.fixedTermDepositConfigId];
        _endFixedTermDeposit(deposit, lendingPool, depositConfig.tranche, arrayIndex);
    }

    function _endFixedTermDeposit(
        UserLendingPoolFixedTermDeposit memory deposit,
        address lendingPool,
        address tranche,
        uint256 i
    ) private {
        uint256[] storage depositIds = _lendingPoolFixedTermDepositIds[lendingPool];

        // send shares back to the user
        ILendingPoolTranche(tranche).transfer(deposit.user, deposit.trancheShares);

        uint256 depositId = depositIds[i];

        emit FixedTermDepositEnded(lendingPool, depositId);

        // remove deposit from the list
        delete _lendingPoolFixedTermDepositIdToLock[lendingPool][depositId];
        uint256 depositIdsLastIndex = depositIds.length - 1;
        if (i < depositIdsLastIndex) {
            // can be unchecked as we already checked the same calculation in the if statement
            unchecked {
                depositIds[i] = depositIds[depositIdsLastIndex];
            }
        }
        depositIds.pop();
    }

    /* ========== INTERNAL VIEW FUNCTIONS ========== */

    function _lendingPoolFixedTermDepositFromArrayIndex(address lendingPool, uint256 arrayIndex)
        private
        view
        returns (UserLendingPoolFixedTermDeposit storage)
    {
        return _lendingPoolFixedTermDeposit(lendingPool, _lendingPoolFixedTermDepositIds[lendingPool][arrayIndex]);
    }

    function _lendingPoolFixedTermDeposit(address lendingPool, uint256 id)
        private
        view
        returns (UserLendingPoolFixedTermDeposit storage)
    {
        return _lendingPoolFixedTermDepositIdToLock[lendingPool][id];
    }

    /* ========== INTERNAL VIEW FUNCTIONS ========== */

    function _verifyWithdrawalActionTime(uint256 currentEpoch, uint256 unlockEpoch, uint256 requestEpochsInAdvance)
        private
        view
        returns (bool isTooLate)
    {
        if (currentEpoch < unlockEpoch) {
            unchecked {
                if (requestEpochsInAdvance > unlockEpoch - currentEpoch) {
                    isTooLate = true;
                }
            }
        } else if (currentEpoch == unlockEpoch) {
            if (requestEpochsInAdvance != 0 || _systemVariables.isClearingTime()) {
                isTooLate = true;
            }
        } else {
            isTooLate = true;
        }
    }

    /// @dev F7: the clearing of `targetEpoch` pays the fixed rate only for an epoch the lock was held for the whole of.
    function _isFixedRateEpoch(UserLendingPoolFixedTermDeposit memory deposit, uint256 targetEpoch)
        private
        pure
        returns (bool)
    {
        return deposit.epochLockNumber < targetEpoch && targetEpoch <= deposit.epochUnlockNumber;
    }

    function _isLendingPoolStopped(address lendingPool) private view returns (bool) {
        return ILendingPoolStoppable(lendingPool).isLendingPoolStopped();
    }

    function _verifyConfigId(address lendingPool, uint256 configId) private view {
        if (configId == 0 || lendingPoolFixedTermDepositConfigCount[lendingPool] < configId) {
            revert InvalidConfiguration();
        }
    }

    function _verifyTrancheInterestRate(uint256 interestRate) private view {
        if (interestRate == 0 || interestRate > _systemVariables.maxTrancheInterestRate()) {
            revert InvalidConfiguration();
        }
    }

    function _verifyTranche(address lendingPool, address tranche) private view {
        if (!ILendingPool(lendingPool).isLendingPoolTranche(tranche)) {
            revert ILendingPoolErrors.InvalidTranche(lendingPool, tranche);
        }
    }

    function _verifyFixedTermDepositId(address lendingPool, uint256 id) private view {
        if (id >= _lendingPoolFixedTermDepositNextId[lendingPool]) {
            revert InvalidFixedTermDepositId(lendingPool, id);
        }

        if (_lendingPoolFixedTermDepositIdToLock[lendingPool][id].user == address(0)) {
            revert InvalidFixedTermDepositId(lendingPool, id);
        }
    }

    function _verifyFixedTermDepositUser(address user, address lendingPool, uint256 id) private view {
        if (_lendingPoolFixedTermDepositIdToLock[lendingPool][id].user != user) {
            revert InvalidLendingPoolFixedTermDepositUser(lendingPool, id, user);
        }
    }

    function _onlyLendingPoolManager() private view {
        if (msg.sender != address(_lendingPoolManager)) {
            revert ILendingPoolErrors.OnlyLendingPoolManager();
        }
    }

    function _verifyClearingNotPending(address lendingPool) private view {
        if (_clearingCoordinator.isLendingPoolClearingPending(lendingPool)) {
            revert ILendingPoolErrors.ClearingIsPending();
        }
    }

    function _onlyClearingCoordinator() private view {
        if (msg.sender != address(_clearingCoordinator)) {
            revert ILendingPoolErrors.OnlyClearingCoordinator();
        }
    }

    /* ========== MODIFIERS ========== */

    modifier verifyFixedDepositId(address lendingPool, uint256 id) {
        _verifyFixedTermDepositId(lendingPool, id);
        _;
    }

    modifier verifyFixedDepositUser(address user, address lendingPool, uint256 id) {
        _verifyFixedTermDepositUser(user, lendingPool, id);
        _;
    }

    modifier onlyLendingPoolManager() {
        _onlyLendingPoolManager();
        _;
    }

    modifier onlyClearingCoordinator() {
        _onlyClearingCoordinator();
        _;
    }

    modifier verifyPendingPool(address lendingPool, address pendingPool) {
        if (
            !ILendingPoolManager(_lendingPoolManager).isLendingPool(lendingPool)
                || !(ILendingPool(lendingPool).pendingPool() == pendingPool)
        ) {
            revert OnlyPendingPool();
        }
        _;
    }

    modifier verifyTranche(address lendingPool, address tranche) {
        _verifyTranche(lendingPool, tranche);
        _;
    }

    modifier verifyClearingNotPending(address lendingPool) {
        _verifyClearingNotPending(lendingPool);
        _;
    }
}
