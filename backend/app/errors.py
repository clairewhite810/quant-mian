from fastapi import HTTPException

def market_data_unavailable(detail: str) -> HTTPException:
    return HTTPException(
        status_code=503,
        detail={
            "code": "market_data_unavailable",
            "reason": detail,
        },
    )

def invalid_market_data(detail: str) -> HTTPException:
    return HTTPException(
        status_code=502,
        detail={
            "code": "invalid_market_data",
            "reason": detail,
        },
    )
