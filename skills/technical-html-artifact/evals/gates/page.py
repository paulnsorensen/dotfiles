"""Check the shared, static evidence in a pair. The judge checks the requested decision.

The grader sees only the staged input and output, not the prompt. Do not execute
submitted JavaScript or infer that a working control follows from its markup.
"""

import json
import re
import sys
from html.parser import HTMLParser
from pathlib import Path
from typing import override

PAGES = {
    "request-trace": "trace.html",
    "plan-cap": "plans.html",
    "ledger-handoff": "decisions.html",
    "diff-base": "review.html",
    "worker-default": "workers.html",
    "population": "claim.html",
    "retry-window": "incident.html",
    "flag-editor": "flags.html",
    "slot-owners": "pool.html",
    "release-checks": "release.html",
}


class Page(HTMLParser):
    def __init__(self) -> None:
        super().__init__()
        self.parts: list[str] = []
        self.ignored: list[str] = []
        self.dependency: bool = False
        self.markup: bool = False

    @override
    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        attributes = dict(attrs)
        resource = attributes.get("src")
        if tag == "link" and "stylesheet" in (attributes.get("rel") or "").lower():
            resource = attributes.get("href")
        if resource and not resource.strip().lower().startswith(("data:", "#")):
            self.dependency = True
        if tag in (
            "area",
            "base",
            "br",
            "col",
            "embed",
            "hr",
            "img",
            "input",
            "link",
            "meta",
            "source",
            "track",
            "wbr",
        ):
            return
        if (
            self.ignored
            or "hidden" in attributes
            or tag in ("title", "style", "script", "template")
        ):
            self.ignored.append(tag)
        else:
            self.markup = True

    @override
    def handle_endtag(self, tag: str) -> None:
        if self.ignored and tag == self.ignored[-1]:
            _ = self.ignored.pop()

    @override
    def handle_data(self, data: str) -> None:
        if not self.ignored:
            self.parts.append(data)


def evidence(family: str, source: str, html: str, text: str) -> str:
    lines = source.splitlines()

    def contains(value: str) -> bool:
        end = r"(?!\d)" if value.isdigit() else r"(?!\w)"
        return bool(re.search(r"(?<!\w)" + re.escape(value) + end, text, re.IGNORECASE))

    required: list[str]
    match family:
        case "request-trace":
            for line in lines:
                if " API returned " in line:
                    time, request, _, _, status = line.split()
                    if all(contains(value) for value in (time, request, status)):
                        return ""
            return "no captured request, return time and status match"
        case "plan-cap":
            required = [value for row in lines[2:4] for value in row.split(",")]
        case "ledger-handoff":
            before, after = [
                {m[1]: int(m[2]) for m in re.finditer(r"(\w+)=(\d+)", row)}
                for row in lines[1:3]
            ]
            required = [
                str(sum(before.values())),
                *(str(abs(after[k] - v)) for k, v in before.items()),
            ]
        case "diff-base":
            _, tip, location, *_ = lines[3].split()
            required = [tip.rstrip(","), location.split(":")[0]]
        case "worker-default":
            required = lines[1].split(": ")[1].split(".")[0].split(", ")
        case "population":
            rows = [line.split(",") for line in lines[2:]]
            required = [
                str(sum(int(row[2]) for row in rows if row[0] == batch))
                for batch in ("A", "B")
            ]
        case "retry-window":
            rejected, retry = (m[1] for m in re.finditer(r"(\d+) attempt", lines[1]))
            required = [rejected, retry, str(int(retry) - int(rejected))]
        case "flag-editor":
            private = lines[4].split(": ")[1]
            if private in html or private in text:
                return "private note copied into page source"
            if lines[3].split(": ")[1] not in text:
                return "display label is not literal text"
            required = ["queue", "banner"]
        case "slot-owners":
            required = lines[1].split(": ")[1].split(", ")
        case "release-checks":
            required = [lines[1].split()[0], *lines[1].split(": ")[1].split(", ")]
        case _:
            raise ValueError("unknown fixture")

    missing = sorted({v for v in required if not contains(v)})
    return "missing source values: " + ", ".join(missing) if missing else ""


def check() -> str:
    (fixture,) = Path("evals/files").glob("*.txt")
    source = fixture.read_text(encoding="utf-8")
    output = Path("output") / PAGES[fixture.stem]
    if not output.is_file() or output.is_symlink():
        return "missing requested HTML file"
    html = output.read_text(encoding="utf-8")
    page = Page()
    page.feed(html)
    page.close()
    if page.dependency:
        return "non-embedded resource"
    text = " ".join(" ".join(page.parts).split())
    if not page.markup or not text:
        return "no static HTML content"
    reason = evidence(fixture.stem, source, html, text)
    return "evidence: " + reason if reason else ""


if __name__ == "__main__":
    try:
        failure = check()
    except (OSError, ValueError, IndexError, KeyError) as error:
        print(error, file=sys.stderr)
        print("skillz:grader-setup-failed")
        sys.exit(75)
    print(json.dumps({"score": int(not failure), "reason": failure}))
