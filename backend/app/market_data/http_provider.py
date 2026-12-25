from datetime import datetime, timezone
import httpx
from app.config import settings
from app.errors import invalid_market_data, market_data_unavailable
from app.schemas import CandleResponse, DataSource, MarketCode, QuoteResponse

class HttpMarketProvider:
    def __init__(self) -> None:
        self._client = httpx.AsyncClient(
            timeout=httpx.Timeout(5.0),
            follow_redirects=False,
        )

    async def close(self) -> None:
        await self._client.aclose()

    async def fetch_quote(self, symbol: str, request_id: str) -> QuoteResponse:
        if not settings.market_provider_base_url:
            raise market_data_unavailable("provider_not_configured")

        headers: dict[str, str] = {"Accept": "application/json"}
        if settings.market_provider_token:
            headers["Authorization"] = f"Bearer {settings.market_provider_token}"

        url = f"{settings.market_provider_base_url.rstrip('/')}/v1/quotes/{symbol}"
        try:
            response = await self._client.get(url, headers=headers)
        except httpx.HTTPError as exc:
            raise market_data_unavailable(f"upstream_transport_error:{type(exc).__name__}") from exc

        if response.status_code != 200:
            raise market_data_unavailable(f"upstream_http_{response.status_code}")

        try:
            payload = response.json()
            market = MarketCode(payload["market"])
            timestamp = datetime.fromisoformat(payload["timestamp"].replace("Z", "+00:00"))
            quote = QuoteResponse(
                symbol=symbol,
                market=market,
                price=payload["price"],
                timestamp=timestamp,
                received_at=datetime.now(timezone.utc),
                source=DataSource(payload["source"]),
                is_trading=payload.get("isTrading", payload.get("is_trading", False)),
                is_stale=payload.get("isStale", payload.get("is_stale", False)),
                request_id=request_id,
            )
        except (KeyError, TypeError, ValueError) as exc:
            raise invalid_market_data("quote_schema_invalid") from exc

        if quote.timestamp.tzinfo is None:
            raise invalid_market_data("quote_timestamp_missing_timezone")
        if quote.source == DataSource.UNKNOWN:
            raise invalid_market_data("quote_source_unknown")
        return quote

    async def fetch_candles(self, symbol: str, limit: int, request_id: str) -> list[CandleResponse]:
        if not settings.market_provider_base_url:
            raise market_data_unavailable("provider_not_configured")

        headers: dict[str, str] = {"Accept": "application/json"}
        if settings.market_provider_token:
            headers["Authorization"] = f"Bearer {settings.market_provider_token}"

        url = f"{settings.market_provider_base_url.rstrip('/')}/v1/candles/{symbol}"
        try:
            response = await self._client.get(url, params={"limit": limit}, headers=headers)
        except httpx.HTTPError as exc:
            raise market_data_unavailable(f"upstream_transport_error:{type(exc).__name__}") from exc

        if response.status_code != 200:
            raise market_data_unavailable(f"upstream_http_{response.status_code}")

        try:
            rows = response.json()
            candles = [CandleResponse(**row) for row in rows]
        except (TypeError, ValueError) as exc:
            raise invalid_market_data("candle_schema_invalid") from exc

        previous_time: datetime | None = None
        for candle in candles:
            if candle.high < max(candle.open, candle.close):
                raise invalid_market_data("candle_high_invalid")
            if candle.low > min(candle.open, candle.close):
                raise invalid_market_data("candle_low_invalid")
            if candle.high < candle.low:
                raise invalid_market_data("candle_range_invalid")
            if candle.openTime > candle.closeTime:
                raise invalid_market_data("candle_time_invalid")
            if previous_time is not None and candle.openTime <= previous_time:
                raise invalid_market_data("candle_order_invalid")
            previous_time = candle.openTime

        return candles
