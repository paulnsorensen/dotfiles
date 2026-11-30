"""Critic policy: target repositories, component tags, owned-source allowlist, leakage denylist."""

from __future__ import annotations

import ast
import posixpath
import re
from collections.abc import Callable, Iterable
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

# One path class per component tag. A path outside every class is not owned.
_CLASSES: dict[str, tuple[re.Pattern[str], ...]] = {
    "global-doc": (
        re.compile(r"^(AGENTS|CLAUDE)\.md$"),
        re.compile(r"^(agents|agent-profile)/AGENTS\.md$"),
        re.compile(r"^profiles/[^/]+/(AGENTS|CLAUDE)\.md$"),
    ),
    "preamble": (re.compile(r"^agents/preamble\.md$"),),
    "agent-def": (
        re.compile(r"^agents/registry\.yaml$"),
        re.compile(r"^agents/agent_definitions/.+"),
    ),
    "hook": (
        re.compile(r"^agents/hooks/.+"),
        re.compile(r"^claude/hooks/.+"),
    ),
    "skill": (re.compile(r"^skills/[^/_][^/]*/.+"),),
}
COMPONENTS = tuple(_CLASSES)

# The loop must not edit its own critic, gate, soak check, or measurement.
SELF_EDIT_PREFIXES = ("skills/harness-climb/", "skills/session-analytics/")

BUDGET_CONFIG = "agents/instruction-budgets.toml"
RUNTIME_PREFIXES = (
    ".claude/",
    ".codex/",
    ".omp/",
    ".pi/",
    ".cursor/",
    ".copilot/",
    "chezmoi/private_dot_codex/",
)
NGRAM = 8
MIN_PROJECT_LEN = 5


def _runtime(path: str) -> bool:
    return path.startswith(RUNTIME_PREFIXES)


def _cargo_package(name: str) -> Callable[[str], bool]:
    """A check that the text of a `Cargo.toml` names the package `name`.

    Only `[package] name` counts. A `[[bin]]` or `[lib]` name is another name.
    """

    def named(text: str) -> bool:
        import tomllib  # local: ruff 0.16 and 0.17 class this module differently

        try:
            package = tomllib.loads(text).get("package")
        except tomllib.TOMLDecodeError:
            return False
        return isinstance(package, dict) and package.get("name") == name

    return named


@dataclass(frozen=True)
class Target:
    """The policy of one target repository.

    `classes` maps each component tag to the paths that the deployed tool reads.
    `refused` holds (check, category, test) entries; the first hit wins.
    `tests` paths and the `support` paths of a tag can change beside a component.
    A support path that another component owns can change only inside `test_module`.
    """

    name: str
    classes: dict[str, tuple[re.Pattern[str], ...]]
    refused: tuple[tuple[str, str, Callable[[str], Any]], ...]
    executable: tuple[str, ...] = ()
    tests: tuple[re.Pattern[str], ...] = ()
    support: dict[str, tuple[re.Pattern[str], ...]] = field(default_factory=dict)
    # The opening lines of an in-source test module; the match ends on its first line.
    test_module: re.Pattern[str] | None = None
    inline_test: re.Pattern[str] | None = None  # a removed line of an in-source test
    inline_skip: re.Pattern[str] | None = None  # an added line that turns a test off
    # (file at base, a check of its text) that marks the repository of this policy
    identity: tuple[str, Callable[[str], bool]] | None = None
    budget_cmd: str | None = None
    base_text_exempt: bool = (
        False  # a prompt n-gram of a changed file's base text cannot leak
    )
    lab: tuple[tuple[str, str], ...] = ()  # (name, command) checks that freeze runs
    replay_components: tuple[str, ...] = ()  # tags that change tool output
    deploy_log: str = "sync-history.log"  # the log in the dotfiles state directory
    # True: the log holds build commits of an installed binary, and other commits deploy with it.
    build_log: bool = False
    comparison_every: int | None = None  # merged rounds between powered comparisons

    @property
    def components(self) -> tuple[str, ...]:
        return tuple(self.classes)

    def classify(self, path: str) -> str | None:
        """The component that owns a deployed path. A test path has no component."""
        if self.is_test(path):
            return None
        for tag, patterns in self.classes.items():
            if any(p.match(path) for p in patterns):
                return tag
        return None

    def is_test(self, path: str) -> bool:
        return any(p.match(path) for p in self.tests)

    def accepts(self, path: str, tag: str) -> bool:
        """True when a round of component `tag` may change `path`."""
        return (
            self.classify(path) == tag
            or self.is_test(path)
            or any(p.match(path) for p in self.support.get(tag, ()))
        )

    def owns(self, path: str) -> bool:
        return any(self.accepts(path, tag) for tag in self.classes)


DOTFILES = Target(
    name="dotfiles",
    classes=_CLASSES,
    refused=(
        ("scope", "runtime-output", _runtime),
        ("budget", "budget-config", BUDGET_CONFIG.__eq__),
        ("scope", "self-edit", lambda p: p.casefold().startswith(SELF_EDIT_PREFIXES)),
    ),
    executable=("hook",),
    budget_cmd="bin/agent-instruction-budget agents/instruction-budgets.toml",
)

# The tilth repository. Each tag names one model-facing surface of the binary.
# The first matching class wins, so `tilth-core` holds the rest of `src/`.
_TILTH_CLASSES: dict[str, tuple[re.Pattern[str], ...]] = {
    "tilth-preamble": (re.compile(r"^prompts/preamble\.md$"),),
    "tilth-tool-desc": (re.compile(r"^prompts/tools/.+"),),
    "tilth-instructions": (re.compile(r"^prompts/.+"),),
    "tilth-hook": (re.compile(r"^src/hook/.+"),),
    "tilth-read": (
        re.compile(r"^src/read/.+"),
        re.compile(r"^src/mcp/tools/read(\.rs$|/.+)"),
    ),
    "tilth-search": (
        re.compile(r"^src/search/.+"),
        re.compile(r"^src/mcp/tools/search_v2(\.rs$|/.+)"),
    ),
    "tilth-write": (
        re.compile(r"^src/edit/.+"),
        re.compile(r"^src/mcp/tools/write(\.rs$|/.+)"),
    ),
    "tilth-core": (re.compile(r"^src/.+"),),
}

TILTH = Target(
    name="tilth",
    classes=_TILTH_CLASSES,
    refused=(
        ("scope", "runtime-output", _runtime),
        # The judges of the loop: the benchmark, the ratchet thresholds, and CI.
        ("scope", "benchmark", re.compile(r"^benchmark/").match),
        ("scope", "ratchet", re.compile(r"^perf/ratchet/").match),
        ("scope", "ci", re.compile(r"^\.github/").match),
        # The fork version identity. The deploy signal reads the commit that `build.rs` adds.
        (
            "scope",
            "version-line",
            re.compile(
                r"^(Cargo\.(toml|lock)|fuzz/Cargo\.lock|build\.rs|npm(-nightly)?/package\.json"
                r"|tests/mcp_v2/test_version_identity\.py)$"
            ).match,
        ),
        ("scope", "fork-law", re.compile(r"^CLAUDE\.md$").match),
    ),
    executable=("tilth-hook",),
    # A Rust test file in `src/` is a test, not a deployed surface.
    tests=(
        re.compile(r"^tests/.+"),
        re.compile(r"^src/(.+/)?(tests|[^/]+_tests)\.rs$"),
    ),
    # `AGENTS.md` is the generated copy of `prompts/mcp.md`. The test module of
    # `src/mcp/mod.rs` holds its byte lock and the phrase pins of the tool descriptions.
    support={
        "tilth-instructions": (
            re.compile(r"^AGENTS\.md$"),
            re.compile(r"^src/mcp/mod\.rs$"),
        ),
        "tilth-tool-desc": (re.compile(r"^src/mcp/mod\.rs$"),),
    },
    # A fixture string can hold `mod tests {`, so the guard line must come first.
    # Lines that hold only attributes can follow it. A line with an item takes the guard.
    test_module=re.compile(
        r"^#\[cfg\(test\)\]\n((?:#\[[^\n]*\][ \t]*\n)*mod tests\s*\{[^\n]*)$",
        re.MULTILINE,
    ),
    inline_test=re.compile(r"\bassert\w*!|#\[(test|should_panic|cfg\(test\))"),
    inline_skip=re.compile(r"#\[ignore"),
    identity=("Cargo.toml", _cargo_package("tilth")),
    lab=(("check", "just check"), ("ratchet", "python3 scripts/ratchet_gate.py")),
    replay_components=("tilth-read", "tilth-search", "tilth-write", "tilth-core"),
    deploy_log="tilth-history.log",
    build_log=True,
    comparison_every=4,
    # A tool description is one long line, so an edit adds the whole text again.
    base_text_exempt=True,
)

TARGETS: dict[str, Target] = {target.name: target for target in (DOTFILES, TILTH)}
# Words that name a directory or a common English word, not a project.
# A session cwd basename in this set never enters the project denylist.
# Names shorter than MIN_PROJECT_LEN never enter it, so they are not listed.
PROJECT_STOPWORDS = {
    "scripts",
    "script",
    "tests",
    "hooks",
    "press",
    "plate",
    "harness",
    "specs",
    "internal",
    "modules",
    "module",
    "package",
    "packages",
    "research",
    "build",
    "builds",
    "config",
    "configs",
    "skills",
    "skill",
    "agents",
    "agent",
    "notes",
    "tools",
    "utils",
    "common",
    "shared",
    "output",
    "outputs",
    "cache",
    "tmpdir",
    "trash",
    "backup",
    "archive",
    "reference",
    "references",
    "examples",
    "example",
    "sandbox",
    "scratch",
    "playground",
    "vendor",
    "assets",
    "static",
    "public",
    "private",
    "about",
    "after",
    "again",
    "being",
    "below",
    "could",
    "every",
    "first",
    "green",
    "other",
    "right",
    "their",
    "there",
    "these",
    "those",
    "three",
    "under",
    "until",
    "where",
    "which",
    "while",
    "would",
    "write",
    "local",
    "global",
}


def local_skill_names(tree_listing: str) -> set[str]:
    """Skill names from `git ls-tree -d --name-only <base> skills/`, one path per line.

    A vendored skill has no local directory, so its name is never in this set.
    """
    return {
        line.removeprefix("skills/")
        for line in tree_listing.splitlines()
        if line.startswith("skills/")
    }


def classify(path: str, target: Target = DOTFILES) -> str | None:
    """Component tag for a path, or None when no class matches."""
    return target.classify(path)


def _normalized(path: str) -> str | None:
    if path.startswith(("/", "~")) or "\\" in path:
        return None
    clean = posixpath.normpath(path)
    return None if clean.startswith("..") else clean


def check_scope(
    paths: Iterable[str], local_skills: set[str], target: Target = DOTFILES
) -> list[dict[str, str]]:
    """Scope violations. A skill path is owned only when `skills/<name>/` exists at base."""
    violations = []
    folded_local = {name.casefold() for name in local_skills}
    for path in paths:
        clean = _normalized(path)
        if clean is None:
            violations.append(
                {"check": "scope", "category": "invalid-path", "path": path}
            )
            continue
        refusal = next(
            ((check, cat) for check, cat, hit in target.refused if hit(clean)), None
        )
        if refusal:
            violations.append(
                {"check": refusal[0], "category": refusal[1], "path": path}
            )
        elif not target.owns(clean):
            violations.append(
                {"check": "scope", "category": "outside-allowlist", "path": path}
            )
        elif (
            target.classify(clean) == "skill"
            and clean.split("/")[1].casefold() not in folded_local
        ):
            violations.append({"check": "scope", "category": "vendored", "path": path})
    return violations


def tag_of(tags: dict[str, Any], path: str) -> list[Any]:
    """The tags a map gives one path, as a list: empty when absent, one item for a bare tag."""
    raw = tags.get(path)
    return [] if raw is None else (raw if isinstance(raw, list) else [raw])


def executable_warnings(paths: Iterable[str], target: Target = DOTFILES) -> list[str]:
    """One warning per hook path. A hook runs code in every later session."""
    return [
        f"executable change: {path} is a hook and runs code in every later session"
        for path in paths
        if target.classify(path) in target.executable
    ]


def test_warnings(
    statuses: dict[str, str],
    added: dict[str, list[tuple[int, str]]],
    removed: dict[str, list[tuple[int, str]]],
    target: Target,
    old_text: Callable[[str], str] | None = None,
) -> list[str]:
    """One warning per existing test that the diff changes. A new test file gives none.

    `statuses` maps each changed path to its git status letter. An in-source
    test counts when the diff removes a line of the test module, removes a
    line that `inline_test` matches, or adds a skip mark. `old_text` gives the
    base text of a path; without it only the line patterns apply.
    """
    warnings = []
    for path, status in statuses.items():
        if target.is_test(path):
            if status != "A":
                verb = "deletes" if status == "D" else "changes"
                warnings.append(
                    f"test change: the diff {verb} the existing test {path}"
                )
            continue
        if status == "A":
            continue
        gone = removed.get(path, [])
        span = test_span(old_text(path), target) if old_text and gone else None
        changed = {
            number
            for number, text in gone
            if (span and span[0] <= number <= span[1])
            or (target.inline_test and target.inline_test.search(text))
        }
        lines = len(changed)
        if target.inline_skip:
            lines += sum(
                1 for _, text in added.get(path, []) if target.inline_skip.search(text)
            )
        if lines:
            warnings.append(
                f"test change: the diff changes {lines} existing test line(s) in {path}"
            )
    return warnings


def test_span(text: str, target: Target) -> tuple[int, int] | None:
    """The first and last line of the in-source test module of a file, or None.

    The module starts at group 1 of the `test_module` match: the lines after the
    guard line. So a change to the guard itself is a change to production code.
    The module ends at the next line that starts with `}` in column 0, with or
    without a comment after it. A test fixture that holds such a line ends the
    span early. The lines after it then count as production code, which is the
    safe side.
    """
    match = target.test_module.search(text) if target.test_module else None
    if match is None:
        return None
    start = text.count("\n", 0, match.start(1)) + 1
    opened = text.count("\n", 0, match.end()) + 1
    lines = text.split("\n")
    for number in range(opened + 1, len(lines) + 1):
        if lines[number - 1].startswith("}"):
            return start, number
    return None


def only_tests(
    path: str,
    old: Callable[[], str],
    new: Callable[[], str],
    added: dict[str, list[tuple[int, str]]],
    removed: dict[str, list[tuple[int, str]]],
    target: Target,
) -> bool:
    """True when every line that a diff changes in `path` is inside its test module.

    `old` and `new` read the file text on each side of the diff. Added lines
    count against `new`, and removed lines count against `old`. A side with no
    changed line is not read, so a file that the diff adds or deletes is valid.
    """
    sides = ((new, added.get(path, [])), (old, removed.get(path, [])))
    if not any(lines for _, lines in sides):
        return False
    for read, lines in sides:
        span = test_span(read(), target) if lines else (0, 0)
        if span is None or any(not span[0] <= number <= span[1] for number, _ in lines):
            return False
    return True


def support_violations(
    paths: Iterable[str],
    tags: dict[str, Any],
    texts: Callable[[str], tuple[Callable[[], str], Callable[[], str]]],
    added: dict[str, list[tuple[int, str]]],
    removed: dict[str, list[tuple[int, str]]],
    target: Target,
) -> list[dict[str, str]]:
    """A round can change a path of another component only inside its test module.

    `texts` gives a reader of the base text and a reader of the head text of a
    path. A path that the tag does not accept is a `check_tags` violation, not
    one of these.
    """
    violations = []
    for path in paths:
        listed = tag_of(tags, path)
        if len(listed) != 1 or not isinstance(listed[0], str):
            continue
        home = target.classify(path)
        if home in (None, listed[0]) or target.is_test(path):
            continue
        if target.accepts(path, listed[0]) and not only_tests(
            path, *texts(path), added, removed, target
        ):
            violations.append(
                {"check": "scope", "category": "support-outside-tests", "path": path}
            )
    return violations


def check_tags(
    paths: Iterable[str], tags: dict[str, Any], target: Target = DOTFILES
) -> list[dict[str, str]]:
    """Each changed path needs exactly one tag, and the tag must match its path class."""
    violations = []
    for path in paths:
        listed = tag_of(tags, path)
        if not listed:
            violations.append({"check": "tag", "category": "tag-missing", "path": path})
        elif len(listed) > 1:
            violations.append(
                {"check": "tag", "category": "tag-multiple", "path": path}
            )
        elif listed[0] not in target.components:
            violations.append({"check": "tag", "category": "tag-unknown", "path": path})
        elif not target.accepts(path, listed[0]):
            violations.append(
                {"check": "tag", "category": "tag-mismatch", "path": path}
            )
    return violations


# --- leakage ---------------------------------------------------------------

_WORD = re.compile(r"[^\W_]+")
_IDENT = re.compile(r"\w+")
# A leading slash command; its arguments stay in the prompt text.
_SLASH_COMMAND = re.compile(r"^\s*/\S*")


def _tokens(text: str) -> list[str]:
    return _WORD.findall(text.casefold())


def _ngram_keys(words: list[str]) -> Iterable[str]:
    for i in range(len(words) - NGRAM + 1):
        yield " ".join(words[i : i + NGRAM])


def build_denylist(
    prompts: Iterable[str],
    projects: Iterable[str],
    own_names: Iterable[str] = (),
    schema: Iterable[str] = (),
) -> dict[str, set[str]]:
    """Denylist by category: prompt n-grams, project names, repository paths.

    `schema` holds session-database table and column names. A project name
    never matches inside one, so a project that shares a word with a table
    name does not block every query on that table.
    """
    skip = {n.lower() for n in own_names}
    deny: dict[str, set[str]] = {"prompt": set(), "project": set(), "path": set()}
    deny["schema"] = {s.casefold() for s in schema if s}
    for prompt in prompts:
        if prompt:
            deny["prompt"].update(_ngram_keys(_tokens(_SLASH_COMMAND.sub("", prompt))))
    for project in projects:
        if not project:
            continue
        base = Path(project).name.lower()
        key = " ".join(_tokens(base))
        if (
            len(base) >= MIN_PROJECT_LEN
            and key
            and base not in skip
            and key not in PROJECT_STOPWORDS
        ):
            deny["project"].add(key)
        if project.count("/") >= 2:
            deny["path"].add(project.rstrip("/").lower())
    return deny


def _line_violations(
    path: str, lineno: int, text: str, deny: dict[str, set[str]]
) -> list[dict[str, Any]]:
    """The path and project hits on one added line."""
    low = text.lower()
    schema = deny.get("schema", set())
    words = _IDENT.sub(lambda m: " " if m[0].casefold() in schema else m[0], text)
    padded = f" {' '.join(_tokens(words))} "
    hits = {
        "path": any(span in low for span in deny["path"]),
        "project": any(f" {name} " in padded for name in deny["project"]),
    }
    return [
        {"check": "leakage", "category": cat, "file": path, "line": lineno}
        for cat, hit in hits.items()
        if hit
    ]


def _prompt_violations(
    path: str, runs: list[list[tuple[str, int]]], prompts: set[str]
) -> list[dict[str, Any]]:
    """One violation per line that holds a prompt n-gram. A run is consecutive added lines."""
    found: dict[int, dict[str, Any]] = {}
    for stream in runs:
        for i in range(len(stream) - NGRAM + 1):
            if " ".join(t for t, _ in stream[i : i + NGRAM]) in prompts:
                found.setdefault(
                    stream[i][1],
                    {
                        "check": "leakage",
                        "category": "prompt",
                        "file": path,
                        "line": stream[i][1],
                    },
                )
    return list(found.values())


def ngrams(text: str) -> set[str]:
    """The n-gram keys of a text, in the form that the prompt denylist holds."""
    return set(_ngram_keys(_tokens(text)))


def check_leakage(
    added: dict[str, list[tuple[int, str]]],
    deny: dict[str, set[str]],
    held: set[str] | frozenset[str] = frozenset(),
) -> list[dict[str, Any]]:
    """Scan added lines only. A violation holds the category and file:line, never text.

    `held` holds the n-grams that the base tree already has. They cannot leak.
    """
    prompts = deny["prompt"] - held
    violations: list[dict[str, Any]] = []
    for path, lines in added.items():
        runs: list[list[tuple[str, int]]] = []
        previous = -2
        for lineno, text in lines:
            violations += _line_violations(path, lineno, text, deny)
            if lineno != previous + 1:
                runs.append([])
            runs[-1].extend((tok, lineno) for tok in _tokens(text))
            previous = lineno
        violations += _prompt_violations(path, runs, prompts)
    return violations


_HUNK = re.compile(r"@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")


def _header_path(raw: str, prefix: str) -> str | None:
    """The path that a `--- ` or `+++ ` patch header names, or None for `/dev/null`.

    Git quotes a name that holds a quote, a backslash, or a control character.
    The raw status lines hold the literal name, so decode the quoted form.
    """
    name = raw.rstrip("\t")
    if name.startswith('"'):
        try:
            name = str(ast.literal_eval(name))
        except (ValueError, SyntaxError):
            return None
    return None if name == "/dev/null" else name.removeprefix(prefix)


def parse_changed_lines(
    diff: str,
) -> tuple[dict[str, list[tuple[int, str]]], dict[str, list[tuple[int, str]]]]:
    """Added and removed lines per file of `git diff -U0`, each with its line number.

    An added line has its new-file number, and a removed line has its old-file number.
    A `+++ ` or `--- ` line is a file header only outside a hunk. Hunk line
    counts from the `@@` header decide where the hunk ends.
    """
    added: dict[str, list[tuple[int, str]]] = {}
    removed: dict[str, list[tuple[int, str]]] = {}
    path: str | None = None
    old_path: str | None = None
    lineno = old_lineno = old_left = new_left = 0
    for line in diff.split("\n"):
        if old_left > 0 or new_left > 0:
            if line.startswith("+"):
                new_left -= 1
                if path:
                    added.setdefault(path, []).append((lineno, line[1:]))
                lineno += 1
            elif line.startswith("-"):
                old_left -= 1
                if old_path:
                    removed.setdefault(old_path, []).append((old_lineno, line[1:]))
                old_lineno += 1
            elif line.startswith(" "):
                old_left -= 1
                new_left -= 1
                lineno += 1
                old_lineno += 1
            continue
        if line.startswith("diff --git "):
            path = old_path = None
        elif line.startswith("--- "):
            old_path = _header_path(line[4:], "a/")
        elif line.startswith("+++ "):
            path = _header_path(line[4:], "b/")
        else:
            match = _HUNK.match(line)
            if match:
                old_lineno = int(match.group(1))
                old_left = int(match.group(2) or 1)
                lineno = int(match.group(3))
                new_left = int(match.group(4) or 1)
    return added, removed


def parse_added_lines(diff: str) -> dict[str, list[tuple[int, str]]]:
    """Added lines per file from `git diff -U0`, with new-file line numbers."""
    return parse_changed_lines(diff)[0]
