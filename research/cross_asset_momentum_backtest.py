"""Reproducible, cost-aware cross-asset momentum research backtest.

Important limitations:
- This research module uses adjusted close-only data, not executable intraday quotes.
- Signals are known only after a close. A two-row delay is used before a close-to-close
  return is attributed to a target weight, avoiding same-close look-ahead assumptions.
- Results are hypothetical and do not model market impact, taxes, borrow, or order queues.
"""
from pathlib import Path
import json
import numpy as np
import pandas as pd

UNIVERSE = [
    "SPY", "QQQ", "IWM", "EFA", "EEM",
    "TLT", "IEF", "GLD", "DBC", "SHY"
]
START = "2015-01-01"
END = "2026-01-01"  # yfinance end is exclusive
LOOKBACK = 126
TREND_WINDOW = 200
TOP_N = 3
COST_BPS = 5
COST_STRESS_BPS = (5, 10, 20)
OUT = Path("reports")
TRADING_DAYS = 252


def download_prices():
    try:
        import yfinance as yf
    except ImportError as exc:
        raise RuntimeError("缺少 yfinance。请安装 research/requirements.txt 中的研究依赖。") from exc

    raw = yf.download(
        UNIVERSE, start=START, end=END, auto_adjust=True,
        progress=False, group_by="column", threads=False,
    )
    if raw.empty:
        raise RuntimeError("没有下载到行情数据，请检查网络或数据源。")

    # yfinance may return MultiIndex columns in either field/ticker order.
    if isinstance(raw.columns, pd.MultiIndex):
        if "Close" in raw.columns.get_level_values(0):
            close = raw.xs("Close", axis=1, level=0, drop_level=True)
        elif "Close" in raw.columns.get_level_values(-1):
            close = raw.xs("Close", axis=1, level=-1, drop_level=True)
        else:
            raise RuntimeError("行情响应缺少 Close 字段。")
    else:
        if "Close" not in raw.columns:
            raise RuntimeError("行情响应缺少 Close 字段。")
        close = raw[["Close"]].rename(columns={"Close": UNIVERSE[0]})

    close = close.reindex(columns=UNIVERSE).sort_index().dropna(how="all")
    if close.empty:
        raise RuntimeError("有效收盘价为空。")
    if not close.index.is_monotonic_increasing or close.index.has_duplicates:
        raise RuntimeError("行情时间索引必须严格递增且不能重复。")
    if close.isna().any().any():
        missing = close.isna().sum()
        details = ", ".join(f"{s}={int(n)}" for s, n in missing[missing > 0].items())
        raise RuntimeError("行情数据存在缺失值，拒绝静默填充：" + details)
    values = close.to_numpy(dtype=float)
    if not np.isfinite(values).all() or (values <= 0).any():
        raise RuntimeError("收盘价必须全部为有限正数。")
    return close


def build_weights(close, lookback=None, trend_window=None, top_n=None):
    if close.empty or close.index.has_duplicates or not close.index.is_monotonic_increasing:
        raise ValueError("close must be non-empty with a unique increasing time index")
    if close.isna().any().any() or not np.isfinite(close.to_numpy(dtype=float)).all() or (close <= 0).any().any():
        raise ValueError("close must contain only finite, positive prices without missing values")
    lookback = LOOKBACK if lookback is None else int(lookback)
    trend_window = TREND_WINDOW if trend_window is None else int(trend_window)
    top_n = TOP_N if top_n is None else int(top_n)
    if lookback < 1 or trend_window < 1 or top_n < 1:
        raise ValueError("lookback, trend_window and top_n must be positive")

    momentum = close / close.shift(lookback) - 1
    trend = close > close.rolling(trend_window, min_periods=trend_window).mean()
    eligible = trend & (momentum > 0)
    ranks = momentum.where(eligible).rank(axis=1, ascending=False, method="first")
    selected = ranks.le(top_n) & eligible
    weights = selected.astype(float)
    weights = weights.div(weights.sum(axis=1).replace(0, np.nan), axis=0).fillna(0.0)

    # Close-only data cannot model a next-open fill. Signal from close[t] is
    # therefore not credited with the close[t] -> close[t+1] return. Two-row
    # lag makes target weight[t] derive from signal[t-2], a conservative proxy.
    return weights.shift(2).fillna(0.0)


def _performance_metrics(strategy_returns, equity, turnover, cost_bps):
    strategy_returns = strategy_returns.astype(float)
    equity = equity.astype(float)
    if equity.empty or not np.isfinite(equity.to_numpy()).all() or (equity <= 0).any():
        raise ValueError("equity must be finite and strictly positive")
    years = max((equity.index[-1] - equity.index[0]).days / 365.25, 1 / 365.25)
    total_return = float(equity.iloc[-1] - 1.0)
    cagr = float(equity.iloc[-1] ** (1.0 / years) - 1.0)
    std = float(strategy_returns.std(ddof=1)) if len(strategy_returns) > 1 else 0.0
    downside = strategy_returns.clip(upper=0.0)
    downside_std = float(np.sqrt((downside ** 2).mean())) if len(downside) else 0.0
    drawdown = equity / equity.cummax() - 1.0
    vol = std * np.sqrt(TRADING_DAYS)
    sharpe = float(strategy_returns.mean() / std * np.sqrt(TRADING_DAYS)) if std > 0 else np.nan
    sortino = float(strategy_returns.mean() / downside_std * np.sqrt(TRADING_DAYS)) if downside_std > 0 else np.nan
    max_dd = float(drawdown.min())
    return {
        "start": str(equity.index[0].date()), "end": str(equity.index[-1].date()),
        "observations": int(len(strategy_returns)), "total_return": total_return,
        "CAGR": cagr, "annualized_volatility": float(vol),
        "Sharpe_rf0": sharpe, "Sortino_rf0": sortino,
        "max_drawdown": max_dd,
        "Calmar": float(cagr / abs(max_dd)) if max_dd < 0 else np.nan,
        "positive_day_ratio": float((strategy_returns > 0).mean()),
        "average_daily_turnover": float(turnover.mean()),
        "cost_bps_one_way": int(cost_bps),
    }


def run_returns(close, weights, cost_bps):
    if close.empty or weights.empty or not close.index.equals(weights.index) or not close.columns.equals(weights.columns):
        raise ValueError("close and weights must be non-empty and fully index/column-aligned")
    prices = close.to_numpy(dtype=float)
    weight_values = weights.to_numpy(dtype=float)
    if not np.isfinite(prices).all() or (prices <= 0).any():
        raise ValueError("close must contain only finite, positive prices")
    if not np.isfinite(weight_values).all() or (weight_values < 0).any():
        raise ValueError("weights must be finite and non-negative for a long-only strategy")
    if (weights.sum(axis=1) > 1.0 + 1e-9).any():
        raise ValueError("portfolio weights must not exceed 100% gross exposure")
    if not isinstance(cost_bps, (int, float)) or not np.isfinite(cost_bps) or cost_bps < 0:
        raise ValueError("cost_bps must be finite and non-negative")

    returns = close.pct_change(fill_method=None).fillna(0.0)
    turnover = weights.diff().abs().sum(axis=1)
    if len(turnover):
        turnover.iloc[0] = weights.iloc[0].abs().sum()
    costs = turnover * float(cost_bps) / 10_000.0
    strategy_returns = (weights * returns).sum(axis=1) - costs
    if (strategy_returns <= -1.0).any():
        raise ValueError("strategy daily return <= -100%; inspect data and assumptions")
    equity = (1.0 + strategy_returns).cumprod()
    return strategy_returns, equity, turnover, costs


def backtest(close, weights):
    OUT.mkdir(parents=True, exist_ok=True)
    strategy_returns, equity, turnover, costs = run_returns(close, weights, COST_BPS)
    metrics = _performance_metrics(strategy_returns, equity, turnover, COST_BPS)

    # SPY is an investable benchmark in this universe; compare on the same dates.
    if "SPY" in close.columns:
        benchmark_returns = close["SPY"].pct_change(fill_method=None).fillna(0.0)
        benchmark_equity = (1.0 + benchmark_returns).cumprod()
        benchmark_weights = pd.DataFrame(0.0, index=close.index, columns=close.columns)
        benchmark_weights["SPY"] = 1.0
        _, _, benchmark_turnover, _ = run_returns(close, benchmark_weights, COST_BPS)
        benchmark_metrics = _performance_metrics(
            benchmark_returns - benchmark_turnover * COST_BPS / 10_000.0,
            (1.0 + benchmark_returns - benchmark_turnover * COST_BPS / 10_000.0).cumprod(),
            benchmark_turnover, COST_BPS,
        )
        metrics["benchmark_SPY_CAGR"] = benchmark_metrics["CAGR"]
        metrics["benchmark_SPY_max_drawdown"] = benchmark_metrics["max_drawdown"]
        metrics["CAGR_minus_SPY"] = metrics["CAGR"] - benchmark_metrics["CAGR"]

    sensitivity = {}
    for bps in COST_STRESS_BPS:
        r, e, t, _ = run_returns(close, weights, bps)
        sensitivity[str(bps)] = _performance_metrics(r, e, t, bps)

    pd.DataFrame({
        "strategy_return": strategy_returns, "equity": equity,
        "drawdown": equity / equity.cummax() - 1.0,
        "turnover": turnover, "estimated_cost": costs,
    }).to_csv(OUT / "daily_momentum_timeseries.csv")
    weights.to_csv(OUT / "daily_momentum_weights.csv")
    pd.Series(metrics).to_json(OUT / "daily_momentum_metrics.json", indent=2)
    def json_safe(value):
        if isinstance(value, dict):
            return {key: json_safe(item) for key, item in value.items()}
        if isinstance(value, (float, np.floating)) and not np.isfinite(value):
            return None
        if isinstance(value, (np.integer,)):
            return int(value)
        return value
    (OUT / "cost_sensitivity.json").write_text(
        json.dumps(json_safe(sensitivity), indent=2, allow_nan=False), encoding="utf-8"
    )
    print(pd.Series(metrics).to_string())
    print(f"\n结果已保存至：{OUT.resolve()}")
    return metrics


if __name__ == "__main__":
    prices = download_prices()
    target_weights = build_weights(prices)
    backtest(prices, target_weights)
