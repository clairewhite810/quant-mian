from typing import Protocol
from app.schemas import CandleResponse, QuoteResponse

class MarketProvider(Protocol):
    async def fetch_quote(self, symbol: str, request_id: str) -> QuoteResponse:
        ...

    async def fetch_candles(self, symbol: str, limit: int, request_id: str) -> list[CandleResponse]:
        ...
