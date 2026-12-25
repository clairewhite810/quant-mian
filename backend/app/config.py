from pydantic_settings import BaseSettings, SettingsConfigDict

class Settings(BaseSettings):
    app_env: str = "development"
    market_provider_base_url: str | None = None
    market_provider_token: str | None = None
    quote_max_age_seconds: int = 15
    api_key: str | None = None

    model_config = SettingsConfigDict(
        env_prefix="QUANT_",
        env_file=".env",
        extra="ignore",
    )

settings = Settings()
