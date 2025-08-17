// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/access/Ownable.sol";
import "./MyUSD.sol";
import "./Oracle.sol";
import "./MyUSDStaking.sol";

error Engine__InvalidAmount();
error Engine__UnsafePositionRatio();
error Engine__NotLiquidatable();
error Engine__InvalidBorrowRate();
error Engine__NotRateController();
error Engine__InsufficientCollateral();
error Engine__TransferFailed();

contract MyUSDEngine is Ownable {
    uint256 private constant COLLATERAL_RATIO = 150; // 150% collateralization required
    uint256 private constant LIQUIDATOR_REWARD = 10; // 10% reward for liquidators
    uint256 private constant SECONDS_PER_YEAR = 365 days;
    uint256 private constant PRECISION = 1e18;

    MyUSD private i_myUSD;
    Oracle private i_oracle;
    MyUSDStaking private i_staking;
    address private i_rateController;

    uint256 public borrowRate; // Annual interest rate for borrowers in basis points (1% = 100)

    // Total debt shares in the pool
    uint256 public totalDebtShares;

    // Exchange rate between debt shares and MyUSD (1e18 precision)
    uint256 public debtExchangeRate;
    uint256 public lastUpdateTime;

    mapping(address => uint256) public s_userCollateral;
    mapping(address => uint256) public s_userDebtShares;

    event CollateralAdded(address indexed user, uint256 indexed amount, uint256 price);
    event CollateralWithdrawn(address indexed withdrawer, uint256 indexed amount, uint256 price);
    event BorrowRateUpdated(uint256 newRate);
    event DebtSharesMinted(address indexed user, uint256 amount, uint256 shares);
    event DebtSharesBurned(address indexed user, uint256 amount, uint256 shares);
    event Liquidation(
        address indexed user,
        address indexed liquidator,
        uint256 amountForLiquidator,
        uint256 liquidatedUserDebt,
        uint256 price
    );

    modifier onlyRateController() {
        if (msg.sender != i_rateController) revert Engine__NotRateController();
        _;
    }

    constructor(
        address _oracle,
        address _myUSDAddress,
        address _stakingAddress,
        address _rateController
    ) Ownable(msg.sender) {
        i_oracle = Oracle(_oracle);
        i_myUSD = MyUSD(_myUSDAddress);
        i_staking = MyUSDStaking(_stakingAddress);
        i_rateController = _rateController;
        lastUpdateTime = block.timestamp;
        debtExchangeRate = PRECISION; // 1:1 initially
    }

    // Checkpoint 2: Depositing Collateral & Understanding Value
    function addCollateral() public payable {
        //revert if no eth is sent
        if(msg.value == 0){
            revert Engine__InvalidAmount();
        }

        //update users collateral
        s_userCollateral[msg.sender] += msg.value;

        //get current price 
        uint256 price = i_oracle.getETHMyUSDPrice();
        emit CollateralAdded(msg.sender, msg.value, price);
    }

    function calculateCollateralValue(address user) public view returns (uint256) {
        //get current price
        uint256 price = i_oracle.getETHMyUSDPrice();

        //get user collateral
        uint256 userCollateral = s_userCollateral[user];

        //calculate collateral value
        uint256 collateralValue = (userCollateral * price) / PRECISION;

        return collateralValue;

    }

    // Checkpoint 3: Interest Calculation System
    function _getCurrentExchangeRate() internal view returns (uint256) {
       //return curent excange rate total debt shares ==0
       if(totalDebtShares == 0 || borrowRate == 0){
        return debtExchangeRate;
       }

        //calculate time elapsed
        uint256 timeElapsed = block.timestamp - lastUpdateTime;
        if(timeElapsed == 0){
            return debtExchangeRate;
        }

        //caluclate total debt value
        uint256 totalDebtValue = (totalDebtShares * debtExchangeRate) / PRECISION;

        //caluclate interest
        uint256 interest = (totalDebtValue * borrowRate * timeElapsed) / (SECONDS_PER_YEAR * 10000);

        //get interest shares
        uint256 interestShares = (interest * PRECISION) ;

        //calculate new debtExchangeRate
        uint256 currentExchangeRate = debtExchangeRate + interestShares / totalDebtShares;

        return currentExchangeRate;
    }

    function _accrueInterest() internal {
        
        //if total debt shares is zero just update timestamp;
        if(totalDebtShares == 0){
            lastUpdateTime = block.timestamp;
            return;
        }

        //update exchange rate and timestamp
        debtExchangeRate = _getCurrentExchangeRate();
        lastUpdateTime = block.timestamp;
    }

    function _getMyUSDToShares(uint256 amount) internal view returns (uint256) {
        //calculate shares using exchange rate
        uint256 shares = (amount * PRECISION) / _getCurrentExchangeRate();

        return shares;
    }

    // Checkpoint 4: Minting MyUSD & Position Health
    function getCurrentDebtValue(address user) public view returns (uint256) {
        //get user debt shares - return 0 if 0
        uint256 userDebtShares = s_userDebtShares[user];
        if(userDebtShares == 0){
            return 0;
        }

        //get current exchange rate
        uint256 currentExchangeRate = _getCurrentExchangeRate();

        //caluclate user debt value
        uint256 userDebtValue = (userDebtShares * currentExchangeRate) / PRECISION;

        return userDebtValue;
    }

    function calculatePositionRatio(address user) public view returns (uint256) {
        //get user debt value and return infinite if 0
        uint256 userDebtValue = getCurrentDebtValue(user);
        if(userDebtValue == 0){
            return type(uint256).max;
        }

        //get user collateral value
        uint256 userCollateral = calculateCollateralValue(user);

        //calulate user position ration
        uint256 positionRatio = (userCollateral * PRECISION) / userDebtValue;

        return positionRatio;
    }

    function _validatePosition(address user) internal view {
        //get user position ratio;
        uint256 positionRatio = calculatePositionRatio(user);

        //revert if postion ratio is to low
         if((positionRatio * 100) < (COLLATERAL_RATIO * PRECISION)){
            revert Engine__UnsafePositionRatio();
         }
    }

    function mintMyUSD(uint256 mintAmount) public {
        //revert if invalid mintAmount
        if(mintAmount == 0){
            revert Engine__InvalidAmount();
        }

        //get shares for amount
        uint256 shares = _getMyUSDToShares(mintAmount);

        //update user and total debt shares
        s_userDebtShares[msg.sender] += shares;
        totalDebtShares += shares;

        //validate position
        _validatePosition(msg.sender);

        //mint shares - reverts handled in mintTo
        i_myUSD.mintTo(msg.sender, mintAmount);

        emit DebtSharesMinted(msg.sender, mintAmount, shares);
    }

    // Checkpoint 5: Accruing Interest & Managing Borrow Rates
    function setBorrowRate(uint256 newRate) external onlyRateController { 
        //ensure borrow rate >= savingsRate
        uint256 savingsRate = i_staking.savingsRate();
        if(newRate < savingsRate){
            revert Engine__InvalidBorrowRate();
        }
       
        //accrue interest
        _accrueInterest();

        //update the rate - revert is handled in set
        borrowRate = newRate;

        emit BorrowRateUpdated(newRate);

    }

    // Checkpoint 6: Repaying Debt & Withdrawing Collateral
    function repayUpTo(uint256 amount) public {
        //get user shares
        uint256 shares = _getMyUSDToShares(amount);

        //cap shares to max user shares
        if(shares > s_userDebtShares[msg.sender]){
            shares = s_userDebtShares[msg.sender];
            amount = getCurrentDebtValue(msg.sender);
        }

        //check myusd balance
        if(amount == 0 || i_myUSD.balanceOf(msg.sender) < amount){
            revert MyUSD__InsufficientBalance();
        }

        //check myusd myusd allowance 
        if(i_myUSD.allowance(msg.sender, address(this)) < amount)
        {
            revert MyUSD__InsufficientAllowance();
        }

        //update share mapping
        s_userDebtShares[msg.sender] -= shares;
        totalDebtShares -= shares;

        //burn myusd - revert handled in burnfrom
        i_myUSD.burnFrom(msg.sender, amount);

        emit DebtSharesBurned(msg.sender, amount, shares);
    }

    function withdrawCollateral(uint256 amount) external {
        //revert if amount is 0
        if(amount == 0){
            revert Engine__InvalidAmount();
        }

        //revert if user has no collateral
        if(s_userCollateral[msg.sender] == 0 || s_userCollateral[msg.sender] < amount){
            revert Engine__InsufficientCollateral();
        }

        //decrease user collateral
        s_userCollateral[msg.sender] -= amount;

        //check postion ratio if user has debt shares
        if(s_userDebtShares[msg.sender] > 0){
            _validatePosition(msg.sender);
        }
        
        //transfer eth
        (bool success, ) = msg.sender.call{value: amount}("");
        if(!success){
            revert Engine__TransferFailed();
        }

        emit CollateralWithdrawn(msg.sender, amount, i_oracle.getETHMyUSDPrice());
    }

    // Checkpoint 7: Liquidation - Enforcing System Stability
    function isLiquidatable(address user) public view returns (bool) {
        //get user position ration
        uint256 positionRatio = calculatePositionRatio(user);

        //return true if postion is ok else false
        return (positionRatio * 100) < COLLATERAL_RATIO * PRECISION;
    }

    function liquidate(address user) external {
        //revert if user is not liquidable 
        if(!isLiquidatable(user)){
            revert Engine__NotLiquidatable();
        }

        //get user debt value
        uint256 userDebtValue = getCurrentDebtValue(user);

        //get user collateral
        uint256 userCollateral = s_userCollateral[user];

        //get user collateral value
        uint256 userCollateralValue = calculateCollateralValue(user);

        //validate sender has enough myusd
        if(i_myUSD.balanceOf(msg.sender) < userDebtValue){
            revert MyUSD__InsufficientBalance();
        }

        //validate sender has myusd allowance 
        if(i_myUSD.allowance(msg.sender, address(this)) < userDebtValue){
            revert MyUSD__InsufficientAllowance();
        }

        //burn myusd from sender for debt value
        i_myUSD.burnFrom(msg.sender, userDebtValue);

        //update debt shares mapping
        totalDebtShares -= s_userDebtShares[user];
        s_userDebtShares[user] = 0;

        //caluclate collateral sender gets for Liquidation
        uint256 collateralToCoverDebt = (userDebtValue * userCollateral) / userCollateralValue;

        //calculate reward amount;
        uint256 rewardAmount = (collateralToCoverDebt * LIQUIDATOR_REWARD) / 100;
        uint256 amountForLiquidator = collateralToCoverDebt + rewardAmount;

        //cap collateral to sender at user max collateral 
        if(amountForLiquidator > s_userCollateral[user]){
            amountForLiquidator = s_userCollateral[user];
        }

        //reduce user collateral
        s_userCollateral[user] -= amountForLiquidator;

        //send eth to sender
        (bool success, ) = msg.sender.call{value: amountForLiquidator}("");

        emit Liquidation( user, msg.sender, amountForLiquidator, userDebtValue, i_oracle.getETHMyUSDPrice());

    }
}
