"""Chronological walk-forward parameter selection for the close-only momentum research.

This script deliberately keeps a final chronological evaluation period untouched by
parameter selection within each fold. It does not eliminate multiple-testing bias.
"""
from pathlib import Path
import json
import numpy as np
import pandas as pd

from research.cross_asset_momentum_backtest import (
    COST_BPS, OUT, _performance_metrics, build_weights, download_prices, run_returns,
)

TRAIN_BARS = 1260       # approximately five trading years
TEST_BARS = 126          # approximately six trading months
STEP_BARS = 126
CANDIDATES = [
    (63, 100, 2), (63, 150, 3),
    (126, 150, 2), (126, 200, 3),
    (189, 150, 2), (189, 200, 3),
]


def _metrics_for_slice(close, weights, start, end, cost_bps):
    returns, _, turnover, _ = run_returns(close, weights, cost_bps)
    r = returns.loc[start:end]
    t = turnover.loc[start:end]
    if r.empty:
        return None
    equity = (1.0 + r).cumprod()
    return _performance_metrics(r, equity, t, cost_bps)


def walk_forward(close, train_bars=TRAIN_BARS, test_bars=TEST_BARS,
                 step_bars=STEP_BARS, candidates=None, cost_bps=COST_BPS):
    if train_bars < 2 or test_bars < 1 or step_bars < test_bars:
        raise ValueError("train_bars >= 2 and step_bars >= test_bars >= 1 are required to avoid overlapping test folds")
    candidates = CANDIDATES if candidates is None else list(candidates)
    if not candidates:
        raise ValueError("at least one candidate parameter tuple is required")
    for candidate in candidates:
        if len(candidate) != 3 or any(int(v) < 1 for v in candidate):
            raise ValueError(f"invalid candidate parameters: {candidate}")

    close = close.sort_index()
    if close.empty or close.index.has_duplicates or not close.index.is_monotonic_increasing:
        raise ValueError("close must have a unique increasing index")
    if close.isna().any().any() or not np.isfinite(close.to_numpy(dtype=float)).all() or (close <= 0).any().any():
        raise ValueError("close must contain finite positive prices without missing values")

    folds = []
    oos_weights = pd.DataFrame(0.0, index=close.index, columns=close.columns)
    train_start = 0
    test_start = train_bars
    while test_start < len(close):
        train_end = test_start - 1
        test_end = min(test_start + test_bars, len(close)) - 1
        train_slice = close.index[train_start]
        train_slice_end = close.index[train_end]
        test_slice = close.index[test_start]
        test_slice_end = close.index[test_end]

        candidate_results = []
        for lookback, trend_window, top_n in candidates:
            weights = build_weights(close, lookback, trend_window, top_n)
            metrics = _metrics_for_slice(close, weights, train_slice, train_slice_end, cost_bps)
            if metrics is None or not np.isfinite(metrics["Sharpe_rf0"]):
                score = -np.inf
            else:
                # Conservative selection score: Sharpe penalized by drawdown depth.
                score = metrics["Sharpe_rf0"] - 0.5 * abs(metrics["max_drawdown"])
            candidate_results.append((score, (lookback, trend_window, top_n), metrics))

        candidate_results.sort(key=lambda row: row[0], reverse=True)
        best_score, best_params, train_metrics = candidate_results[0]
        selected_weights = build_weights(close, *best_params)
        oos_weights.loc[test_slice:test_slice_end] = selected_weights.loc[test_slice:test_slice_end]
        folds.append({
            "train_start": str(train_slice.date()), "train_end": str(train_slice_end.date()),
            "test_start": str(test_slice.date()), "test_end": str(test_slice_end.date()),
            "selected_params": {"lookback": best_params[0], "trend_window": best_params[1], "top_n": best_params[2]},
            "train_score": None if not np.isfinite(best_score) else float(best_score),
            "train_metrics": train_metrics,
        })
        test_start += step_bars
        train_start = max(0, test_start - train_bars)

    first_oos = train_bars
    if first_oos >= len(close):
        raise ValueError(f"not enough observations ({len(close)}) for train_bars={train_bars}")
    returns_full, _, turnover_full, costs_full = run_returns(close, oos_weights, cost_bps)
    returns = returns_full.iloc[first_oos:]
    turnover = turnover_full.iloc[first_oos:]
    costs = costs_full.iloc[first_oos:]
    oos_target_weights = oos_weights.iloc[first_oos:]
    equity = (1.0 + returns).cumprod()
    metrics = _performance_metrics(returns, equity, turnover, cost_bps)

    OUT.mkdir(parents=True, exist_ok=True)
    pd.DataFrame({
        "oos_return": returns, "oos_equity": equity,
        "oos_drawdown": equity / equity.cummax() - 1.0,
        "target_turnover": turnover, "estimated_cost": costs,
    }).to_csv(OUT / "walk_forward_oos_timeseries.csv")
    oos_target_weights.to_csv(OUT / "walk_forward_oos_weights.csv")
    report = {"method": "chronological_walk_forward", "cost_bps_one_way": cost_bps,
              "train_bars": train_bars, "test_bars": test_bars, "step_bars": step_bars,
              "fold_count": len(folds), "oos_metrics": metrics, "folds": folds,
              "warning": "Hypothetical close-only results; parameter selection and multiple testing can still overfit. No live-trading guarantee."}
    def safe(obj):
        if isinstance(obj, dict):
            return {k: safe(v) for k, v in obj.items()}
        if isinstance(obj, list):
            return [safe(v) for v in obj]
        if isinstance(obj, (float, np.floating)) and not np.isfinite(obj):
            return None
        if isinstance(obj, (np.integer,)):
            return int(obj)
        return obj
    (OUT / "walk_forward_report.json").write_text(json.dumps(safe(report), indent=2, allow_nan=False), encoding="utf-8")
    return report


if __name__ == "__main__":
    data = download_prices()
    result = walk_forward(data)
    print(json.dumps(result["oos_metrics"], indent=2, allow_nan=False))
    print(f"Walk-forward report saved under: {OUT.resolve()}")
