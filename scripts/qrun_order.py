"""Start waiting qrun commands in the order that they arrived."""

from __future__ import annotations

import os
import re
import stat
import time
from contextlib import suppress
from pathlib import Path

from scripts.qrun_capacity import group_namespace, group_path, own_group

# A waiter renews its file about twice a second. An older file belongs to a
# waiter that ended or stopped, and must not hold up the others.
STALE_SECONDS = 3.0
NAME = re.compile(r"wait\.(\d+)\.(\d+)\.(short|long)")
SCOPE_BYTES = 4096


class Place:
    """One command's place among the waiting commands of this user."""

    def __init__(self, queue: Path, arrived: int) -> None:
        self.queue: Path = queue
        self.rank: tuple[int, int] = (arrived, os.getpid())
        # Keep the ordinary registration name readable by older wrappers.
        self.path: Path = queue / f"wait.{arrived}.{os.getpid()}.long"
        self.scope: str | None = None

    # Call renew() and blocker() only under the admission lock. Otherwise one
    # caller could remove a file as stale just after its waiter renewed it.

    def renew(self) -> None:
        # Truncate before writing so a failed write cannot refresh an old stop.
        flags = os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_NOCTTY
        scope = f"{self.scope or ''}\n".encode()
        if len(scope) > SCOPE_BYTES:
            scope = b"\n"
        try:
            fd = os.open(self.path, flags, 0o600)
            try:
                info = os.fstat(fd)
                if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
                    self.leave()
                    return
                os.ftruncate(fd, 0)
                if os.write(fd, scope) != len(scope):
                    self.leave()
            finally:
                os.close(fd)
        except OSError:
            self.leave()

    def leave(self) -> None:
        with suppress(OSError):
            self.path.unlink()

    def blocker(self) -> bool:
        """Report an earlier waiter that this caller cannot pass."""
        namespace = group_namespace()
        group = own_group() if namespace else None
        own = group_path(group) if group is not None else None
        prefix = f"{namespace}:"
        waiting = False
        for path in self.queue.iterdir():
            match = NAME.fullmatch(path.name)
            if not match or path == self.path:
                continue
            earlier = (int(match[1]), int(match[2])) < self.rank
            try:
                if abs(time.time() - path.lstat().st_mtime) >= STALE_SECONDS:
                    with suppress(OSError):
                        path.unlink()
                    continue
            except FileNotFoundError:
                continue
            except OSError:
                waiting |= earlier
                continue
            if earlier and not waiting:
                waiting = own is None or not _unrelated(path, prefix, own)
        return waiting


def _unrelated(waiter: Path, prefix: str, own: Path) -> bool:
    """Use the published scope as components, never as a path to open."""
    try:
        flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_NOCTTY
        fd = os.open(waiter, flags)
        try:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                return False
            encoded = os.read(fd, SCOPE_BYTES + 1)
            if len(encoded) > SCOPE_BYTES:
                return False
            scope = encoded.decode()
        finally:
            os.close(fd)
    except (OSError, UnicodeError):
        return False
    if not scope.startswith(prefix + "/") or not scope.endswith("\n"):
        return False
    identity = scope[len(prefix) : -1]
    if any(char in identity for char in "\r\n\0"):
        return False
    blocked = Path(identity)
    return (
        str(blocked) == identity
        and not identity.startswith("//")
        and ".." not in blocked.parts
        and not own.is_relative_to(blocked)
    )
