#!/usr/bin/env python3
"""
实盘时段模拟交易与逐笔问题审计引擎（统一北京时间 UTC+8）

支持两种运行方式：
1. 单次执行：python scripts/live_sim_audit.py
2. 交易时段持续守护：python scripts/live_sim_audit.py --daemon
   - A股/港股（周一至周五，北京时间）：
     * 09:15–09:30 盘前 15 分钟自动准备（校验行情源、核对 T+1 解锁与风控基线）
     * 09:30–12:00、13:00–16:00 每 15 秒持续实盘模拟监控直至当天收盘
   - 美股冬令时（周一晚至周六凌晨，北京时间）：
     * 22:15–22:30 盘前 15 分钟自动准备
     * 22:30–次日 05:00 每 15 秒持续实盘模拟监控直至收盘
   - 非交易时段自动进入低功耗休眠，等待下一场开盘前 15 分钟唤醒。
"""

from __future__ import annotations

import argparse
import json
import time
import urllib.request
from datetime import datetime, timezone, timedelta
from pathlib import Path
from typing import Any

BJ_TZ = timezone(timedelta(hours=8))
ROOT_DIR = Path(__file__).resolve().parent.parent
AUDIT_DIR = ROOT_DIR / "docs" / "sim_audit_logs"
STATE_FILE = AUDIT_DIR / "paper_state.json"

CN_HK_WATCHLIST = [
    {"symbol": "sh513100", "code": "513100", "name": "纳指ETF", "cat": "ETF", "currency": "CNY", "is_t0": True},
    {"symbol": "sh513050", "code": "513050", "name": "中概互联ETF", "cat": "ETF", "currency": "CNY", "is_t0": True},
    {"symbol": "sh518880", "code": "518880", "name": "黄金ETF", "cat": "ETF", "currency": "CNY", "is_t0": True},
    {"symbol": "sh513310", "code": "513310", "name": "中韩半导体ETF", "cat": "ETF", "currency": "CNY", "is_t0": True},
    {"symbol": "sz300750", "code": "300750", "name": "宁德时代", "cat": "A股", "currency": "CNY", "is_t0": False},
    {"symbol": "sh688981", "code": "688981", "name": "中芯国际", "cat": "A股", "currency": "CNY", "is_t0": False},
    {"symbol": "sh601088", "code": "601088", "name": "中国神华", "cat": "A股", "currency": "CNY", "is_t0": False},
    {"symbol": "r_hk00700", "code": "00700", "name": "腾讯控股", "cat": "港股", "currency": "HKD", "is_t0": True},
]

US_WATCHLIST = [
    {"symbol": "usNVDA", "code": "NVDA", "name": "英伟达", "cat": "美股", "currency": "USD", "is_t0": True},
    {"symbol": "usAAPL", "code": "AAPL", "name": "苹果", "cat": "美股", "currency": "USD", "is_t0": True},
    {"symbol": "usMSFT", "code": "MSFT", "name": "微软", "cat": "美股", "currency": "USD", "is_t0": True},
    {"symbol": "usTSLA", "code": "TSLA", "name": "特斯拉", "cat": "美股", "currency": "USD", "is_t0": True},
    {"symbol": "usQQQ", "code": "QQQ", "name": "纳指100ETF", "cat": "美股", "currency": "USD", "is_t0": True},
    {"symbol": "usSPY", "code": "SPY", "name": "标普500ETF", "cat": "美股", "currency": "USD", "is_t0": True},
]


def bj_now() -> datetime:
    return datetime.now(BJ_TZ)


def detect_session(now: datetime) -> tuple[str, str]:
    """返回 (phase, market_group)，严格按北京时间真实交易时间与盘前15分钟判定。"""
    wd = now.weekday()  # 0=周一 .. 4=周五, 5=周六, 6=周日
    hm = now.hour * 100 + now.minute

    # A股/港股（周一至周五）
    if wd <= 4:
        if 915 <= hm < 930:
            return "prep", "CN_HK"
        if (930 <= hm <= 1200) or (1300 <= hm <= 1600):
            return "live", "CN_HK"
        if 2215 <= hm < 2230:
            return "prep", "US_WINTER"
        if hm >= 2230:
            return "live", "US_WINTER"

    # 美股冬令时跨零点段（周二至周六 00:00–05:00）
    if 1 <= wd <= 5 and hm <= 500:
        return "live", "US_WINTER"

    return "idle", "NONE"


def load_state() -> dict[str, Any]:
    AUDIT_DIR.mkdir(parents=True, exist_ok=True)
    if STATE_FILE.exists():
        return json.loads(STATE_FILE.read_text(encoding="utf-8"))
    return {
        "initial_capital": 100000.0,
        "cash": 100000.0,
        "peak_equity": 100000.0,
        "positions": [],
        "closed_trades": [],
    }


def save_state(state: dict[str, Any]) -> None:
    AUDIT_DIR.mkdir(parents=True, exist_ok=True)
    STATE_FILE.write_text(json.dumps(state, ensure_ascii=False, indent=2), encoding="utf-8")


def append_audit_markdown(entry_md: str) -> Path:
    today = bj_now().strftime("%Y-%m-%d")
    log_path = AUDIT_DIR / f"{today}_audit.md"
    if not log_path.exists():
        log_path.write_text(f"# {today} 实盘模拟交易与问题审计日志（北京时间）\n\n", encoding="utf-8")
    with log_path.open("a", encoding="utf-8") as f:
        f.write(entry_md + "\n")
    return log_path


def fetch_tencent_quotes(symbols: list[str]) -> dict[str, dict[str, Any]]:
    url = f"https://qt.gtimg.cn/q={','.join(symbols)}"
    req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
    with urllib.request.urlopen(req, timeout=8) as resp:
        raw = resp.read().decode("gbk", errors="ignore")

    quotes: dict[str, dict[str, Any]] = {}
    for line in raw.strip().splitlines():
        if "=" not in line or "~" not in line:
            continue
        key = line.split("=")[0].replace("v_", "").strip()
        parts = line.split('"')[1].split("~")
        if len(parts) < 35:
            continue
        try:
            price = float(parts[3])
            prev_close = float(parts[4])
            open_p = float(parts[5]) if parts[5] else price
            high_p = float(parts[33]) if len(parts) > 33 and parts[33] else price
            low_p = float(parts[34]) if len(parts) > 34 and parts[34] else price
            change_pct = float(parts[32]) if len(parts) > 32 and parts[32] else (
                ((price - prev_close) / prev_close * 100.0) if prev_close > 0 else 0.0
            )
            if price <= 0:
                continue
            span = max(high_p - low_p, 1e-6)
            strength = max(0.0, min(1.0, (price - low_p) / span))
            vwap = (open_p + high_p + low_p + price) / 4.0
            quotes[key] = {
                "name": parts[1],
                "price": price,
                "prev_close": prev_close,
                "open": open_p,
                "high": high_p,
                "low": low_p,
                "vwap": round(vwap, 4),
                "change_pct": round(change_pct, 2),
                "strength": round(strength, 3),
            }
        except (ValueError, IndexError):
            continue
    return quotes


def calc_explicit_fee(action: str, price: float, shares: int, cat: str) -> float:
    notional = price * shares
    if cat == "美股":
        return round(max(shares * 0.005, 1.0), 2)
    commission = max(notional * 0.00025, 5.0)
    stamp = notional * 0.0005 if (action == "sell" and cat == "A股") else 0.0
    transfer = notional * 0.00001 if cat == "A股" else 0.0
    return round(commission + stamp + transfer, 2)


def evaluate_entry(item: dict[str, Any], q: dict[str, Any], up_ratio: float) -> tuple[bool, str]:
    max_chase = 7.8 if up_ratio >= 0.55 else (6.2 if up_ratio >= 0.38 else 4.5)
    if q["change_pct"] > max_chase:
        return False, f"追高拦截(涨幅 {q['change_pct']}% > {max_chase}%)"
    if q["price"] < q["vwap"]:
        return False, "水下弱势拦截(现价低于估算VWAP)"
    if q["strength"] < 0.50:
        return False, f"日内强度偏弱({q['strength']*100:.1f}% < 50%)"
    if q["change_pct"] < 0.35:
        return False, "动能不足(涨幅<0.35%)"
    return True, "SmartSignalGate 通过"


def evaluate_exit(pos: dict[str, Any], q: dict[str, Any], today_str: str) -> tuple[bool, str]:
    if not pos["is_t0"] and pos["buy_date"] == today_str:
        return False, "T+1当日锁仓不可卖"

    peak = max(pos["highest_price"], q["price"], q["high"])
    pos["highest_price"] = peak
    cost = pos["cost_price"]
    peak_ret = (peak - cost) / cost
    cur_ret = (q["price"] - cost) / cost
    span = q["high"] - q["low"]

    if cur_ret >= 0.024 and q["high"] >= cost * 1.04 and span > cost * 0.012:
        if (q["high"] - q["price"]) / span >= 0.48:
            return True, "止盈：冲高长上影抛压提前锁利"
    if peak_ret >= 0.048 and (peak - q["price"]) >= max((peak - cost) * 0.36, cost * 0.014):
        return True, "止盈：自波峰回撤超过保护比例"
    if peak_ret >= 0.026 and q["price"] <= cost * 1.0055 and q["price"] < q["vwap"]:
        return True, "保本防守：曾大幅浮盈回落逼近成本线抢跑"
    if cur_ret <= -0.022:
        return True, "硬止损：触发单笔 -2.2% 保护线"
    return False, "继续持有观察"


def run_prep(market_group: str) -> None:
    now = bj_now()
    watchlist = US_WATCHLIST if market_group == "US_WINTER" else CN_HK_WATCHLIST
    state = load_state()
    label = "美股冬令时（22:30开盘）" if market_group == "US_WINTER" else "A股/港股（09:30开盘）"
    try:
        quotes = fetch_tencent_quotes([w["symbol"] for w in watchlist])
        status = f"行情源就绪，成功拉取 {len(quotes)}/{len(watchlist)} 只观察标的参考价"
    except Exception as exc:
        status = f"行情源异常：`{exc}`"
    md = (
        f"## [{now.strftime('%H:%M:%S')} 北京时间] 盘前 15 分钟准备 · {label}\n"
        f"- 连通性检查：{status}\n"
        f"- 账本基线：可用现金 `¥{state['cash']:,.2f}` | 当前持仓 `{len(state['positions'])}` 只 | 历史风控高点 `¥{state['peak_equity']:,.2f}`\n"
    )
    path = append_audit_markdown(md)
    print(f"[{now.strftime('%H:%M:%S')}] 盘前准备完成（{label}）-> {path}")


def run_live_cycle(market_group: str) -> None:
    now = bj_now()
    today_str = now.strftime("%Y-%m-%d")
    watchlist = US_WATCHLIST if market_group == "US_WINTER" else CN_HK_WATCHLIST
    state = load_state()

    try:
        quotes = fetch_tencent_quotes([w["symbol"] for w in watchlist])
    except Exception as exc:
        print(f"[{now.strftime('%H:%M:%S')}] 行情拉取失败: {exc}")
        return

    if not quotes:
        return

    up_ratio = sum(1 for q in quotes.values() if q["change_pct"] >= 0) / len(quotes)
    actions: list[str] = []

    remaining = []
    for pos in state["positions"]:
        q = quotes.get(pos["symbol"])
        if not q:
            remaining.append(pos)
            continue
        should_exit, reason = evaluate_exit(pos, q, today_str)
        if should_exit:
            fill = round(q["price"] * 0.9995, 4)
            sell_fee = calc_explicit_fee("sell", fill, pos["shares"], pos["cat"])
            proceeds = fill * pos["shares"] - sell_fee
            net_pnl = round(proceeds - (pos["cost_price"] * pos["shares"] + pos["buy_fee"]), 2)
            mfe_net = round((pos["highest_price"] - pos["cost_price"]) * pos["shares"] - pos["buy_fee"] - sell_fee, 2)
            capture = round((net_pnl / mfe_net) * 100.0, 1) if mfe_net > 5 else (100.0 if net_pnl >= 0 else 0.0)
            total_fee = round(pos["buy_fee"] + sell_fee, 2)

            if net_pnl < 0:
                if pos.get("entry_change", 0) >= 3.0:
                    cause = f"高位追涨（入场涨幅 +{pos['entry_change']}%）后动能衰减"
                    advice = "在 lib/strategy/smart_signal_gate.dart 收紧 maxChaseChange 并增加 5m 量能确认。"
                elif mfe_net > 20:
                    cause = f"曾达最大潜盈 {mfe_net} 未锁利导致回吐转亏"
                    advice = "在 lib/risk/proactive_exit_advisor.dart 提前启动保本盾（1.8% 触发）。"
                else:
                    cause = "入场后破位触发硬止损或规费摩擦侵蚀"
                    advice = "加强 5m+15m 双周期 EMA 共振过滤与最小下单金额校验。"
            else:
                cause = "本次盈利平仓"
                advice = (
                    "利润捕获率较优，维持当前参数。"
                    if capture >= 70
                    else f"峰值潜盈 {mfe_net}，实际净盈 {net_pnl}（捕获率 {capture}%），建议优化主升段移动止盈斜率以实现盈利最大化。"
                )

            state["cash"] = round(state["cash"] + proceeds, 2)
            state["closed_trades"].insert(0, {
                "symbol": pos["code"], "name": pos["name"], "shares": pos["shares"],
                "cost_price": pos["cost_price"], "highest_price": pos["highest_price"],
                "exit_price": fill, "net_pnl": net_pnl, "mfe_net": mfe_net,
                "capture_ratio": capture, "total_fee": total_fee,
                "exit_reason": reason, "loss_cause": cause, "software_advice": advice,
                "closed_at": now.isoformat(),
            })
            actions.append(
                f"- **平仓 {pos['name']} ({pos['code']})**：{pos['shares']}股 @ {fill}（净盈亏 `{net_pnl:+.2f}`，MFE捕获率 `{capture}%`）\n"
                f"  - 触发：{reason} | 根因：{cause}\n"
                f"  - 软件建议：{advice}"
            )
        else:
            remaining.append(pos)
    state["positions"] = remaining

    held_syms = {p["symbol"] for p in state["positions"]}
    if len(state["positions"]) < 5 and state["cash"] > 12000:
        for item in watchlist:
            if item["symbol"] in held_syms:
                continue
            q = quotes.get(item["symbol"])
            if not q:
                continue
            ok, reason = evaluate_entry(item, q, up_ratio)
            if ok:
                fill = round(q["price"] * 1.0005, 4)
                lot = 1 if item["cat"] == "美股" else 100
                budget = min(state["cash"] - 100.0, 20000.0)
                shares = int(budget // (fill * lot)) * lot
                if shares < lot:
                    continue
                buy_fee = calc_explicit_fee("buy", fill, shares, item["cat"])
                cost_total = fill * shares + buy_fee
                if cost_total > state["cash"]:
                    continue
                state["cash"] = round(state["cash"] - cost_total, 2)
                state["positions"].append({
                    "symbol": item["symbol"], "code": item["code"], "name": item["name"],
                    "cat": item["cat"], "currency": item["currency"], "is_t0": item["is_t0"],
                    "shares": shares, "cost_price": fill, "highest_price": fill,
                    "buy_fee": buy_fee, "entry_change": q["change_pct"],
                    "buy_date": today_str, "buy_time": now.isoformat(),
                })
                actions.append(
                    f"- **开仓 {item['name']} ({item['code']})**：{shares}股 @ {fill}（涨幅 {q['change_pct']:+.2f}%，{reason}）"
                )
                break

    save_state(state)
    if actions:
        md = f"## [{now.strftime('%H:%M:%S')} 北京时间] {market_group} 实盘模拟成交与审计\n" + "\n".join(actions) + "\n"
        path = append_audit_markdown(md)
        print(f"[{now.strftime('%H:%M:%S')}] 记录 {len(actions)} 笔动作 -> {path}")
    else:
        print(f"[{now.strftime('%H:%M:%S')}] {market_group} 巡检中：上涨占比 {up_ratio*100:.0f}%，持仓 {len(state['positions'])} 只")


def run_daemon(interval_sec: int = 15) -> None:
    print("🚀 实盘模拟持续守护进程已启动（统一北京时间 UTC+8，含盘前15分钟准备 + A股/港股 + 美股冬令时夜盘）")
    prepped_keys: set[str] = set()
    while True:
        now = bj_now()
        phase, group = detect_session(now)
        if phase == "prep":
            key = f"{now.strftime('%Y-%m-%d')}_{group}"
            if key not in prepped_keys:
                run_prep(group)
                prepped_keys.add(key)
            time.sleep(30)
        elif phase == "live":
            run_live_cycle(group)
            time.sleep(interval_sec)
        else:
            time.sleep(60)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="量化实盘时段模拟与逐笔审计引擎（北京时间）")
    parser.add_argument("--daemon", action="store_true", help="按北京时间交易时段持续守护运行")
    parser.add_argument("--interval", type=int, default=15, help="盘中轮询间隔秒数（默认15秒）")
    args = parser.parse_args()

    if args.daemon:
        run_daemon(args.interval)
    else:
        phase, group = detect_session(bj_now())
        target = group if group != "NONE" else "CN_HK"
        if phase == "prep":
            run_prep(target)
        else:
            run_live_cycle(target)
