"""Runs the ingester (ingest/ingest.lua) on a timer, and on demand.

Each run is a fresh LuaJIT process: it imports what's new and exits. When it
imported anything, the library is reloaded.
"""

from __future__ import annotations

import asyncio
import json
import logging
import time
from dataclasses import dataclass, field

from .library import Library

log = logging.getLogger("concordance-web")


@dataclass
class SyncState:
    running: bool = False
    last_started: float | None = None
    last_finished: float | None = None
    last_result: dict = field(default_factory=dict)
    last_error: str = ""
    runs: int = 0


class Syncer:
    def __init__(self, library: Library, cmd: list[str], interval: int, timeout: int = 600):
        self.library = library
        self.cmd = cmd
        self.interval = interval
        self.timeout = timeout
        self.state = SyncState()
        self._wake = asyncio.Event()
        self._lock = asyncio.Lock()
        self._task: asyncio.Task | None = None
        self._unloaded = False  # imported data the library hasn't loaded yet

    def start(self) -> None:
        self._task = asyncio.create_task(self._loop())

    async def stop(self) -> None:
        """Ends the loop, and with it an import that's running."""
        if self._task:
            self._task.cancel()
            await asyncio.gather(self._task, return_exceptions=True)

    def trigger(self) -> None:
        self._wake.set()

    async def _loop(self) -> None:
        # Show whatever an earlier run left, before the first import finishes.
        # (It may fail on what an older version left: the import brings that
        # up to date.)
        try:
            await asyncio.to_thread(self.library.reload)
        except Exception:
            log.exception("loading the data failed")
        while True:
            try:
                await self.run_once()
            except Exception:  # keep the loop alive whatever happens
                log.exception("sync failed")
            try:
                await asyncio.wait_for(self._wake.wait(), timeout=self.interval)
            except asyncio.TimeoutError:
                pass
            self._wake.clear()

    async def run_once(self) -> None:
        async with self._lock:
            st = self.state
            st.running, st.last_started = True, time.time()
            try:
                proc = await asyncio.create_subprocess_exec(
                    *self.cmd, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
                try:
                    out, err = await asyncio.wait_for(proc.communicate(), timeout=self.timeout)
                except asyncio.TimeoutError:
                    st.last_error = f"import took longer than {self.timeout} s and was stopped"
                    return
                finally:
                    # Too long, or this server is stopping: it isn't left
                    # writing to the databases.
                    if proc.returncode is None:
                        proc.kill()
                        await proc.wait()
                result = {}
                lines = out.decode(errors="replace").strip().splitlines()
                if lines:
                    try:
                        result = json.loads(lines[-1])
                    except ValueError:
                        pass
                st.last_result = result
                errors = result.get("errors") or []
                if proc.returncode != 0 or errors:
                    # The message is the first line of stderr; a traceback may follow it.
                    err_lines = err.decode(errors="replace").strip().splitlines()
                    if len(err_lines) > 6:
                        err_lines = err_lines[:1] + ["…"] + err_lines[-5:]
                    detail = "\n".join(err_lines)
                    st.last_error = "; ".join(errors) if errors else detail or f"exit status {proc.returncode}"
                    log.warning("import failed: %s", st.last_error)
                else:
                    st.last_error = ""
                # A failed run may still have imported some segments first.
                if result.get("changed") or proc.returncode != 0 or self.library.loaded_at is None:
                    self._unloaded = True
                if self._unloaded:  # if it fails, tried again after every run
                    try:
                        await asyncio.to_thread(self.library.reload)
                        self._unloaded = False
                    except Exception as e:
                        log.exception("loading the data failed")
                        st.last_error = f"Loading the imported data failed: {e!r}"
                    log.info("imported %s", result.get("imported"))
            finally:
                st.running, st.last_finished = False, time.time()
                st.runs += 1
