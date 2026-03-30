// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

// Интерфейсы для работы с ERC20 токенами
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

// Интерфейс оракула (возвращает цену collateral в debt токене)
interface PriceOracle {
    function getPrice() external view returns (uint256 priceE18);
}

contract Lending {
    using SafeERC20 for IERC20;

    uint256 public constant BPS = 10_000; // базисные пункты (100% = 10000)
    uint256 private constant ONE = 1e18;  // для работы с 18 decimals

    address public immutable collateralToken; // токен залога
    address public immutable debtToken;       // токен долга
    address public immutable priceOracle;     // адрес оракула

    uint256 public immutable collateralFactorBps;     // коэффициент залога (LTV)
    uint256 public immutable liquidationThresholdBps; // порог ликвидации
    uint256 public immutable liquidationBonusBps;     // бонус ликвидатору

    // баланс залога пользователя
    mapping(address => uint256) public collateralBalance;

    // долг пользователя
    mapping(address => uint256) public debtBalance;

    // события (для логов / фронтенда)
    event DebtLiquidityFunded(address indexed provider, uint256 amount);
    event CollateralDeposited(address indexed user, uint256 amount, uint256 userCollateralBalance);
    event Borrowed(address indexed user, uint256 amount, uint256 userDebtBalance, uint256 healthFactorBps);
    event Repaid(address indexed user, uint256 amount, uint256 userDebtBalance);
    event CollateralWithdrawn(address indexed user, uint256 amount, uint256 userCollateralBalance, uint256 healthFactorBps);
    event Liquidated(
        address indexed liquidator,
        address indexed user,
        uint256 repaidDebt,
        uint256 seizedCollateral,
        uint256 userDebtAfter,
        uint256 userCollateralAfter,
        uint256 healthFactorAfter
    );

    constructor(
        address _collateralToken,
        address _debtToken,
        address _priceOracle,
        uint256 _collateralFactorBps,
        uint256 _liquidationThresholdBps,
        uint256 _liquidationBonusBps
    ) {
        // базовые проверки
        require(_collateralToken != address(0), "ZERO_COLLATERAL_TOKEN");
        require(_debtToken != address(0), "ZERO_DEBT_TOKEN");
        require(_priceOracle != address(0), "ZERO_ORACLE");
        require(_collateralToken != _debtToken, "IDENTICAL_TOKENS");

        // проверка risk-параметров
        require(_collateralFactorBps >= BPS, "BAD_COLLATERAL_FACTOR");
        require(_liquidationThresholdBps >= BPS, "BAD_LIQ_THRESHOLD");
        require(_liquidationThresholdBps <= _collateralFactorBps, "BAD_RISK_CONFIG");
        require(_liquidationBonusBps <= BPS, "BAD_LIQ_BONUS");

        // инициализация
        collateralToken = _collateralToken;
        debtToken = _debtToken;
        priceOracle = _priceOracle;
        collateralFactorBps = _collateralFactorBps;
        liquidationThresholdBps = _liquidationThresholdBps;
        liquidationBonusBps = _liquidationBonusBps;
    }

    // добавление ликвидности (из этого пула выдаются займы)
    function fundDebtLiquidity(uint256 amount) external {
        require(amount > 0, "ZERO_AMOUNT");

        // переводим debt токены в контракт
        IERC20(debtToken).safeTransferFrom(msg.sender, address(this), amount);

        emit DebtLiquidityFunded(msg.sender, amount);
    }

    // депозит залога
    function depositCollateral(uint256 amount) external {
        require(amount > 0, "ZERO_AMOUNT");

        // переводим collateral токены в контракт
        IERC20(collateralToken).safeTransferFrom(msg.sender, address(this), amount);

        // увеличиваем баланс залога
        collateralBalance[msg.sender] += amount;

        emit CollateralDeposited(msg.sender, amount, collateralBalance[msg.sender]);
    }

    // взять займ под залог
    function borrow(uint256 amount) external {
        require(amount > 0, "ZERO_AMOUNT");

        // новый долг после займа
        uint256 nextDebt = debtBalance[msg.sender] + amount;

        // максимальный допустимый долг
        uint256 maxDebt = _getMaxBorrow(msg.sender);

        // проверка лимита
        require(nextDebt <= maxDebt, "OVER_BORROW");

        // записываем долг
        debtBalance[msg.sender] = nextDebt;

        // отправляем токены пользователю
        IERC20(debtToken).safeTransfer(msg.sender, amount);

        emit Borrowed(msg.sender, amount, nextDebt, getHealthFactor(msg.sender));
    }

    // погашение долга
    function repay(uint256 amount) external {
        require(amount > 0, "ZERO_AMOUNT");

        uint256 debt = debtBalance[msg.sender];
        require(debt > 0, "NO_DEBT");

        // не даем переплатить больше чем нужно
        uint256 actualRepay = amount > debt ? debt : amount;

        // переводим токены обратно в контракт
        IERC20(debtToken).safeTransferFrom(msg.sender, address(this), actualRepay);

        // уменьшаем долг
        debtBalance[msg.sender] = debt - actualRepay;

        emit Repaid(msg.sender, actualRepay, debtBalance[msg.sender]);
    }

    // вывод залога
    function withdrawCollateral(uint256 amount) external {
        require(amount > 0, "ZERO_AMOUNT");
        require(collateralBalance[msg.sender] >= amount, "INSUFFICIENT_COLLATERAL");

        // сначала уменьшаем баланс
        collateralBalance[msg.sender] -= amount;

        // считаем health factor
        uint256 health = getHealthFactor(msg.sender);

        // если есть долг — проверяем безопасность позиции
        if (debtBalance[msg.sender] > 0) {
            require(health >= liquidationThresholdBps, "HEALTH_TOO_LOW");
        }

        // отправляем залог пользователю
        IERC20(collateralToken).safeTransfer(msg.sender, amount);

        emit CollateralWithdrawn(msg.sender, amount, collateralBalance[msg.sender], health);
    }

    // можно ли ликвидировать позицию
    function canLiquidate(address user) public view returns (bool) {
        uint256 debt = debtBalance[user];
        if (debt == 0) return false;

        // если health factor ниже порога — позиция опасна
        return getHealthFactor(user) < liquidationThresholdBps;
    }

    // ликвидация позиции
    function liquidate(address user, uint256 repayAmount) external {
        require(user != address(0), "ZERO_USER");
        require(user != msg.sender, "SELF_LIQUIDATION_BLOCKED");
        require(repayAmount > 0, "ZERO_AMOUNT");
        require(canLiquidate(user), "HEALTHY_POSITION");

        uint256 debt = debtBalance[user];
        uint256 collateral = collateralBalance[user];

        // сколько реально погашаем
        uint256 actualRepay = repayAmount > debt ? debt : repayAmount;

        // сколько залога заберем (с бонусом)
        uint256 collateralToTake = _debtToCollateralWithBonus(actualRepay);

        // если залога не хватает
        if (collateralToTake > collateral) {
            collateralToTake = collateral;

            // пересчет долга обратно
            actualRepay = (_collateralToDebt(collateralToTake) * BPS) / (BPS + liquidationBonusBps);
            require(actualRepay > 0, "REPAY_TOO_SMALL");
        }

        // ликвидатор платит debt токены
        IERC20(debtToken).safeTransferFrom(msg.sender, address(this), actualRepay);

        // обновляем состояние
        debtBalance[user] = debt - actualRepay;
        collateralBalance[user] = collateral - collateralToTake;

        // отправляем залог ликвидатору
        IERC20(collateralToken).safeTransfer(msg.sender, collateralToTake);

        emit Liquidated(
            msg.sender,
            user,
            actualRepay,
            collateralToTake,
            debtBalance[user],
            collateralBalance[user],
            getHealthFactor(user)
        );
    }

    // health factor = (стоимость залога / долг) * 100%
    function getHealthFactor(address user) public view returns (uint256 healthFactorBps) {
        uint256 debt = debtBalance[user];

        if (debt == 0) return type(uint256).max;

        uint256 collateralValue = _getCollateralValue(user);
        healthFactorBps = (collateralValue * BPS) / debt;
    }

    function getMaxBorrow(address user) external view returns (uint256) {
        return _getMaxBorrow(user);
    }

    function getCollateralValue(address user) external view returns (uint256) {
        return _getCollateralValue(user);
    }

    function getOraclePrice() external view returns (uint256) {
        return PriceOracle(priceOracle).getPrice();
    }

    function getDebtLiquidity() external view returns (uint256) {
        return IERC20(debtToken).balanceOf(address(this));
    }

    // расчет максимального займа
    function _getMaxBorrow(address user) internal view returns (uint256) {
        uint256 collateralValue = _getCollateralValue(user);
        return (collateralValue * BPS) / collateralFactorBps;
    }

    // стоимость залога через oracle
    function _getCollateralValue(address user) internal view returns (uint256) {
        uint256 priceE18 = PriceOracle(priceOracle).getPrice();
        return (collateralBalance[user] * priceE18) / ONE;
    }

    // перевод debt → collateral + бонус
    function _debtToCollateralWithBonus(uint256 debtAmount) internal view returns (uint256) {
        uint256 priceE18 = PriceOracle(priceOracle).getPrice();

        uint256 baseCollateral = (debtAmount * ONE) / priceE18;

        return (baseCollateral * (BPS + liquidationBonusBps)) / BPS;
    }

    // перевод collateral → debt
    function _collateralToDebt(uint256 collateralAmount) internal view returns (uint256) {
        uint256 priceE18 = PriceOracle(priceOracle).getPrice();
        return (collateralAmount * priceE18) / ONE;
    }
}