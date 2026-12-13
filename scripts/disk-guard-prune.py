"""Remove an old, wholly ignored Nx cache without following directory links."""

import os
import stat
import subprocess
import sys
import time

AGE_SECONDS = 24 * 60 * 60
FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC


def mount_id(fd):
    if sys.platform == "darwin":
        return os.fstat(fd).st_dev
    with open(f"/proc/self/fdinfo/{fd}", encoding="ascii") as info:
        for line in info:
            if line.startswith("mnt_id:"):
                return line.split(":", 1)[1].strip()
    raise OSError("mount ID unavailable")


def mount_points(path):
    points = []
    with open(path, encoding="utf-8") as info:
        for line in info:
            parts = line.split(" - ", 1)
            fields = parts[0].split()
            if len(parts) != 2 or len(fields) < 6 or len(parts[1].split()) < 3:
                raise OSError("invalid mountinfo")
            try:
                int(fields[0])
                int(fields[1])
            except ValueError as exc:
                raise OSError("invalid mountinfo") from exc
            point = fields[4]
            for code, value in (
                ("\\040", " "),
                ("\\011", "\t"),
                ("\\012", "\n"),
                ("\\134", "\\"),
            ):
                point = point.replace(code, value)
            if not point.startswith("/") or os.path.normpath(point) != point:
                raise OSError("invalid mountinfo path")
            points.append(point)
    if "/" not in points:
        raise OSError("incomplete mountinfo")
    return points


def darwin_mount_points():
    """Read names directly: mount(8) text can contain ' on ' and newlines."""
    import ctypes as c

    # Darwin's 64-bit struct statfs (sys/mount.h). Keep the complete stride:
    # getmntinfo returns a borrowed array, not one record at a time.
    class StatFS(c.Structure):
        _fields_ = [
            ("bsize_iosize", c.c_uint32 * 2),
            ("counts", c.c_uint64 * 5),
            ("fsid", c.c_int32 * 2),
            ("owner_type_flags_subtype", c.c_uint32 * 4),
            ("fstypename", c.c_char * 16),
            ("mntonname", c.c_char * 1024),
            ("mntfromname", c.c_char * 1024),
            ("flags_ext_reserved", c.c_uint32 * 8),
        ]

    libc = c.CDLL(None)
    getmntinfo = getattr(libc, "getmntinfo$INODE64", libc.getmntinfo)
    table = c.POINTER(StatFS)()
    getmntinfo.argtypes = [c.POINTER(c.POINTER(StatFS)), c.c_int]
    count = getmntinfo(c.byref(table), 2)  # MNT_NOWAIT
    if count <= 0 or not table:
        raise OSError("mount table unavailable")
    points = []
    for i in range(count):
        name = table[i].mntonname
        point = name.decode("utf-8")
        if (
            len(name) >= 1023
            or not point.startswith("/")
            or os.path.normpath(point) != point
        ):
            raise OSError("invalid or truncated mount path")
        points.append(point)
    if "/" not in points:
        raise OSError("incomplete mount table")
    return points


def darwin_path(path):
    # APFS may report the Data-volume spelling instead of the firmlink.
    import unicodedata

    path = unicodedata.normalize("NFD", path).casefold()
    prefix = "/system/volumes/data"
    if path == prefix or path.startswith(prefix + "/"):
        return path[len(prefix) :] or "/"
    return path


def assert_no_subtree_mounts(worktree):
    if (
        not worktree.startswith("/")
        or worktree == "/"
        or os.path.normpath(worktree) != worktree
    ):
        raise OSError("invalid worktree path")
    darwin = sys.platform == "darwin"
    points = darwin_mount_points() if darwin else mount_points("/proc/self/mountinfo")
    fixture = os.environ.get("DISK_GUARD_MOUNTINFO")
    if fixture and fixture != "/proc/self/mountinfo":
        points.extend(mount_points(fixture))
    if darwin:
        worktree = darwin_path(worktree)
        points = [darwin_path(point) for point in points]
    if worktree == "/" or any(
        point == worktree or point.startswith(worktree + "/") for point in points
    ):
        raise OSError("mount in worktree")


def check_subtree(worktree):
    try:
        assert_no_subtree_mounts(worktree)
        parent_fd, wt_fd = open_absolute(worktree)
        try:
            if mount_id(parent_fd) != mount_id(wt_fd):
                raise OSError("worktree is a mount")
        finally:
            os.close(wt_fd)
            os.close(parent_fd)
    except (OSError, ValueError) as exc:
        print(f"mount proof unavailable: {exc}", file=sys.stderr)
        return 1
    return 0


def open_absolute(path):
    if not path.startswith("/") or path == "/":
        raise OSError("invalid worktree path")
    current = os.open("/", FLAGS)
    parent = None
    try:
        for part in path.split("/")[1:]:
            if not part or part in (".", ".."):
                raise OSError("invalid worktree path component")
            child = os.open(part, FLAGS, dir_fd=current)
            if parent is not None:
                os.close(parent)
            parent, current = current, child
        return parent, current
    except BaseException:
        os.close(current)
        if parent is not None:
            os.close(parent)
        raise


def source_recent(fd, cutoff, base_mount):
    for name in os.listdir(fd):
        if name in (".nx", "node_modules", "dist"):
            continue
        meta = os.stat(name, dir_fd=fd, follow_symlinks=False)
        if stat.S_ISDIR(meta.st_mode):
            child = os.open(name, FLAGS, dir_fd=fd)
            try:
                if mount_id(child) != base_mount or source_recent(
                    child, cutoff, base_mount
                ):
                    return True
            finally:
                os.close(child)
        elif stat.S_ISREG(meta.st_mode) and meta.st_mtime >= cutoff:
            return True
    return False


def entries(fd, rel, cutoff, base_mount):
    names = os.listdir(fd)
    paths = {}
    for name in names:
        if name in (".git", ".gitignore"):
            raise OSError("nested Git metadata or ignore rules")
        child_rel = f"{rel}/{name}"
        meta = os.stat(name, dir_fd=fd, follow_symlinks=False)
        if meta.st_uid != os.getuid() or meta.st_mtime >= cutoff:
            raise OSError("recent or foreign-owned cache entry")
        if stat.S_ISDIR(meta.st_mode):
            child = os.open(name, FLAGS, dir_fd=fd)
            try:
                if mount_id(child) != base_mount:
                    raise OSError("nested mount")
                paths.update(entries(child, child_rel, cutoff, base_mount))
            finally:
                os.close(child)
        elif stat.S_ISREG(meta.st_mode) and meta.st_nlink == 1:
            child = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=fd)
            try:
                if mount_id(child) != base_mount:
                    raise OSError("mounted file")
            finally:
                os.close(child)
        else:
            raise OSError("link or special cache entry")
        paths[child_rel] = (meta.st_dev, meta.st_ino, meta.st_mode)
    return paths


def git_ok(worktree_fd, paths, target):
    os.fchdir(worktree_fd)
    commands = (
        ["git", "ls-files", "-z", "--cached", "--", target],
        ["git", "ls-files", "-z", "--others", "--exclude-standard", "--", target],
    )
    for command in commands:
        result = subprocess.run(
            command, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=False
        )
        if result.returncode != 0 or result.stdout:
            return False
    names = [target, *paths]
    result = subprocess.run(
        ["git", "check-ignore", "--no-index", "-z", "--stdin"],
        input=b"\0".join(os.fsencode(name) for name in names) + b"\0",
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        check=False,
    )
    return result.returncode == 0 and set(result.stdout.split(b"\0")[:-1]) == {
        os.fsencode(name) for name in names
    }


def remove(fd, rel, approved, cutoff):
    for name in os.listdir(fd):
        path = f"{rel}/{name}"
        meta = os.stat(name, dir_fd=fd, follow_symlinks=False)
        if approved.get(path) != (meta.st_dev, meta.st_ino, meta.st_mode):
            raise OSError("cache entry changed after inspection")
        if meta.st_uid != os.getuid() or meta.st_mtime >= cutoff:
            raise OSError("cache entry became recent or foreign-owned")
        if stat.S_ISDIR(meta.st_mode):
            child = os.open(name, FLAGS, dir_fd=fd)
            try:
                if mount_id(child) != mount_id(fd):
                    raise OSError("nested mount changed")
                remove(child, path, approved, cutoff)
            finally:
                os.close(child)
            os.rmdir(name, dir_fd=fd)
        elif stat.S_ISREG(meta.st_mode):
            child = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=fd)
            try:
                if mount_id(child) != mount_id(fd):
                    raise OSError("mounted file changed")
            finally:
                os.close(child)
            os.unlink(name, dir_fd=fd)
        else:
            raise OSError("cache entry changed to link or special file")


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "--check-subtree":
        return check_subtree(sys.argv[2])
    if (
        len(sys.argv) != 4
        or sys.argv[2] not in ("cache", "workspace-data")
        or sys.argv[3] not in ("true", "false")
    ):
        print("invalid prune arguments", file=sys.stderr)
        return 2
    worktree, name, dry_run = sys.argv[1:]
    target = f".nx/{name}"
    path = f"{worktree}/{target}"
    try:
        assert_no_subtree_mounts(worktree)
        parent_fd, wt_fd = open_absolute(worktree)
        try:
            base_mount = mount_id(wt_fd)
            if mount_id(parent_fd) != base_mount:
                raise OSError("worktree is a mount")
            if os.fstat(wt_fd).st_uid != os.getuid():
                raise OSError("foreign-owned worktree")
            cutoff = time.time() - AGE_SECONDS
            if source_recent(wt_fd, cutoff, base_mount):
                raise OSError(
                    "source changed in the last 24 h or a source mount exists"
                )
            nx_fd = os.open(".nx", FLAGS, dir_fd=wt_fd)
            try:
                if (
                    mount_id(nx_fd) != base_mount
                    or os.fstat(nx_fd).st_uid != os.getuid()
                ):
                    raise OSError("mounted or foreign-owned .nx")
                target_fd = os.open(name, FLAGS, dir_fd=nx_fd)
                try:
                    meta = os.fstat(target_fd)
                    if (
                        mount_id(target_fd) != base_mount
                        or meta.st_uid != os.getuid()
                        or meta.st_mtime >= cutoff
                    ):
                        raise OSError("mounted, foreign-owned or recent cache")
                    paths = entries(target_fd, target, cutoff, base_mount)
                    if not git_ok(wt_fd, paths, target):
                        raise OSError("cache is not wholly Git-ignored")
                    if dry_run == "true":
                        print(f"would delete {path}")
                    else:
                        remove(target_fd, target, paths, cutoff)
                        current = os.stat(name, dir_fd=nx_fd, follow_symlinks=False)
                        if (current.st_dev, current.st_ino) != (
                            meta.st_dev,
                            meta.st_ino,
                        ):
                            raise OSError("cache directory changed after inspection")
                        os.rmdir(name, dir_fd=nx_fd)
                        print(f"delete {path}")
                finally:
                    os.close(target_fd)
            finally:
                os.close(nx_fd)
        finally:
            os.close(wt_fd)
            os.close(parent_fd)
    except (OSError, ValueError, IndexError) as exc:
        print(f"skip {path}: {exc}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
