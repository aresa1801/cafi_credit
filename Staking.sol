// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";

/**
 * @title FlexibleAutoStaking
 * @dev Staking contract with adjustable lock periods and APYs, supports auto-compounding.
 */
contract FlexibleAutoStaking is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    IERC20 public immutable stakingToken;
    IERC20 public rewardToken;

    uint256 public constant SECONDS_PER_YEAR = 365 days;
    address public feeReceiver;

    struct LockOption {
        uint256 duration; // in seconds
        uint256 apy;      // in basis points (e.g., 1000 = 10%)
    }

    LockOption[] public lockOptions;

    struct StakeInfo {
        uint256 amount;
        uint256 stakeTime;
        uint256 unlockTime;
        bool claimed;
        bool autoStaking;
        uint256 compoundedAmount;
        uint256 lockIndex; // reference to lockOptions
    }

    mapping(address => StakeInfo[]) public stakes;
    uint256 public totalStaked;
    uint256 public rewardPoolBalance;

    event Staked(address indexed user, uint256 amount, uint256 lockIndex, bool autoStake);
    event Unstaked(address indexed user, uint256 principal, uint256 reward, uint256 stakeIndex);
    event AutoCompounded(address indexed user, uint256 stakeIndex, uint256 compoundedAmount);
    event RewardPoolFundsAdded(uint256 amount);
    event LockOptionUpdated(uint256 index, uint256 duration, uint256 apy);
    event LockOptionAdded(uint256 index, uint256 duration, uint256 apy);
    event LockOptionRemoved(uint256 index);
    event RewardTokenUpdated(address indexed newRewardToken);
    event FeeReceiverUpdated(address indexed newFeeReceiver);

    modifier onlyEOA() {
        require(msg.sender == tx.origin, "Caller must be EOA");
        _;
    }

    constructor(
        address _stakingToken,
        address _rewardToken,
        address _feeReceiver
    ) Ownable(msg.sender) {
        require(_stakingToken != address(0), "Invalid staking token");
        require(_rewardToken != address(0), "Invalid reward token");
        require(_feeReceiver != address(0), "Invalid fee receiver");

        stakingToken = IERC20(_stakingToken);
        rewardToken = IERC20(_rewardToken);
        feeReceiver = _feeReceiver;

        // default lock options
        lockOptions.push(LockOption({duration: 30 days, apy: 500}));  // 5%
        lockOptions.push(LockOption({duration: 60 days, apy: 1000})); // 10%
        lockOptions.push(LockOption({duration: 90 days, apy: 1500})); // 15%
    }

    /// @notice Stake tokens choosing lock option
    function stake(uint256 amount, uint256 lockIndex, bool autoStake) external nonReentrant onlyEOA {
        require(amount > 0, "Zero amount");
        require(lockIndex < lockOptions.length, "Invalid lock index");

        stakingToken.safeTransferFrom(msg.sender, address(this), amount);

        LockOption memory option = lockOptions[lockIndex];
        uint256 unlockTime = block.timestamp + option.duration;

        stakes[msg.sender].push(
            StakeInfo({
                amount: amount,
                stakeTime: block.timestamp,
                unlockTime: unlockTime,
                claimed: false,
                autoStaking: autoStake,
                compoundedAmount: 0,
                lockIndex: lockIndex
            })
        );

        totalStaked += amount;
        emit Staked(msg.sender, amount, lockIndex, autoStake);
    }

    /// @notice Calculate reward for a stake
    function calculateReward(address account, uint256 stakeIndex) public view returns (uint256) {
        require(stakeIndex < stakes[account].length, "Invalid stake index");

        StakeInfo memory info = stakes[account][stakeIndex];
        if (info.claimed) return 0;

        LockOption memory option = lockOptions[info.lockIndex];

        uint256 principal = info.amount + info.compoundedAmount;
        uint256 timeHeld = block.timestamp > info.unlockTime
            ? option.duration
            : block.timestamp - info.stakeTime;

        return (principal * option.apy * timeHeld) / (10000 * SECONDS_PER_YEAR);
    }

    /// @notice Unstake after lock ends, receive principal + rewards
    function unstake(uint256 stakeIndex) external nonReentrant onlyEOA {
        address account = msg.sender;
        require(stakeIndex < stakes[account].length, "Invalid stake index");

        StakeInfo storage info = stakes[account][stakeIndex];
        require(!info.claimed, "Already claimed");
        require(block.timestamp >= info.unlockTime, "Still locked");

        uint256 principal = info.amount;
        uint256 reward = calculateReward(account, stakeIndex);
        require(rewardPoolBalance >= reward, "Insufficient reward pool");

        info.claimed = true;
        totalStaked -= principal;
        rewardPoolBalance -= reward;

        stakingToken.safeTransfer(account, principal);
        rewardToken.safeTransfer(account, reward);

        emit Unstaked(account, principal, reward, stakeIndex);
    }

    /// @notice Compound rewards back into stake
    function compound(uint256 stakeIndex) external nonReentrant onlyEOA {
        address account = msg.sender;
        require(stakeIndex < stakes[account].length, "Invalid stake index");

        StakeInfo storage info = stakes[account][stakeIndex];
        require(!info.claimed, "Already claimed");
        require(info.autoStaking, "Auto-staking disabled");
        require(block.timestamp >= info.unlockTime, "Still locked");

        uint256 reward = calculateReward(account, stakeIndex);
        require(rewardPoolBalance >= reward, "Insufficient reward pool");

        LockOption memory option = lockOptions[info.lockIndex];

        info.stakeTime = block.timestamp;
        info.unlockTime = block.timestamp + option.duration;
        info.compoundedAmount += reward;
        rewardPoolBalance -= reward;

        emit AutoCompounded(account, stakeIndex, info.compoundedAmount);
    }

    /// @notice Owner: add reward pool
    function addRewardPoolFunds(uint256 amount) external onlyOwner {
        require(amount > 0, "Zero amount");
        rewardToken.safeTransferFrom(msg.sender, address(this), amount);
        rewardPoolBalance += amount;
        emit RewardPoolFundsAdded(amount);
    }

    /// @notice Owner: add a new lock option
    function addLockOption(uint256 duration, uint256 apy) external onlyOwner {
        require(duration > 0, "Duration must be > 0");
        require(apy <= 20000, "APY too high");
        lockOptions.push(LockOption({duration: duration, apy: apy}));
        emit LockOptionAdded(lockOptions.length - 1, duration, apy);
    }

    /// @notice Owner: update an existing lock option
    function updateLockOption(uint256 index, uint256 duration, uint256 apy) external onlyOwner {
        require(index < lockOptions.length, "Invalid index");
        require(duration > 0, "Duration must be > 0");
        require(apy <= 20000, "APY too high");

        lockOptions[index] = LockOption({duration: duration, apy: apy});
        emit LockOptionUpdated(index, duration, apy);
    }

    /// @notice Owner: remove a lock option
    function removeLockOption(uint256 index) external onlyOwner {
        require(index < lockOptions.length, "Invalid index");
        uint256 lastIndex = lockOptions.length - 1;
        if (index != lastIndex) {
            lockOptions[index] = lockOptions[lastIndex];
        }
        lockOptions.pop();
        emit LockOptionRemoved(index);
    }

    function updateRewardToken(address newRewardToken) external onlyOwner {
        require(newRewardToken != address(0), "Invalid token");
        rewardToken = IERC20(newRewardToken);
        emit RewardTokenUpdated(newRewardToken);
    }

    function updateFeeReceiver(address newFeeReceiver) external onlyOwner {
        require(newFeeReceiver != address(0), "Invalid fee receiver");
        feeReceiver = newFeeReceiver;
        emit FeeReceiverUpdated(newFeeReceiver);
    }

    /// @notice Get all stakes of a user
    function getStakes(address user) external view returns (StakeInfo[] memory) {
        return stakes[user];
    }

    /// @notice Get count of lock options
    function getLockOptionCount() external view returns (uint256) {
        return lockOptions.length;
    }
}
