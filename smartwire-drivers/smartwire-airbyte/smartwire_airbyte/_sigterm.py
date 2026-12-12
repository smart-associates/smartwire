"""SIGTERM ends a run with a cancel and a drain, never with a socket that
closes in the middle of an answer (#992; the same module as in
smartwire-singer, #991).

The default action of SIGTERM ends the process at once. The socket then
closes while the server still sends rows, and NPS 7.2 restarts for about
5 minutes (#188). A scheduler (Meltano, cron, Kubernetes, an Airflow task
timeout) sends SIGTERM first. The Airbyte image runs python as PID 1, and
PID 1 gets no default SIGTERM action at all: without a handler, the
platform waits and then kills the container. So run() installs a handler that cancels the
main task: smartwire_async then sends the cancel request, reads the answer
to its end, and the connector rolls back and closes the connection.

A task cancel reaches the code only at its next await. While the main
thread waits in a blocking read of stdin, no statement is in flight, and
the read can wait for ever. blocking_lines() marks that read: a SIGTERM
there raises at once.
"""
import asyncio
import os
import signal
import threading
from typing import Any, Awaitable, Callable, Iterable, Iterator, Optional


class Terminated(Exception):
    """The process got SIGTERM. The running statement was cancelled."""


class _Run:
    def __init__(self) -> None:
        self.loop: Optional[asyncio.AbstractEventLoop] = None
        self.task: Optional[asyncio.Task] = None
        self.signals = 0
        self.blocking = 0


_current: Optional[_Run] = None


def blocking_lines(stream: Iterable[str]) -> Iterator[str]:
    """The lines of stream. A SIGTERM during the wait for a line raises
    asyncio.CancelledError at once (no statement is in flight then)."""
    it = iter(stream)
    while True:
        run = _current
        if run is not None:
            if run.signals:
                raise asyncio.CancelledError()
            run.blocking += 1
        try:
            line = next(it, None)
        finally:
            if run is not None:
                run.blocking -= 1
        if line is None:
            return
        yield line


def _say(text: str) -> None:
    # os.write: a buffered write in a signal handler can meet the same
    # buffer in use and raise.
    try:
        os.write(2, text.encode())
    except OSError:
        pass


def run(prog: str, make: Callable[[], Awaitable[Any]]) -> Any:
    """asyncio.run(make()) with the SIGTERM handler. Raise Terminated when
    a SIGTERM ended the run."""
    global _current
    if threading.current_thread() is not threading.main_thread():
        return asyncio.run(make())
    state = _Run()

    async def main() -> Any:
        state.loop = asyncio.get_running_loop()
        state.task = asyncio.current_task()
        if state.signals:
            raise asyncio.CancelledError()
        return await make()

    def on_term(signum, frame) -> None:
        state.signals += 1
        if state.signals > 1:
            # A second cancel could end the drain: wait for it.
            _say(f"{prog}: SIGTERM again; the cancel of the running statement goes on\n")
            return
        _say(f"{prog}: SIGTERM; cancelling the running statement\n")
        if state.blocking:
            raise asyncio.CancelledError()
        if state.loop is not None and state.task is not None and not state.task.done():
            try:
                state.loop.call_soon_threadsafe(state.task.cancel)
            except RuntimeError:     # the loop has closed: the run has ended
                pass

    old = signal.signal(signal.SIGTERM, on_term)
    prev, _current = _current, state
    try:
        return asyncio.run(main())
    except asyncio.CancelledError:
        if state.signals:
            raise Terminated("stopped by SIGTERM; the running statement was cancelled"
                             " before the connection closed") from None
        raise
    finally:
        _current = prev
        signal.signal(signal.SIGTERM, old)
