"""Start waiting qrun commands in the order that they arrived."""

from __future__ import annotations

import os
import re
import time
from contextlib import suppress
from pathlib import Path

from scripts.qrun_capacity import own_group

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
        # The cgroup that admits no command at all for now, such as during
        # memory pressure. An empty scope concerns every caller.
        self.scope: str = ""
        group = own_group()
        self.scopes: set[str] | None = None
        if group is not None:
            self.scopes = {"", "host", *group.parts}

    # Call renew() and blocker() only under the admission lock. Otherwise one
    # caller could remove a file as stale just after its waiter renewed it.

    def renew(self) -> None:
        # The order is a courtesy. A failed write must not stop the command.
        with suppress(OSError):
            self.path.touch(mode=0o600)
            _ = self.path.write_text(f"{self.scope}\n")

    def leave(self) -> None:
        with suppress(OSError):
            self.path.unlink()

    def blocker(self) -> str | None:
        """Return the scope of the first command to wait for, or None.

        A short command yields only to earlier short ones. It would otherwise
        wait as long as a heavy command does. If a cgroup admits nothing, only
        commands in that cgroup yield. Others cannot make its wait longer.
        """
        earlier: list[tuple[tuple[int, int], str]] = []
        for path in self.queue.iterdir():
            match = NAME.fullmatch(path.name)
            if not match or path == self.path:
                continue
            # Ignore a file that another waiter removed, or that is not ours.
            with suppress(OSError, UnicodeError):
                if abs(time.time() - path.stat().st_mtime) >= STALE_SECONDS:
                    path.unlink()
                    continue
                rank = (int(match[1]), int(match[2]))
                if rank > self.rank or (self.short and match[3] == "long"):
                    continue
                scope = path.read_text().strip()
                if self.scopes is None or scope in self.scopes:
                    earlier.append((rank, scope))
        return min(earlier)[1] if earlier else None
