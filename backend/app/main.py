# 文件路径: quant_app-main/backend/app/main.py

import asyncio
from contextlib import asynccontextmanager
from datetime import datetime, timezone
import hashlib
import hmac
import os
import re
import threading
from typing import Any, Literal, Protocol
import uuid
from fastapi import Body, Depends, FastAPI, Header, HTTPException, Query, Request
from pydantic import BaseModel, Field
from app.config import settings
from app.market_data.http_provider import HttpMarketProvider
from app.market_data.service import MarketDataService

provider = HttpMarketProvider()
market_service = MarketDataService(provider)

SYMBOL_PATTERN = re.compile(r"^[A-Za-z0-9._-]{1,32}$")


class BatchQuotesRequest(BaseModel):
    symbols: list[str] = Field(..., min_length=1, max_length=100)


class TradeReflectionPayload(BaseModel):
    symbol: str
    realized_pnl: float
    return_pct: float
    entry_change_pct: float = 0.0
    holding_minutes: int = 0


@asynccontextmanager
async def lifespan(app: FastAPI):
    yield
    await provider.close()


app = FastAPI(
    title="Quant Simulator API",
    version="1.0.1",
    lifespan=lifespan,
)


@app.get("/health")
async def health() -> dict[str, str]:
    return {"status": "ok", "version": "1.0.1"}


async def require_api_key(
    request: Request,
    x_api_key: str | None = Header(default=None),
    x_quant_timestamp: str | None = Header(default=None),
    x_quant_signature: str | None = Header(default=None),
) -> None:
    """Optional local-dev auth; enforces API key and optional HMAC-SHA256 replay protection."""
    expected = settings.api_key
    if not expected:
        if settings.app_env.strip().lower() in {"prod", "production"}:
            raise HTTPException(
                status_code=503, detail={"code": "api_auth_not_configured"}
            )
    elif x_api_key is None or not hmac.compare_digest(x_api_key, expected):
        raise HTTPException(status_code=401, detail={"code": "unauthorized"})

    hmac_secret = os.getenv("QUANT_API_SECRET", "").strip()
    if hmac_secret:
        if not x_quant_timestamp or not x_quant_signature:
            raise HTTPException(status_code=401, detail={"code": "missing_hmac_signature"})
        try:
            ts = int(x_quant_timestamp)
        except ValueError:
            raise HTTPException(status_code=401, detail={"code": "invalid_timestamp"})
        now_ts = int(datetime.now(timezone.utc).timestamp())
        if abs(now_ts - ts) > 300:
            raise HTTPException(status_code=401, detail={"code": "timestamp_expired"})
        raw_body = (await request.body()).decode("utf-8", errors="replace")
        payload = f"{x_quant_timestamp}:{request.method.upper()}:{request.url.path}:{raw_body}"
        expected_sig = hmac.new(
            hmac_secret.encode("utf-8"),
            payload.encode("utf-8"),
            hashlib.sha256,
        ).hexdigest()
        if not hmac.compare_digest(x_quant_signature.lower(), expected_sig.lower()):
            raise HTTPException(status_code=401, detail={"code": "invalid_hmac_signature"})


def validate_symbol(symbol: str) -> str:
    clean = symbol.strip().upper()
    if not SYMBOL_PATTERN.fullmatch(clean):
        raise HTTPException(status_code=400, detail={"code": "invalid_symbol"})
    return clean


@app.get("/v1/quotes/{symbol}", dependencies=[Depends(require_api_key)])
async def get_quote(symbol: str):
    clean = validate_symbol(symbol)
    return await market_service.quote(clean)


@app.post("/v1/quotes/batch", dependencies=[Depends(require_api_key)])
async def get_batch_quotes(payload: BatchQuotesRequest = Body(...)) -> dict[str, Any]:
    clean_symbols = list({validate_symbol(s) for s in payload.symbols})

    async def _safe_fetch(sym: str):
        try:
            return sym, await market_service.quote(sym)
        except Exception:
            return sym, None

    pairs = await asyncio.gather(*(_safe_fetch(s) for s in clean_symbols))
    results = {sym: data for sym, data in pairs if data is not None}
    return {"count": len(results), "quotes": results}


@app.get("/v1/candles/{symbol}", dependencies=[Depends(require_api_key)])
async def get_candles(
    symbol: str,
    limit: int = Query(default=200, ge=1, le=5000),
):
    clean = validate_symbol(symbol)
    return await market_service.candles(clean, limit)


@app.post("/v1/agent/reflect", dependencies=[Depends(require_api_key)])
async def reflect_on_trades(
    trades: list[TradeReflectionPayload] = Body(default=[]),
) -> dict[str, Any]:
    if not trades:
        return {
            "total_trades": 0,
            "win_rate": 0.0,
            "recommended_max_chase_pct": 3.10,
            "recommended_min_alpha_score": 64.0,
            "quarantined_symbols": [],
        }

    wins = [t for t in trades if t.realized_pnl >= 0]
    losses = [t for t in trades if t.realized_pnl < 0]
    win_rate = (len(wins) / len(trades)) * 100.0

    chase_losses = [t for t in losses if t.entry_change_pct >= 2.5]
    max_chase_pct = 2.65 if len(chase_losses) >= 2 else 3.10
    min_alpha_score = 68.0 if win_rate < 50.0 else 64.0
    quarantined = sorted({validate_symbol(t.symbol) for t in losses[-10:]})

    return {
        "total_trades": len(trades),
        "win_rate": round(win_rate, 2),
        "recommended_max_chase_pct": max_chase_pct,
        "recommended_min_alpha_score": min_alpha_score,
        "quarantined_symbols": quarantined,
    }


class BrokerOrderRequest(BaseModel):
    client_order_id: str = Field(..., min_length=1, max_length=128)
    symbol: str = Field(..., min_length=1, max_length=32)
    name: str = ""
    action: Literal["buy", "sell"]
    side: Literal["long", "short"] = "long"
    offset: Literal["open", "close", "close_today"] = "open"
    price: float = Field(..., gt=0)
    shares: int = Field(..., gt=0)
    conviction_tier: str = "standard"
    reason: str = ""
    contract_multiplier: float = Field(default=1.0, gt=0)
    post_only: bool = False


class BrokerGatewayProtocol(Protocol):
    def get_account(self) -> dict[str, Any]: ...
    def get_positions(self) -> list[dict[str, Any]]: ...
    def submit_order(self, payload: BrokerOrderRequest) -> dict[str, Any]: ...
    def get_order(self, order_id: str) -> dict[str, Any]: ...
    def cancel_order(self, order_id: str) -> dict[str, Any]: ...
    def cancel_all(self) -> dict[str, Any]: ...


class InMemoryBrokerGateway:
    """Thread-safe default broker gateway state machine; replaceable by QMT/PTrade/IBKR/CTP bridge."""

    def __init__(
        self,
        initial_capital: float = 100000.0,
        broker_channel: str | None = None,
    ) -> None:
        self._lock = threading.RLock()
        self._initial_capital = float(initial_capital)
        self._available_cash = float(initial_capital)
        self._frozen_margin = 0.0
        self._realized_pnl = 0.0
        self._today_pnl = 0.0
        self._broker_channel = (
            broker_channel
            or os.getenv("QUANT_BROKER_CHANNEL", "QMT/PTrade/IBKR/CTP")
        )
        self._positions: dict[tuple[str, str], dict[str, Any]] = {}
        self._orders_by_client_id: dict[str, dict[str, Any]] = {}
        self._orders_by_id: dict[str, dict[str, Any]] = {}

    def reset(self, initial_capital: float = 100000.0) -> None:
        with self._lock:
            self._initial_capital = float(initial_capital)
            self._available_cash = float(initial_capital)
            self._frozen_margin = 0.0
            self._realized_pnl = 0.0
            self._today_pnl = 0.0
            self._positions.clear()
            self._orders_by_client_id.clear()
            self._orders_by_id.clear()

    def get_account(self) -> dict[str, Any]:
        with self._lock:
            market_value = sum(
                p["current_price"] * p["shares"] * p["contract_multiplier"]
                for p in self._positions.values()
            )
            total_equity = self._available_cash + market_value + self._frozen_margin
            return {
                "initial_capital": round(self._initial_capital, 4),
                "available_cash": round(self._available_cash, 4),
                "market_value": round(market_value, 4),
                "total_equity": round(total_equity, 4),
                "frozen_margin": round(self._frozen_margin, 4),
                "realized_pnl": round(self._realized_pnl, 4),
                "today_pnl": round(self._today_pnl, 4),
                "broker_channel": self._broker_channel,
                "gateway_mode": "paper_gateway",
                "is_live_broker": False,
                "reconciled_at": datetime.now(timezone.utc).isoformat(),
            }

    def get_positions(self) -> list[dict[str, Any]]:
        with self._lock:
            return [
                {
                    "symbol": p["symbol"],
                    "name": p["name"],
                    "side": p["side"],
                    "shares": int(p["shares"]),
                    "available_shares": int(p["available_shares"]),
                    "cost_price": round(float(p["cost_price"]), 6),
                    "current_price": round(float(p["current_price"]), 6),
                    "highest_price": round(
                        float(p.get("highest_price", p["current_price"])), 6
                    ),
                    "contract_multiplier": float(p["contract_multiplier"]),
                    "margin_used": round(float(p["margin_used"]), 4),
                    "buy_time": p.get("buy_time"),
                }
                for p in self._positions.values()
                if p["shares"] > 0
            ]

    @staticmethod
    def _validate_action_offset_pair(payload: BrokerOrderRequest) -> None:
        is_open = payload.offset == "open"
        valid = (
            (payload.side == "long" and ((is_open and payload.action == "buy") or (not is_open and payload.action == "sell")))
            or (payload.side == "short" and ((is_open and payload.action == "sell") or (not is_open and payload.action == "buy")))
        )
        if not valid:
            raise HTTPException(
                status_code=400,
                detail={
                    "code": "invalid_action_offset_pair",
                    "message": (
                        f"Inconsistent order fields: action={payload.action}, "
                        f"side={payload.side}, offset={payload.offset}"
                    ),
                },
            )

    def submit_order(self, payload: BrokerOrderRequest) -> dict[str, Any]:
        clean_symbol = validate_symbol(payload.symbol)
        self._validate_action_offset_pair(payload)
        with self._lock:
            existing = self._orders_by_client_id.get(payload.client_order_id)
            if existing is not None:
                return dict(existing)

            order_id = f"BRK-{uuid.uuid4().hex[:12].upper()}"
            notional = payload.price * payload.shares * payload.contract_multiplier
            fee = round(max(notional * 0.0003, 1.0), 4)
            key = (clean_symbol, payload.side)

            if payload.post_only:
                if payload.offset == "open":
                    required = notional + fee
                    if self._available_cash < required:
                        return self._record_order(
                            order_id=order_id,
                            client_order_id=payload.client_order_id,
                            status="rejected",
                            executed_price=0.0,
                            executed_shares=0,
                            fee=0.0,
                            message="insufficient_cash",
                        )
                    self._available_cash -= required
                    self._frozen_margin += required
                    return self._record_order(
                        order_id=order_id,
                        client_order_id=payload.client_order_id,
                        status="submitted",
                        executed_price=0.0,
                        executed_shares=0,
                        fee=0.0,
                        message="order_accepted_open",
                        meta={
                            "frozen_cash": required,
                            "symbol": clean_symbol,
                            "side": payload.side,
                            "offset": payload.offset,
                            "shares": payload.shares,
                        },
                    )
                pos = self._positions.get(key)
                if pos is None or pos["available_shares"] < payload.shares:
                    return self._record_order(
                        order_id=order_id,
                        client_order_id=payload.client_order_id,
                        status="rejected",
                        executed_price=0.0,
                        executed_shares=0,
                        fee=0.0,
                        message="insufficient_available_shares",
                    )
                pos["available_shares"] -= payload.shares
                return self._record_order(
                    order_id=order_id,
                    client_order_id=payload.client_order_id,
                    status="submitted",
                    executed_price=0.0,
                    executed_shares=0,
                    fee=0.0,
                    message="order_accepted_open",
                    meta={
                        "frozen_shares": payload.shares,
                        "symbol": clean_symbol,
                        "side": payload.side,
                        "offset": payload.offset,
                        "shares": payload.shares,
                    },
                )

            if payload.offset == "open":
                required = notional + fee
                if self._available_cash < required:
                    return self._record_order(
                        order_id=order_id,
                        client_order_id=payload.client_order_id,
                        status="rejected",
                        executed_price=0.0,
                        executed_shares=0,
                        fee=0.0,
                        message="insufficient_cash",
                    )
                self._available_cash -= required
                pos = self._positions.get(key)
                if pos is None:
                    self._positions[key] = {
                        "symbol": clean_symbol,
                        "name": payload.name or clean_symbol,
                        "side": payload.side,
                        "shares": payload.shares,
                        "available_shares": payload.shares,
                        "cost_price": payload.price,
                        "current_price": payload.price,
                        "highest_price": payload.price,
                        "contract_multiplier": payload.contract_multiplier,
                        "margin_used": notional,
                        "buy_time": datetime.now(timezone.utc).isoformat(),
                    }
                else:
                    total_shares = pos["shares"] + payload.shares
                    weighted_cost = (
                        pos["cost_price"] * pos["shares"]
                        + payload.price * payload.shares
                    ) / total_shares
                    pos["shares"] = total_shares
                    pos["available_shares"] += payload.shares
                    pos["cost_price"] = weighted_cost
                    pos["current_price"] = payload.price
                    pos["highest_price"] = max(
                        float(pos.get("highest_price", payload.price)),
                        payload.price,
                    )
                    pos["margin_used"] += notional
                self._today_pnl -= fee
                return self._record_order(
                    order_id=order_id,
                    client_order_id=payload.client_order_id,
                    status="filled",
                    executed_price=payload.price,
                    executed_shares=payload.shares,
                    fee=fee,
                    message="order_filled",
                )

            pos = self._positions.get(key)
            if pos is None or pos["available_shares"] < payload.shares:
                return self._record_order(
                    order_id=order_id,
                    client_order_id=payload.client_order_id,
                    status="rejected",
                    executed_price=0.0,
                    executed_shares=0,
                    fee=0.0,
                    message="insufficient_available_shares",
                )

            direction = 1.0 if payload.side == "long" else -1.0
            pnl = (
                (payload.price - pos["cost_price"])
                * direction
                * payload.shares
                * pos["contract_multiplier"]
                - fee
            )
            released_margin = (
                pos["cost_price"] * payload.shares * pos["contract_multiplier"]
            )
            self._available_cash += released_margin + pnl
            self._realized_pnl += pnl
            self._today_pnl += pnl
            pos["shares"] -= payload.shares
            pos["available_shares"] -= payload.shares
            pos["current_price"] = payload.price
            pos["margin_used"] = max(0.0, pos["margin_used"] - released_margin)
            if pos["shares"] <= 0:
                self._positions.pop(key, None)

            return self._record_order(
                order_id=order_id,
                client_order_id=payload.client_order_id,
                status="filled",
                executed_price=payload.price,
                executed_shares=payload.shares,
                fee=fee,
                message="order_filled",
            )

    def _record_order(
        self,
        *,
        order_id: str,
        client_order_id: str,
        status: str,
        executed_price: float,
        executed_shares: int,
        fee: float,
        message: str,
        meta: dict[str, Any] | None = None,
    ) -> dict[str, Any]:
        record = {
            "order_id": order_id,
            "client_order_id": client_order_id,
            "status": status,
            "executed_price": round(float(executed_price), 6),
            "executed_shares": int(executed_shares),
            "fee": round(float(fee), 4),
            "message": message,
        }
        stored = dict(record)
        if meta:
            stored["_meta"] = meta
        self._orders_by_client_id[client_order_id] = record
        self._orders_by_id[order_id] = stored
        return dict(record)

    def _release_open_order_resources(self, stored: dict[str, Any]) -> None:
        meta = stored.get("_meta") or {}
        frozen_cash = float(meta.get("frozen_cash", 0.0))
        if frozen_cash > 0:
            self._frozen_margin = max(0.0, self._frozen_margin - frozen_cash)
            self._available_cash += frozen_cash
        frozen_shares = int(meta.get("frozen_shares", 0))
        if frozen_shares > 0:
            key = (meta.get("symbol", ""), meta.get("side", "long"))
            pos = self._positions.get(key)
            if pos is not None:
                pos["available_shares"] = min(
                    pos["shares"], pos["available_shares"] + frozen_shares
                )

    def get_order(self, order_id: str) -> dict[str, Any]:
        with self._lock:
            stored = self._orders_by_id.get(order_id)
            if stored is None:
                raise HTTPException(
                    status_code=404, detail={"code": "order_not_found"}
                )
            return {k: v for k, v in stored.items() if k != "_meta"}

    def cancel_order(self, order_id: str) -> dict[str, Any]:
        with self._lock:
            stored = self._orders_by_id.get(order_id)
            if stored is None:
                raise HTTPException(
                    status_code=404, detail={"code": "order_not_found"}
                )
            if stored["status"] in {"pending", "submitted", "partially_filled"}:
                self._release_open_order_resources(stored)
                stored["status"] = "cancelled"
                stored["message"] = "order_cancelled"
                public = {k: v for k, v in stored.items() if k != "_meta"}
                self._orders_by_client_id[stored["client_order_id"]] = public
                return dict(public)
            return {k: v for k, v in stored.items() if k != "_meta"}

    def cancel_all(self) -> dict[str, Any]:
        with self._lock:
            cancelled_ids: list[str] = []
            for order_id, stored in self._orders_by_id.items():
                if stored["status"] in {"pending", "submitted", "partially_filled"}:
                    self._release_open_order_resources(stored)
                    stored["status"] = "cancelled"
                    stored["message"] = "cancelled_by_kill_switch"
                    public = {k: v for k, v in stored.items() if k != "_meta"}
                    self._orders_by_client_id[stored["client_order_id"]] = public
                    cancelled_ids.append(order_id)
            return {
                "status": "ok",
                "cancelled_count": len(cancelled_ids),
                "cancelled_order_ids": cancelled_ids,
                "broker_channel": self._broker_channel,
                "timestamp": datetime.now(timezone.utc).isoformat(),
            }


broker_gateway: BrokerGatewayProtocol = InMemoryBrokerGateway()


def set_broker_gateway(gateway: BrokerGatewayProtocol) -> None:
    global broker_gateway
    broker_gateway = gateway


@app.get("/v1/broker/account", dependencies=[Depends(require_api_key)])
async def get_broker_account() -> dict[str, Any]:
    return broker_gateway.get_account()


@app.get("/v1/broker/positions", dependencies=[Depends(require_api_key)])
async def get_broker_positions() -> list[dict[str, Any]]:
    return broker_gateway.get_positions()


@app.post("/v1/broker/orders", dependencies=[Depends(require_api_key)])
async def create_broker_order(
    payload: BrokerOrderRequest = Body(...),
) -> dict[str, Any]:
    return broker_gateway.submit_order(payload)


@app.get("/v1/broker/orders/{order_id}", dependencies=[Depends(require_api_key)])
async def get_broker_order(order_id: str) -> dict[str, Any]:
    return broker_gateway.get_order(order_id)


@app.post(
    "/v1/broker/orders/{order_id}/cancel",
    dependencies=[Depends(require_api_key)],
)
async def cancel_broker_order(order_id: str) -> dict[str, Any]:
    return broker_gateway.cancel_order(order_id)


@app.post("/v1/broker/cancel-all", dependencies=[Depends(require_api_key)])
async def cancel_all_broker_orders() -> dict[str, Any]:
    return broker_gateway.cancel_all()
