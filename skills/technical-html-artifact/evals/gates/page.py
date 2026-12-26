"""Check the shared, static evidence in a pair. The judge checks the requested decision.

The grader sees only the staged input and output, not the prompt. Do not execute
submitted JavaScript or infer that a working control follows from its markup.
"""

import json
import re
import sys
from html.parser import HTMLParser
from pathlib import Path
from typing import TYPE_CHECKING, TypeVar

if TYPE_CHECKING:
    from typing import override
else:
    _Method = TypeVar("_Method")

    def override(method: _Method) -> _Method:
        return method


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


VOID = {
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
    "param",
    "source",
    "track",
    "wbr",
}
# Scope omitted endings to their own containers, even when those containers nest.
IMPLIED_ENDS = (
    (("li",), ("ol", "ul", "menu")),
    (("dt", "dd"), ("dl",)),
    (("td", "th"), ("tr", "table")),
    (("tr",), ("tbody", "thead", "tfoot", "table")),
    (("tbody", "thead", "tfoot"), ("table",)),
)
P_SCOPE = ("button", "desc", "foreignobject", "html", "table", "td", "th", "title")
P_END = {
    "address",
    "article",
    "aside",
    "blockquote",
    "details",
    "dialog",
    "div",
    "dl",
    "dt",
    "dd",
    "fieldset",
    "figcaption",
    "figure",
    "footer",
    "form",
    "h1",
    "h2",
    "h3",
    "h4",
    "h5",
    "h6",
    "header",
    "hgroup",
    "hr",
    "li",
    "main",
    "menu",
    "nav",
    "ol",
    "p",
    "pre",
    "search",
    "section",
    "table",
    "ul",
}
BLOCK = P_END | {
    "body",
    "br",
    "caption",
    "legend",
    "summary",
    "tbody",
    "td",
    "th",
    "thead",
    "tr",
    "tfoot",
}
NONVISIBLE = {"title", "style", "script", "template"}
RESOURCE_LINKS = {"stylesheet", "icon", "manifest", "preload", "modulepreload"}
CSS_RESOURCES = re.compile(
    r"""
    /\*(?:[^*]|\*(?!/))*\*/ |
    (?<![\w-])url\(\s*(?:"([^"]*)"|'([^']*)'|([^"')]*))\s*\) |
    @import\b(?:\s|/\*(?:[^*]|\*(?!/))*\*/)*(?:"([^"]*)"|'([^']*)') |
    "(?:\\.|[^"\\])*" | '(?:\\.|[^'\\])*'
    """,
    re.IGNORECASE | re.DOTALL | re.VERBOSE,
)


HTML_WHITESPACE = " \t\r\n\f"


def external(url: str | None) -> bool:
    url = (url or "").strip(HTML_WHITESPACE).lower()
    return bool(url and not url.startswith(("data:", "#")))


def css_dependency(css: str) -> bool:
    return any(
        external(url) for match in CSS_RESOURCES.finditer(css) for url in match.groups()
    )


def srcset_dependency(srcset: str) -> bool:
    while srcset := srcset.lstrip(HTML_WHITESPACE + ","):
        # Commas inside the URL, notably in data URLs, are not separators.
        url, *tail = re.split(f"[{HTML_WHITESPACE}]+", srcset, maxsplit=1)
        if external(url.rstrip(",")):
            return True
        srcset = tail[0] if tail else ""
        if not url.endswith(","):
            _, _, srcset = srcset.partition(",")
    return False


class Page(HTMLParser):
    def __init__(self) -> None:
        super().__init__()
        self.parts: list[str] = []
        self.open_tags: list[tuple[str, bool]] = []
        self.dependency: bool = False
        self.markup: bool = False

    @override
    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        attributes = dict(attrs)
        resources = ["src"]
        rels = (attributes.get("rel") or "").lower().split()
        if tag == "link" and RESOURCE_LINKS.intersection(rels):
            resources.append("href")
        if tag in ("image", "use", "feimage", "script"):
            resources.extend(("href", "xlink:href"))
        if tag == "video":
            resources.append("poster")
        if tag == "object":
            resources.append("data")
        self.dependency |= (
            any(external(attributes.get(key)) for key in resources)
            or srcset_dependency(attributes.get("srcset") or "")
            or css_dependency(attributes.get("style") or "")
        )

        if tag in P_END:
            self.close_tags(("p",), P_SCOPE)
        for names, scope in IMPLIED_ENDS:
            if tag in names:
                self.close_tags(names, scope)
                break
        hidden = (
            "hidden" in attributes
            or tag in NONVISIBLE
            or bool(self.open_tags and self.open_tags[-1][1])
        )
        if not hidden and tag in BLOCK:
            self.parts.append(" ")
        if tag not in VOID:
            self.open_tags.append((tag, hidden))
            self.markup |= not hidden

    def close_tags(self, names: tuple[str, ...], scope: tuple[str, ...]) -> None:
        for i in range(len(self.open_tags) - 1, -1, -1):
            name, _ = self.open_tags[i]
            if name in names:
                if any(
                    name in BLOCK and not hidden for name, hidden in self.open_tags[i:]
                ):
                    self.parts.append(" ")
                del self.open_tags[i:]
                return
            if name == "template" or name in scope:
                return

    @override
    def handle_endtag(self, tag: str) -> None:
        scope = (
            P_SCOPE
            if tag == "p"
            else next((scope for names, scope in IMPLIED_ENDS if tag in names), ())
        )
        self.close_tags((tag,), scope)

    @override
    def handle_data(self, data: str) -> None:
        if self.open_tags and self.open_tags[-1][0] == "style":
            self.dependency |= css_dependency(data)
        if not self.open_tags or not self.open_tags[-1][1]:
            self.parts.append(data)


def evidence(family: str, source: str, html: str, text: str) -> str:
    lines = source.splitlines()

    def contains(value: str, suffix: str = "") -> bool:
        end = r"(?!\d)" if value.isdigit() else r"(?!\w)"
        return bool(
            re.search(r"(?<!\w)" + re.escape(value) + suffix + end, text, re.IGNORECASE)
        )

    required: list[str]
    match family:
        case "request-trace":
            for line in lines:
                if " API returned " in line:
                    time, request, _, _, status = line.split()
                    if contains(time, "Z?") and contains(request) and contains(status):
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
    try:
        html = output.read_text(encoding="utf-8")
    except UnicodeDecodeError:
        return "requested HTML is not valid UTF-8"
    page = Page()
    page.feed(html)
    page.close()
    if page.dependency:
        return "non-embedded resource"
    text = " ".join("".join(page.parts).split())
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
