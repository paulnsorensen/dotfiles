"""Start waiting qrun commands in the order that they arrived."""

from __future__ import annotations

import os
import re
import time
from contextlib import suppress
from pathlib import Path

# A waiter renews its file about twice a second. An older file belongs to a
# waiter that ended or stopped, and must not hold up the others.
STALE_SECONDS = 3.0
NAME = re.compile(r"wait\.(\d+)\.(\d+)\.(short|long)")


class Place:
    """One command's place among the waiting commands of this user."""

    def __init__(self, queue: Path, arrived: int, short: bool) -> None:
        self.queue: Path = queue
        self.short: bool = short
        self.rank: tuple[int, int] = (arrived, os.getpid())
        kind = "short" if short else "long"
        self.path: Path = queue / f"wait.{arrived}.{os.getpid()}.{kind}"

    def renew(self) -> None:
        # The order is a courtesy. A failed write must not stop the command.
        with suppress(OSError):
            self.path.touch(mode=0o600)

    def leave(self) -> None:
        with suppress(OSError):
            self.path.unlink()

    def blocked(self) -> bool:
        """Report whether an earlier command still waits. Remove stale files.

        A short command yields only to earlier short ones. It would otherwise
        wait as long as a heavy command does.
        """
        blocked = False
        for path in self.queue.iterdir():
            match = NAME.fullmatch(path.name)
            if not match or path == self.path:
                continue
            with suppress(FileNotFoundError):
                renewed = path.stat().st_mtime
                if abs(time.time() - renewed) >= STALE_SECONDS:
                    path.unlink()
                elif not self.short or match[3] == "short":
                    blocked |= (int(match[1]), int(match[2])) < self.rank
        return blocked
