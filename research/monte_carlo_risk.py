"""Moving-block bootstrap for uncertainty-aware strategy risk analysis.

This is a diagnostic, not a forecast. It resamples already-computed daily returns,
so it cannot repair look-ahead bias, survivorship bias, or unrealistic execution.
"""
from __future__ import annotations

import json
from pathlib import Path
from typing import Iterable

import numpy as np
import pandas as pd


def moving_block_bootstrap(
    daily_returns: Iterable[float] | pd.Series,
    *,
    simulations: int = 2000,
    block_length: int = 5,
    periods_per_year: int = 252,
    seed: int = 20261027,
) -> dict:
    values = np.asarray(list(daily_returns), dtype=float)
    if values.ndim != 1 or len(values) < 20:
        raise ValueError("daily_returns must be a 1D sequence with at least 20 observations")
    if not np.isfinite(values).all() or (values <= -1.0).any():
        raise ValueError("daily_returns must be finite and greater than -100%")
    if not isinstance(simulations, int) or simulations < 100:
        raise ValueError("simulations must be an integer >= 100")
    if not isinstance(block_length, int) or not 1 <= block_length <= len(values):
        raise ValueError("block_length must be in [1, number of observations]")
    if not isinstance(periods_per_year, int) or periods_per_year < 1:
        raise ValueError("periods_per_year must be a positive integer")

    rng = np.random.default_rng(seed)
    n = len(values)
    n_blocks = int(np.ceil(n / block_length))
    offsets = np.arange(block_length)
    total_returns = np.empty(simulations, dtype=float)
    max_drawdowns = np.empty(simulations, dtype=float)
    cagr_values = np.empty(simulations, dtype=float)

    for i in range(simulations):
        starts = rng.integers(0, n, size=n_blocks)
        indexes = ((starts[:, None] + offsets[None, :]) % n).reshape(-1)[:n]
        sample = values[indexes]
        equity = np.cumprod(1.0 + sample)
        total_returns[i] = equity[-1] - 1.0
        peaks = np.maximum.accumulate(np.concatenate(([1.0], equity)))
        path = np.concatenate(([1.0], equity))
        max_drawdowns[i] = np.min(path / peaks - 1.0)
        years = n / periods_per_year
        cagr_values[i] = equity[-1] ** (1.0 / years) - 1.0 if equity[-1] > 0 else -1.0

    def percentiles(array: np.ndarray) -> dict[str, float]:
        p = np.percentile(array, [5, 25, 50, 75, 95])
        return {"p05": float(p[0]), "p25": float(p[1]), "p50": float(p[2]),
                "p75": float(p[3]), "p95": float(p[4])}

    return {
        "method": "circular_moving_block_bootstrap",
        "observations": int(n),
        "simulations": simulations,
        "block_length": block_length,
        "periods_per_year": periods_per_year,
        "seed": seed,
        "total_return_percentiles": percentiles(total_returns),
        "cagr_percentiles": percentiles(cagr_values),
        "max_drawdown_percentiles": percentiles(max_drawdowns),
        "probability_of_loss": float(np.mean(total_returns < 0.0)),
        "probability_of_drawdown_worse_than_20pct": float(np.mean(max_drawdowns < -0.20)),
        "warning": (
            "Bootstrap distributions are conditional on the supplied return series and block length; "
            "they are not guarantees or forecasts and do not model changing regimes or execution impact."
        ),
    }


def run_from_csv(path: str | Path, column: str = "strategy_return", output: str | Path = "reports/monte_carlo_risk.json", **kwargs) -> dict:
    frame = pd.read_csv(path)
    if column not in frame.columns:
        raise ValueError(f"CSV is missing required column: {column}")
    report = moving_block_bootstrap(frame[column].dropna().to_numpy(), **kwargs)
    output_path = Path(output)
    output_path.parent.mkdir(parents=True, exist_ok=True)
    output_path.write_text(json.dumps(report, indent=2, allow_nan=False), encoding="utf-8")
    return report


if __name__ == "__main__":
    result = run_from_csv("reports/daily_momentum_timeseries.csv")
    print(json.dumps(result, indent=2, allow_nan=False))
