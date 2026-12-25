import asyncio
import logging
from collections.abc import Awaitable, Callable

logger = logging.getLogger(__name__)

class MonitorJob:
    def __init__(
        self,
        tick: Callable[[], Awaitable[None]],
        interval_seconds: float,
    ) -> None:
        if interval_seconds <= 0:
            raise ValueError("interval_seconds must be positive")
        self._tick = tick
        self._interval = interval_seconds
        self._task: asyncio.Task[None] | None = None
        self._stopped = asyncio.Event()
        self._tick_lock = asyncio.Lock()

    async def start(self) -> None:
        if self._task is not None and not self._task.done():
            return
        self._stopped.clear()
        self._task = asyncio.create_task(
            self._run(),
            name="quant-monitor",
        )

    async def stop(self) -> None:
        self._stopped.set()
        task = self._task
        self._task = None
        if task is not None:
            task.cancel()
            try:
                await task
            except asyncio.CancelledError:
                pass

    async def _run(self) -> None:
        while not self._stopped.is_set():
            try:
                async with self._tick_lock:
                    await self._tick()
            except asyncio.CancelledError:
                raise
            except Exception:
                logger.exception("monitor_tick_failed")
            try:
                await asyncio.wait_for(
                    self._stopped.wait(),
                    timeout=self._interval,
                )
            except TimeoutError:
                pass
