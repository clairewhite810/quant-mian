from datetime import datetime, timezone
from uuid import uuid4
from app.config import settings
from app.errors import invalid_market_data
from app.market_data.provider import MarketProvider
from app.schemas import CandleResponse, DataSource, QuoteResponse

class MarketDataService:
    def __init__(self, provider: MarketProvider) -> None:
        self._provider = provider

    async def quote(self, symbol: str) -> QuoteResponse:
        request_id = str(uuid4())
        quote = await self._provider.fetch_quote(symbol=symbol, request_id=request_id)
        now = datetime.now(timezone.utc)
        age = (now - quote.timestamp).total_seconds()
        if age < -5:
            raise invalid_market_data("quote_timestamp_in_future")
        stale = age > settings.quote_max_age_seconds
        return quote.model_copy(
            update={
                "receivedAt": now,
                "isStale": quote.isStale or stale,
            }
        )

    async def candles(self, symbol: str, limit: int) -> list[CandleResponse]:
        if not 1 <= limit <= 5000:
            raise ValueError("limit_out_of_range")
        request_id = str(uuid4())
        candles = await self._provider.fetch_candles(symbol=symbol, limit=limit, request_id=request_id)
        if any(candle.source == DataSource.DEMO for candle in candles):
            raise invalid_market_data("demo_data_not_allowed_for_market_api")
        return candles
