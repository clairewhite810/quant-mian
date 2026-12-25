#!/usr/bin/env python3
"""
量化智能实盘交易系统 · Web 终端本地实时服务（零第三方依赖）

功能：
1. 托管 web/index.html 同规格完整网页终端；
2. 代理拉取实时公开行情（上证/深证/创业板/科创50/恒生/美股指数 + A股/ETF/港股/美股核心观察池），彻底解决浏览器 CORS 限制；
3. 实时读取 docs/sim_audit_logs/paper_state.json 与当日审计日志，让网页端与后台 live_sim_audit.py 守护进程实时联动；
4. 支持网页端一键触发单轮实盘模拟巡检与状态同步。
"""

from __future__ import annotations

import json
import subprocess
import sys
import urllib.request
from datetime import datetime, timezone, timedelta
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

BJ_TZ = timezone(timedelta(hours=8))
WEB_DIR = Path(__file__).resolve().parent
ROOT_DIR = WEB_DIR.parent
AUDIT_DIR = ROOT_DIR / "docs" / "sim_audit_logs"
STATE_FILE = AUDIT_DIR / "paper_state.json"

INDEX_SYMBOLS = [
    ("sh000001", "上证指数", "CN"),
    ("sz399001", "深证成指", "CN"),
    ("sz399006", "创业板指", "CN"),
    ("sh000688", "科创50", "CN"),
    ("sh000300", "沪深300", "CN"),
    ("sh000016", "上证50", "CN"),
    ("sh000905", "中证500", "CN"),
    ("sh000852", "中证1000", "CN"),
    ("bj899050", "北证50", "CN"),
    ("r_hkHSI", "恒生指数", "HK"),
    ("r_hkHSTECH", "恒生科技", "HK"),
    ("usDJI", "道琼斯", "US"),
    ("usIXIC", "纳斯达克", "US"),
    ("usSPX", "标普500", "US"),
]

STOCK_SYMBOLS = [
    ("sh513100", "513100", "纳指ETF", "ETF", "CN", True, "ETF_QDII"),
    ("sh513050", "513050", "中概互联ETF", "ETF", "CN", True, "ETF_QDII"),
    ("sh518880", "518880", "黄金ETF", "ETF", "CN", True, "ETF_GOLD"),
    ("sh513310", "513310", "中韩半导体ETF", "ETF", "CN", True, "ETF_TECH"),
    ("sz159673", "159673", "现金ETF汇添富", "债券", "CN", True, "THEME_CASH_BOND"),
    ("sz300750", "300750", "宁德时代", "A股", "CN", False, "NEW_ENERGY"),
    ("sh688981", "688981", "中芯国际", "A股", "CN", False, "SEMI"),
    ("sz000905", "000905", "厦门港务", "A股", "CN", False, "PORT"),
    ("sh601088", "601088", "中国神华", "红利", "CN", False, "DIVIDEND"),
    ("r_hk00700", "00700", "腾讯控股", "港股", "HK", True, "HK_TECH"),
    ("usNVDA", "NVDA", "英伟达", "美股", "US", True, "US_AI"),
    ("usAAPL", "AAPL", "苹果", "美股", "US", True, "US_TECH"),
    ("usQQQ", "QQQ", "纳指100ETF", "美股", "US", True, "US_ETF"),
    ("sh510300", "510300", "沪深300ETF", "基金", "CN", False, "BROAD_ETF"),
]


def bj_now() -> datetime:
    return datetime.now(BJ_TZ)


def fetch_tencent_batch(sym_list: list[str]) -> dict[str, dict[str, Any]]:
    endpoint = "https://qt.gtimg.cn/q=" + ",".join(sym_list)
    req = urllib.request.Request(endpoint, headers={"User-Agent": "Mozilla/5.0"})
    with urllib.request.urlopen(req, timeout=6) as resp:
        raw = resp.read().decode("gbk", errors="ignore")

    out: dict[str, dict[str, Any]] = {}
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
            chg = float(parts[32]) if len(parts) > 32 and parts[32] else (
                ((price - prev_close) / prev_close * 100.0) if prev_close > 0 else 0.0
            )
            if price <= 0:
                continue
            span = max(high_p - low_p, 1e-6)
            strength = max(0.0, min(1.0, (price - low_p) / span))
            vwap = (open_p + high_p + low_p + price) / 4.0
            out[key] = {
                "price": price,
                "prev_close": prev_close,
                "open": open_p,
                "high": high_p,
                "low": low_p,
                "vwap": round(vwap, 4),
                "change": round(chg, 2),
                "strength": round(strength, 3),
            }
        except (ValueError, IndexError):
            continue
    return out


class QuantWebHandler(SimpleHTTPRequestHandler):
    def __init__(self, *args: Any, **kwargs: Any) -> None:
        super().__init__(*args, directory=str(WEB_DIR), **kwargs)

    def _send_json(self, payload: Any, status: int = 200) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:
        if self.path == "/api/live-quotes":
            try:
                all_syms = [x[0] for x in INDEX_SYMBOLS] + [x[0] for x in STOCK_SYMBOLS]
                raw_q = fetch_tencent_batch(all_syms)
                indices = []
                for sym, name, reg in INDEX_SYMBOLS:
                    q = raw_q.get(sym)
                    if q:
                        indices.append({"code": sym, "name": name, "region": reg, "price": q["price"], "change": q["change"]})
                stocks = []
                for sym, code, name, cat, reg, is_t0, theme in STOCK_SYMBOLS:
                    q = raw_q.get(sym)
                    if q:
                        stocks.append({
                            "symbol": code, "rawSymbol": sym, "name": name, "cat": cat,
                            "region": reg, "isT0": is_t0, "theme": theme,
                            "price": q["price"], "open": q["open"], "high": q["high"],
                            "low": q["low"], "vwap": q["vwap"], "change": q["change"],
                            "strength": q["strength"],
                        })
                self._send_json({
                    "ok": True,
                    "source": "腾讯实时公开行情（本地代理）",
                    "bjTime": bj_now().strftime("%Y-%m-%d %H:%M:%S"),
                    "indices": indices,
                    "stocks": stocks,
                })
            except Exception as exc:
                self._send_json({"ok": False, "error": str(exc)}, status=502)
            return

        if self.path == "/api/paper-state":
            state = {}
            if STATE_FILE.exists():
                try:
                    state = json.loads(STATE_FILE.read_text(encoding="utf-8"))
                except Exception:
                    state = {}
            today = bj_now().strftime("%Y-%m-%d")
            log_file = AUDIT_DIR / f"{today}_audit.md"
            log_md = log_file.read_text(encoding="utf-8") if log_file.exists() else ""
            self._send_json({
                "ok": True,
                "bjTime": bj_now().strftime("%Y-%m-%d %H:%M:%S"),
                "state": state,
                "todayLog": log_md,
            })
            return

        super().do_GET()

    def do_POST(self) -> None:
        if self.path == "/api/trigger-scan":
            script = ROOT_DIR / "scripts" / "live_sim_audit.py"
            try:
                proc = subprocess.run(
                    [sys.executable, str(script)],
                    cwd=str(ROOT_DIR),
                    capture_output=True,
                    text=True,
                    timeout=20,
                )
                self._send_json({
                    "ok": proc.returncode == 0,
                    "stdout": proc.stdout.strip(),
                    "stderr": proc.stderr.strip(),
                })
            except Exception as exc:
                self._send_json({"ok": False, "error": str(exc)}, status=500)
            return
        self._send_json({"ok": False, "error": "not_found"}, status=404)


def main() -> None:
    port = 8765
    server = ThreadingHTTPServer(("127.0.0.1", port), QuantWebHandler)
    print(f"量化智能实盘交易系统 Web 终端已启动，监听端口 {port}（按 Ctrl+C 停止）")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("Web 终端服务已停止。")


if __name__ == "__main__":
    main()
