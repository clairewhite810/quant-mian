from datetime import datetime
from enum import StrEnum
from pydantic import BaseModel, ConfigDict, Field

class DataSource(StrEnum):
    LIVE = "live"
    DELAYED = "delayed"
    CACHE = "cache"
    DEMO = "demo"
    UNKNOWN = "unknown"

class MarketCode(StrEnum):
    CN = "CN"
    HK = "HK"
    US = "US"
    UNKNOWN = "UNKNOWN"

class QuoteResponse(BaseModel):
    model_config = ConfigDict(extra="forbid", populate_by_name=True)

    symbol: str = Field(min_length=1, max_length=32)
    market: MarketCode
    price: float = Field(gt=0, allow_inf_nan=False)
    timestamp: datetime
    receivedAt: datetime = Field(alias="received_at")
    source: DataSource
    isTrading: bool = Field(alias="is_trading")
    isStale: bool = Field(alias="is_stale")
    requestId: str = Field(alias="request_id")

class CandleResponse(BaseModel):
    model_config = ConfigDict(extra="forbid", populate_by_name=True)

    symbol: str
    market: MarketCode
    openTime: datetime = Field(alias="open_time")
    closeTime: datetime = Field(alias="close_time")
    open: float = Field(gt=0, allow_inf_nan=False)
    high: float = Field(gt=0, allow_inf_nan=False)
    low: float = Field(gt=0, allow_inf_nan=False)
    close: float = Field(gt=0, allow_inf_nan=False)
    volume: float = Field(ge=0, allow_inf_nan=False)
    source: DataSource
    adjustment: str
