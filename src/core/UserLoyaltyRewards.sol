// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.23;

import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";
import "./interfaces/IUserLoyaltyRewards.sol";
import "./interfaces/IKsuPrice.sol";
import "../shared/access/KasuAccessControllable.sol";
import "../shared/CommonErrors.sol";
import "../shared/AddressLib.sol";
import "./Constants.sol";

/**
 * @title User Loyalty Rewards Contract
 * @notice This contract is used to handle KSU rewards for users based on their active liquidity and loyalty level.
 * @dev Rewards only credit `userRewards`; no token moves until the user claims, so emission never depends on the
 * token balance. Every reward for an epoch is priced with one KSU price: the epoch snapshot passed by the user
 * manager, or the explicit price of an admin batch. A price outside [KSU_PRICE_MIN, KSU_PRICE_MAX] yields no reward.
 * The total emitted for an epoch is bounded by `maxEpochTotalReward` across both paths.
 * Credits are kept in storage appended for the KASU token. The credits of the implementation that paid the old KSU
 * token sit in retired slots that nothing reads, so no reward credited before the token switch is ever paid out.
 */
contract UserLoyaltyRewards is IUserLoyaltyRewards, KasuAccessControllable, Initializable {
    using SafeERC20 for IERC20;

    /// @notice Maximum epoch reward rate.
    uint256 private immutable MAX_REWARD_EPOCH_RATE = INTEREST_RATE_FULL_PERCENT / 20; // 5%

    /// @notice Highest per-epoch reward cap the admin can set: the whole KASU supply (1,000,000,000 tokens).
    uint256 public constant MAX_EPOCH_REWARD_CAP = 1_000_000_000e18;

    /// @notice KSU token price contract.
    /// @dev No longer read: rewards use the epoch snapshot or an explicit admin price. Kept so the constructor and
    /// the deployment scripts stay unchanged.
    IKsuPrice private immutable _ksuPrice;

    /// @notice KSU token contract.
    IERC20 private immutable _ksuToken;

    /// @notice User manager contract.
    address private _userManager;

    /// @notice Flag to enable/disable rewards emission.
    bool public doEmitRewards;

    /// @dev Retired: total of the rewards credited before the switch to the KASU token. Kept only to hold its storage
    /// slot and never read: credits from before the token switch are not carried over. Replaced by
    /// `totalUnclaimedRewards` at the end of the layout.
    /// On Base it still holds the old credits: a later implementation must never read it, give it a getter or reuse
    /// the slot.
    /// @custom:oz-renamed-from totalUnclaimedRewards
    uint256 private __deprecatedTotalUnclaimedRewards;

    /// @notice Mapping of loyalty level to reward rate per epoch.
    mapping(uint256 loyaltyLevel => uint256 epochRewardRate) public loyaltyEpochRewardRates;

    /// @dev Retired: per-user rewards credited before the switch to the KASU token. Kept only to hold its storage slot
    /// and never read: credits from before the token switch are not carried over. Replaced by `userRewards` at the
    /// end of the layout.
    /// On Base it still holds the old credits: a later implementation must never read it, give it a getter or reuse
    /// the slot.
    /// @custom:oz-renamed-from userRewards
    mapping(address user => uint256 rewardAmount) private __deprecatedUserRewards;

    /// @notice Maximum KSU reward that can be emitted to a single user within a single batch call.
    /// @dev Must be set to a non-zero value before emitUserLoyaltyRewardBatch can be used.
    uint256 public maxRewardPerUserPerBatch;

    /// @notice Maximum total KSU reward that can be emitted across a single batch call.
    /// @dev Must be set to a non-zero value before emitUserLoyaltyRewardBatch can be used.
    uint256 public maxBatchTotalReward;

    /// @notice Maximum KSU reward a single `emitUserLoyaltyReward` call (one user, one epoch) can credit.
    /// @dev Zero means the user manager path credits nothing. Larger rewards are cut to the cap, never reverted.
    uint256 public maxRewardPerUserPerEpoch;

    /// @notice Maximum total KSU reward that can be credited for one epoch, by the user manager and admin batches
    /// together.
    /// @dev Zero means nothing is credited. The user manager path cuts a reward to the remaining room; an admin
    /// batch that would exceed it reverts.
    uint256 public maxEpochTotalReward;

    /// @notice Total KSU reward credited for each epoch.
    mapping(uint256 epoch => uint256 emitted) public epochEmittedRewards;

    /// @notice Unclaimed reward of each user, in the token this implementation pays (`_ksuToken`).
    /// @dev Starts empty: rewards credited by an implementation that paid another token stay in the retired
    /// `__deprecatedUserRewards` slot and are never paid.
    mapping(address user => uint256 rewardAmount) public userRewards;

    /// @notice Total unclaimed rewards of users: the sum of `userRewards`.
    uint256 public totalUnclaimedRewards;

    /* ========== CONSTRUCTOR ========== */

    /**
     * @notice Constructor.
     * @param ksuPrice_ KSU token price contract.
     * @param ksuToken_ KSU token contract.
     * @param controller_ Kasu controller contract.
     */
    constructor(IKsuPrice ksuPrice_, IERC20 ksuToken_, IKasuController controller_)
        KasuAccessControllable(controller_)
    {
        AddressLib.checkIfZero(address(ksuPrice_));
        AddressLib.checkIfZero(address(ksuToken_));

        _ksuPrice = ksuPrice_;
        _ksuToken = ksuToken_;

        _disableInitializers();
    }

    /* ========== INITIALIZER ========== */

    /**
     * @notice Initializes the contract.
     * @param userManager_ User manager contract.
     * @param doEmitRewards_ Flag to enable/disable rewards emission.
     */
    function initialize(address userManager_, bool doEmitRewards_) external initializer {
        AddressLib.checkIfZero(address(userManager_));

        _userManager = userManager_;
        _setDoEmitRewards(doEmitRewards_);
    }

    /* ========== EXTERNAL MUTATIVE FUNCTIONS ========== */

    /**
     * @notice Emits user loyalty rewards.
     * @dev Only user manager contract can call this function, once per user and epoch, from the loyalty batch that
     * clearing waits for. It therefore never reverts on a price or a cap: a price outside
     * [KSU_PRICE_MIN, KSU_PRICE_MAX] credits nothing, and a reward above `maxRewardPerUserPerEpoch` or above the
     * epoch's remaining room under `maxEpochTotalReward` is cut (`UserLoyaltyRewardCapped`).
     * @param user User address.
     * @param epoch Epoch number.
     * @param userLoyaltyLevel User loyalty level.
     * @param amountDeposited Active amount deposited by user.
     * @param ksuEpochTokenPrice The KSU price snapshot of the epoch (SystemVariables.ksuEpochTokenPrice), the same
     * price the user manager used for the loyalty level.
     */
    function emitUserLoyaltyReward(
        address user,
        uint256 epoch,
        uint256 userLoyaltyLevel,
        uint256 amountDeposited,
        uint256 ksuEpochTokenPrice
    ) external {
        if (!doEmitRewards) {
            return;
        }

        if (msg.sender != _userManager) {
            revert OnlyUserManager();
        }

        uint256 ksuReward = _calculateReward(userLoyaltyLevel, amountDeposited, ksuEpochTokenPrice);

        if (ksuReward == 0) {
            return;
        }

        uint256 reward = ksuReward;

        uint256 perUserCap = maxRewardPerUserPerEpoch;
        if (reward > perUserCap) {
            reward = perUserCap;
        }

        uint256 emitted = epochEmittedRewards[epoch];
        uint256 epochCap = maxEpochTotalReward;
        uint256 room = epochCap > emitted ? epochCap - emitted : 0;
        if (reward > room) {
            reward = room;
        }

        if (reward < ksuReward) {
            emit UserLoyaltyRewardCapped(user, epoch, ksuReward, reward);
        }

        if (reward == 0) {
            return;
        }

        epochEmittedRewards[epoch] = emitted + reward;
        _creditReward(user, epoch, reward);
    }

    /**
     * @notice Enables or disables rewards emission.
     * @param doEmitRewards_ Flag to enable/disable rewards emission.
     */
    function setDoEmitRewards(bool doEmitRewards_) external onlyAdmin {
        _setDoEmitRewards(doEmitRewards_);
    }

    /**
     * @notice Sets reward rates per loyalty level.
     * @param loyaltyEpochRewardRatesInput Array of loyalty level and reward rate per epoch.
     */
    function setRewardRatesPerLoyaltyLevel(LoyaltyEpochRewardRateInput[] calldata loyaltyEpochRewardRatesInput)
        external
        onlyAdmin
    {
        for (uint256 i; i < loyaltyEpochRewardRatesInput.length; ++i) {
            if (loyaltyEpochRewardRatesInput[i].epochRewardRate > MAX_REWARD_EPOCH_RATE) {
                revert InvalidConfiguration();
            }

            loyaltyEpochRewardRates[loyaltyEpochRewardRatesInput[i].loyaltyLevel] =
            loyaltyEpochRewardRatesInput[i].epochRewardRate;

            emit UpdatedLoyaltyLevelRewardRate(
                loyaltyEpochRewardRatesInput[i].loyaltyLevel, loyaltyEpochRewardRatesInput[i].epochRewardRate
            );
        }
    }

    /**
     * @notice Emits user loyalty rewards for a batch of users.
     * @dev Only admin can call this function. Rows must be ordered by user address (ascending; rows of one user are
     * adjacent), so the per-user cap applies to the sum of a user's rows. Reverts if a user's sum exceeds
     * `maxRewardPerUserPerBatch`, the batch exceeds `maxBatchTotalReward`, or an epoch's total exceeds
     * `maxEpochTotalReward`. All three caps must be set.
     * @param userRewardInputs Array of user reward details.
     * @param ksuTokenPrice KSU token price used for every row, inside [KSU_PRICE_MIN, KSU_PRICE_MAX]. The live price is
     * never used: the admin states the price of the epochs being paid.
     */
    function emitUserLoyaltyRewardBatch(UserRewardInput[] calldata userRewardInputs, uint256 ksuTokenPrice)
        external
        onlyAdmin
    {
        uint256 perUserCap = maxRewardPerUserPerBatch;
        uint256 batchCap = maxBatchTotalReward;
        uint256 epochCap = maxEpochTotalReward;

        if (perUserCap == 0 || batchCap == 0 || epochCap == 0) {
            revert RewardCapsNotSet();
        }

        if (!_isUsableKsuPrice(ksuTokenPrice)) {
            revert KsuPriceOutOfRange(ksuTokenPrice);
        }

        uint256 batchTotal;
        uint256 userTotal;
        address previousUser;

        for (uint256 i; i < userRewardInputs.length; ++i) {
            UserRewardInput calldata input = userRewardInputs[i];

            if (i == 0 || input.user != previousUser) {
                if (i != 0 && input.user < previousUser) {
                    revert BatchNotSortedByUser();
                }
                previousUser = input.user;
                userTotal = 0;
            }

            uint256 ksuReward = _calculateReward(input.userLoyaltyLevel, input.amountDeposited, ksuTokenPrice);

            userTotal = _saturatingAdd(userTotal, ksuReward);
            if (userTotal > perUserCap) {
                revert PerUserCapExceeded(input.user, userTotal, perUserCap);
            }

            batchTotal = _saturatingAdd(batchTotal, ksuReward);
            if (batchTotal > batchCap) {
                revert BatchCapExceeded(batchTotal, batchCap);
            }

            if (ksuReward == 0) {
                continue;
            }

            uint256 epochTotal = _saturatingAdd(epochEmittedRewards[input.epoch], ksuReward);
            if (epochTotal > epochCap) {
                revert EpochCapExceeded(input.epoch, epochTotal, epochCap);
            }
            epochEmittedRewards[input.epoch] = epochTotal;

            _creditReward(input.user, input.epoch, ksuReward);
        }
    }

    /**
     * @notice Sets the reward caps enforced by emitUserLoyaltyRewardBatch.
     * @dev Both caps must be non-zero for batch emission to be enabled. Admin-only.
     * @param perUser Maximum KSU reward mintable to a single user within a single batch call.
     * @param perBatch Maximum total KSU reward mintable across a single batch call.
     */
    function setRewardCaps(uint256 perUser, uint256 perBatch) external onlyAdmin {
        maxRewardPerUserPerBatch = perUser;
        maxBatchTotalReward = perBatch;

        emit RewardCapsUpdated(perUser, perBatch);
    }

    /**
     * @notice Sets the caps that bound every epoch's rewards.
     * @dev Admin-only. `perEpoch` is at most `MAX_EPOCH_REWARD_CAP` and `perUser` at most `perEpoch`. Zero caps stop
     * the user manager path from crediting anything (it never reverts) and make admin batches revert.
     * @param perUser Maximum KSU reward one `emitUserLoyaltyReward` call (one user, one epoch) can credit.
     * @param perEpoch Maximum total KSU reward credited for one epoch, across both emission paths.
     */
    function setEpochRewardCaps(uint256 perUser, uint256 perEpoch) external onlyAdmin {
        if (perEpoch > MAX_EPOCH_REWARD_CAP || perUser > perEpoch) {
            revert InvalidConfiguration();
        }

        maxRewardPerUserPerEpoch = perUser;
        maxEpochTotalReward = perEpoch;

        emit EpochRewardCapsUpdated(perUser, perEpoch);
    }

    /**
     * @notice Claims user reward.
     * @param amount Reward amount to claim. If value is more than user's reward, the full reward will be claimed.
     */
    function claimReward(uint256 amount) external {
        uint256 reward = userRewards[msg.sender];

        if (amount > reward) {
            amount = reward;
        }

        uint256 ksuBalance = _ksuToken.balanceOf(address(this));

        if (ksuBalance < amount) {
            amount = ksuBalance;
        }

        if (amount == 0) {
            return;
        }

        userRewards[msg.sender] -= amount;
        totalUnclaimedRewards -= amount;

        // transfer reward to user
        _ksuToken.safeTransfer(msg.sender, amount);

        emit UserRewardClaimed(msg.sender, amount);
    }

    /* ========== INTERNAL MUTATIVE FUNCTIONS ========== */

    function _setDoEmitRewards(bool doEmitRewards_) private {
        if (doEmitRewards == doEmitRewards_) {
            return;
        }

        doEmitRewards = doEmitRewards_;

        if (doEmitRewards_) {
            emit LoyaltyRewardsEnabled();
        } else {
            emit LoyaltyRewardsDisabled();
        }
    }

    function _creditReward(address user, uint256 epoch, uint256 ksuReward) private {
        userRewards[user] += ksuReward;
        totalUnclaimedRewards += ksuReward;

        emit UserLoyaltyRewardsEmitted(user, epoch, ksuReward);
    }

    /* ========== INTERNAL VIEW FUNCTIONS ========== */

    /**
     * @dev Reward in KSU (18 decimals) for an active amount (6 decimals) at the level's epoch rate and the given price:
     * amount * rate / INTEREST_RATE_FULL_PERCENT * KSU_PRICE_MULTIPLIER / price * 1e12, rounded down once.
     * Never reverts: an unusable price or a missing rate gives 0, and a product that does not fit in 256 bits
     * saturates to type(uint256).max (every caller caps the result).
     */
    function _calculateReward(uint256 userLoyaltyLevel, uint256 amountDeposited, uint256 ksuTokenPrice)
        private
        view
        returns (uint256)
    {
        if (amountDeposited == 0 || !_isUsableKsuPrice(ksuTokenPrice)) {
            return 0;
        }

        uint256 epochRewardRate = loyaltyEpochRewardRates[userLoyaltyLevel];

        if (epochRewardRate == 0) {
            return 0;
        }

        // epochRewardRate <= MAX_REWARD_EPOCH_RATE (5e16), so the factor fits; only the product with the amount can
        // overflow. 1e12 is the difference in decimal places between KSU and USDC.
        (bool fits, uint256 product) = Math.tryMul(amountDeposited, epochRewardRate * 1e12);
        if (!fits) {
            return type(uint256).max;
        }

        // product * KSU_PRICE_MULTIPLIER / (price * INTEREST_RATE_FULL_PERCENT) <= product, so it cannot overflow.
        return Math.mulDiv(product, KSU_PRICE_MULTIPLIER, ksuTokenPrice * INTEREST_RATE_FULL_PERCENT);
    }

    function _saturatingAdd(uint256 a, uint256 b) private pure returns (uint256) {
        (bool fits, uint256 sum) = Math.tryAdd(a, b);
        return fits ? sum : type(uint256).max;
    }

    function _isUsableKsuPrice(uint256 ksuTokenPrice) private pure returns (bool) {
        return ksuTokenPrice >= KSU_PRICE_MIN && ksuTokenPrice <= KSU_PRICE_MAX;
    }
}
