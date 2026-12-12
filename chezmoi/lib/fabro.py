"""Command stages embedded in Fabro graphs. Never execute code from review packets."""

import json
import re
import subprocess
import sys
from collections import defaultdict
from collections.abc import Iterator, Sequence
from pathlib import PurePosixPath
from typing import NotRequired, TypedDict, cast

SOURCE = {
    ".c",
    ".cpp",
    ".cs",
    ".go",
    ".h",
    ".java",
    ".js",
    ".jsx",
    ".kt",
    ".mjs",
    ".php",
    ".py",
    ".rb",
    ".rs",
    ".sh",
    ".swift",
    ".ts",
    ".tsx",
    ".vue",
    ".zsh",
}
SEVERITY = ["blocker", "high", "medium", "low"]
ROUTES = ["fix-now", "needs-design", "rescope", "deferred", "needs-human"]


class Branch(TypedDict):
    id: str
    index: int
    status: str
    item_label: str
    context_updates: dict[str, dict[str, object]]


class Citation(TypedDict):
    file: str
    quote: str
    line: int


class Finding(Citation):
    severity: str
    dimension: str


class Decision(Citation):
    number: int
    route: str
    kind: NotRequired[str]


class Item(TypedDict):
    number: int
    title: str
    body: str
    files: NotRequired[list[dict[str, str]]]


def sources(scope: str) -> dict[str, str]:
    root = PurePosixPath(scope)
    if not scope or root.is_absolute() or ".." in root.parts:
        raise ValueError("scope must be a repository-relative path")
    tree = subprocess.check_output(
        ["git", "--literal-pathspecs", "ls-tree", "-rz", "HEAD", "--", str(root)]
    )
    blobs: dict[str, str] = {}
    for entry in tree.split(b"\0"):
        if entry:
            meta, path = entry.decode().split("\t", 1)
            mode, _, oid = meta.split()
            if mode.startswith("100") and PurePosixPath(path).suffix in SOURCE:
                blobs[path] = oid
    return blobs


def read_blob(oid: str) -> str:
    return subprocess.check_output(["git", "cat-file", "blob", oid]).decode()


def dispatch(work: Sequence[object]) -> None:
    # Fabro replaces larger items with a file reference. Tool-free prompts cannot open it.
    if any(len(json.dumps(task, indent=2)) > 60 * 1024 for task in work):
        raise ValueError(
            "review packet exceeds 60 KiB; narrow the scope or shorten the item"
        )
    print(json.dumps({"context_updates": {"work": work}}))


def reviews(key: str) -> Iterator[tuple[str, object]]:
    # Fabro validates each output against review.json before the barrier.
    results = cast(list[Branch], json.load(sys.stdin))
    for index, result in enumerate(results):
        if (
            result["status"] != "succeeded"
            or result["index"] != index
            or result["id"] != "review"
        ):
            raise ValueError(f"incomplete review coverage at branch {index}")
        yield result["item_label"], result["context_updates"]["output.review"][key]


def cited(row: Citation, blobs: dict[str, str]) -> bool:
    oid = blobs.get(row["file"])
    if not oid or not row["quote"].strip():
        return False
    lines = read_blob(oid).splitlines()
    line = row["line"]
    return 1 <= line <= len(lines) and lines[line - 1].strip() == row["quote"].strip()


def slices(scope: str, blobs: dict[str, str]) -> dict[str, list[str]]:
    groups: dict[str, list[str]] = defaultdict(list)
    for path in blobs:
        parts = PurePosixPath(path).relative_to(scope).parts[:-1]
        if len(parts) > 1 and parts[0] == "src":
            parts = parts[1:]
        name = "/".join(parts[:2] if parts[:1] == ("domains",) else parts[:1])
        groups[name or "."].append(path)
    if not 1 <= len(groups) <= 20:
        raise ValueError("scope must contain between 1 and 20 source slices")
    return groups


def gather_audit(scope: str) -> None:
    blobs = sources(scope)
    work: list[dict[str, object]] = []
    imports: dict[str, list[str]] = {}
    for name, paths in slices(scope, blobs).items():
        files: dict[str, str] = {}
        for path in paths:
            text = read_blob(blobs[path])
            files[path] = text
            imports[path] = [
                f"{n}: {line}"
                for n, line in enumerate(text.splitlines(), 1)
                if re.search(r"\b(import|from|require|use|include|mod|export)\b", line)
            ]
        work.append({"name": name, "files": files})
    dispatch([*work, {"name": "cross-slice", "imports": imports}])


def report_audit(scope: str) -> None:
    blobs = sources(scope)
    groups = slices(scope, blobs)
    results = list(reviews("findings"))
    if [name for name, _ in results] != [*groups, "cross-slice"]:
        raise ValueError("incomplete slice coverage")
    findings: dict[tuple[str, int, str], Finding] = {}
    for name, result in results:
        for row in cast(list[Finding], result):
            if (name != "cross-slice" and row["file"] not in groups[name]) or not cited(
                row, blobs
            ):
                raise ValueError(
                    f"invalid citation in {name}: {row['file']}:{row['line']}"
                )
            key = row["file"], row["line"], row["dimension"]
            if key not in findings or SEVERITY.index(row["severity"]) < SEVERITY.index(
                findings[key]["severity"]
            ):
                findings[key] = row
    print(
        json.dumps(
            {
                "scope": scope,
                "slices": list(groups),
                "files": len(blobs),
                "limits": "Tracked source at HEAD and import lines only. Citations checked; no refutation or issue filing.",
                "findings": sorted(
                    findings.values(), key=lambda row: SEVERITY.index(row["severity"])
                ),
            }
        )
    )


def packet(item: Item, blobs: dict[str, str]) -> dict[str, object]:
    title, body = item["title"][:200], item["body"][:2400]
    paths = [file["path"] for file in item.get("files", [])]
    paths.extend(re.findall(r"[\w./-]+\.\w+", title + "\n" + body))
    path = next((p for p in paths if p in blobs), None)
    return {
        "number": item["number"],
        "title": title,
        "body": body,
        "source": {path: read_blob(blobs[path])[:4000]} if path else {},
    }


def gather_triage(repo: str, scope: str, limit: str) -> None:
    if not re.fullmatch(r"[\w.-]+/[\w.-]+", repo) or repo.startswith("-"):
        raise ValueError("pass -I repo=owner/name")
    if scope not in {"issues", "prs", "both"}:
        raise ValueError("scope must be issues, prs or both")
    if not limit.isdecimal() or not 1 <= int(limit) <= 200:
        raise ValueError("limit must be 1 to 200 per kind")
    blobs = sources(".")
    work: list[dict[str, object]] = []
    for kind in ("issue", "pr"):
        if scope not in {"both", kind + "s"}:
            continue
        fields = "number,title,body" + (",files" if kind == "pr" else "")
        args = ["gh", kind, "list", "--repo", repo, "--state", "open"]
        raw = subprocess.check_output([*args, "--limit", limit, "--json", fields])
        items = cast(list[Item], json.loads(raw))
        for start in range(0, len(items), 4):
            batch = [packet(item, blobs) for item in items[start : start + 4]]
            name = kind + " " + " ".join(str(item["number"]) for item in batch)
            work.append({"name": name, "items": batch})
    dispatch(work)


def report_triage() -> None:
    blobs = sources(".")
    rows: list[Decision] = []
    for name, result in reviews("items"):
        kind, *numbers = name.split()
        decisions = cast(list[Decision], result)
        if sorted(str(item["number"]) for item in decisions) != sorted(numbers):
            raise ValueError(f"incomplete item coverage for {name}")
        for row in decisions:
            if not cited(row, blobs):
                row["file"] = row["quote"] = ""
                row["line"] = 0
                row["route"] = "needs-human"
            elif row["route"] == "close":
                row["route"] = "needs-human"
            row["kind"] = kind
            rows.append(row)
    print(
        json.dumps(
            {
                "limits": "First 2400 body characters and 4000 characters of one HEAD file at most. No PR diff, dependency map, independent close check or GitHub writes.",
                "items": sorted(
                    rows, key=lambda row: (ROUTES.index(row["route"]), row["number"])
                ),
            }
        )
    )
