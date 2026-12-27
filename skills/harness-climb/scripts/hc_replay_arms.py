"""Replay arms: one lever changes one harness component for one headless Claude run.

Each lever here changed the behavior of Opus in a hand-run check on 2026-12-27.
The skill and hook levers need a mirror of the user layer, so they are not here.
No lever writes below the live configuration directories. Each one writes a copy
below the run directory, and the runner deletes that directory after the run.
"""

from __future__ import annotations

import json
import os
import re
import stat
from collections.abc import Mapping
from pathlib import Path
from typing import Any

from hc_core import InputError

LEVERS = ("append", "global-doc", "preamble", "agent-def")
OPS = ("add", "replace")
ARM_KEYS = {"lever", "op", "name", "text", "file"}
# A child that inherits these would join the parent session or use its settings.
STRIPPED_PREFIXES = ("CLAUDE", "ANTHROPIC")
HOOK_LOG_ENV = "CLAUDE_TOOL_REROUTE_LOG_DIR"
DOC_DIRS_ENV = "CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD"
# The keys of a live MCP entry that hold no credential. `env` and `headers` stay out.
MCP_KEYS = ("type", "command", "args", "url", "alwaysLoad")
INSTRUCTION_FILES = ("CLAUDE.md", "CLAUDE.local.md", "AGENTS.md", ".claude/**")
# An appended text also changes the identity prefix of the system prompt. So
# the base arm of an append round gets these unrelated rules at a similar length.
NEUTRAL = (
    "When you write a date, use the form year, month, day.",
    "Write a number with a comma for each group of three digits in prose, but not in code.",
    "Name the unit after each quantity.",
    "If you give a duration, use seconds for a short time and hours for a long time.",
    "Spell out an abbreviation the first time that you use it.",
)


def _private_tmpdir(environ: Mapping[str, str]) -> Path | None:
    """The user's private `$TMPDIR`. The tool-reroute hook treats it as scratch too."""
    raw = environ.get("TMPDIR", "").rstrip("/")
    if not raw or not os.path.isabs(raw):
        return None
    real = os.path.realpath(raw)
    if real in ("/", "/tmp", "/private/tmp"):
        return None
    try:
        info = os.stat(real)
    except OSError:
        return None
    private = info.st_uid == os.getuid() and not info.st_mode & 0o077
    return Path(real) if stat.S_ISDIR(info.st_mode) and private else None


def scratch_roots(environ: Mapping[str, str] | None = None) -> list[Path]:
    """The harness scratch roots, as `agents/lib/tool-reroute/exempt.js` lists them."""
    environ = os.environ if environ is None else environ
    bases = ["/tmp", "/private/tmp"]
    tmpdir = environ.get("TMPDIR", "").rstrip("/")
    if tmpdir and os.path.isabs(tmpdir):
        bases.append(tmpdir)
    roots = [Path(base) / f"claude-{os.getuid()}" for base in bases]
    private = _private_tmpdir(environ)
    return roots + ([private] if private else [])


def below_scratch(path: Path, environ: Mapping[str, str] | None = None) -> bool:
    """True for a path in a scratch root.

    A session there loads no project instructions, and the tool-reroute hook
    does not block its shell reads. A trial there measures another harness.
    """
    resolved = Path(os.path.realpath(path))
    roots = [Path(os.path.realpath(root)) for root in scratch_roots(environ)]
    return any(resolved == root or root in resolved.parents for root in roots)


def child_env(environ: Mapping[str, str], hook_log: Path) -> dict[str, str]:
    """The parent environment without session variables, with a scratch hook log."""
    env = {k: v for k, v in environ.items() if not k.startswith(STRIPPED_PREFIXES)}
    env[HOOK_LOG_ENV] = str(hook_log)  # keeps replay blocks out of the field log
    env["FORCE_PROMPT_CACHING_5M"] = "1"  # cost only
    return env


def neutral_text(length: int) -> str:
    """Unrelated rules, whole sentences, at least `length` characters."""
    text = NEUTRAL[0]
    count = 1
    while len(text) < length:
        text += " " + NEUTRAL[count % len(NEUTRAL)]
        count += 1
    return text


def _arm_text(arm: dict[str, Any], round_dir: Path, files: Mapping[str, bytes]) -> str:
    """The text of an arm. A file must be one that the freeze hash covers."""
    if "file" not in arm:
        return str(arm.get("text", ""))
    root = round_dir.resolve()
    path = (round_dir / str(arm["file"])).resolve()
    if root not in path.parents or path.relative_to(root).as_posix() not in files:
        raise InputError("an arm file must be a frozen file of the round directory")
    return files[path.relative_to(root).as_posix()].decode()


def resolve_arms(
    arms: Any, round_dir: Path, files: Mapping[str, bytes]
) -> dict[str, dict[str, Any]]:
    """Check both arms and load their texts. The arms must use one lever."""
    if not isinstance(arms, dict) or set(arms) != {"base", "candidate"}:
        raise InputError("arms must hold exactly base and candidate")
    out: dict[str, dict[str, Any]] = {}
    for side, arm in arms.items():
        if not isinstance(arm, dict) or set(arm) - ARM_KEYS:
            raise InputError(f"arm {side} allows only {', '.join(sorted(ARM_KEYS))}")
        if arm.get("lever") not in LEVERS or arm.get("op", "add") not in OPS:
            raise InputError(f"arm {side} needs a lever from {', '.join(LEVERS)}")
        out[side] = {
            "lever": arm["lever"],
            "op": arm.get("op", "add"),
            "name": arm.get("name"),
            "text": _arm_text(arm, round_dir, files),
        }
    base, candidate = out["base"], out["candidate"]
    if (base["lever"], base["name"]) != (candidate["lever"], candidate["name"]):
        raise InputError("both arms must use the same lever on the same component")
    if not candidate["text"].strip():
        raise InputError("the candidate arm needs text or file")
    if candidate["lever"] == "agent-def" and not re.fullmatch(
        r"[A-Za-z0-9][\w-]*", str(candidate["name"])
    ):
        raise InputError("an agent-def arm needs the agent name")
    if base["lever"] == "append" and not base["text"]:
        base.update(text=neutral_text(len(candidate["text"])), neutral=True)
    return out


def _edit(old: str, arm: dict[str, Any]) -> str:
    """The source text after the arm. An arm without text leaves it unchanged."""
    if not arm["text"]:
        return old
    if arm["op"] == "replace":
        return arm["text"]
    return old.rstrip("\n") + "\n\n" + arm["text"] + "\n"


def _split_agent(text: str) -> tuple[str, str]:
    parts = text.split("---\n", 2)
    if len(parts) != 3 or parts[0]:
        raise InputError("the agent definition has no frontmatter")
    return parts[1], parts[2]


def _scalar(raw: str) -> Any:
    value = raw.strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
        return value[1:-1]
    if value in ("true", "false"):
        return value == "true"
    return int(value) if re.fullmatch(r"-?\d+", value) else value


def _agent_json(text: str) -> dict[str, Any]:
    """The `--agents` entry of one definition. Frontmatter lines must be `key: value`."""
    front, body = _split_agent(text)
    entry: dict[str, Any] = {}
    for line in front.splitlines():
        match = re.fullmatch(r"([A-Za-z][\w-]*):\s*(.*)", line)
        if not match:
            raise InputError("an agent frontmatter line is not `key: value`")
        key, raw = match.group(1), match.group(2).strip()
        if raw.startswith("[") and raw.endswith("]"):
            entry[key] = [_scalar(x) for x in raw[1:-1].split(",") if x.strip()]
        elif key in ("tools", "disallowedTools"):
            entry[key] = [x.strip() for x in raw.split(",") if x.strip()]
        else:
            entry[key] = _scalar(raw)
    entry.pop("name", None)
    return {**entry, "prompt": body}


def content(arm: dict[str, Any], home: Path, repo: Path) -> str:
    """The text that the arm puts in front of the model. The record holds its hash."""
    lever = arm["lever"]
    if lever == "append":
        return str(arm["text"])
    if lever == "global-doc":
        return _edit((home / ".claude" / "CLAUDE.md").read_text(), arm)
    if lever == "preamble":
        return _edit((repo / "agents" / "preamble.md").read_text(), arm)
    front, body = _split_agent(
        (home / ".claude" / "agents" / f"{arm['name']}.md").read_text()
    )
    return f"---\n{front}---\n{_edit(body, arm)}"


def snapshot(
    arms: dict[str, dict[str, Any]], mcp: list[str] | None, home: Path, repo: Path
) -> None:
    """Read each effective arm text once, and fail on a bad input before any run.

    Every trial and the record use this text, so a live edit during the round
    changes neither an arm nor its hash.
    """
    for arm in arms.values():
        arm["content"] = content(arm, home, repo)
        if arm["lever"] == "agent-def":
            _agent_json(arm["content"])
    if mcp is not None:
        _mcp_config(mcp, home)


def _apply(
    arm: dict[str, Any], run_dir: Path, home: Path
) -> tuple[list[str], dict[str, str], list[str]]:
    """The flags, variables and excluded instruction files of one arm."""
    lever, text = arm["lever"], arm["content"]
    if lever == "append":
        return ["--append-system-prompt", text], {}, []
    if lever == "global-doc":
        # The copy loads from an added directory, and the live file is excluded.
        doc_dir = run_dir / "globaldoc"
        doc_dir.mkdir()
        (doc_dir / "CLAUDE.md").write_text(text)
        live = str(home / ".claude" / "CLAUDE.md")
        return ["--add-dir", str(doc_dir)], {DOC_DIRS_ENV: "1"}, [live]
    if lever == "preamble":
        # The launcher joins the tilth preamble and this file for --system-prompt-file.
        agents_dir = run_dir / "agents"
        agents_dir.mkdir()
        (agents_dir / "preamble.md").write_text(text)
        return [], {"AGENTS_DOTFILES": str(agents_dir)}, []
    agents_file = run_dir / "agents.json"
    agents_file.write_text(json.dumps({arm["name"]: _agent_json(text)}))
    return ["--agents", str(agents_file)], {}, []


def ancestor_excludes(cwd: Path, home: Path) -> list[str]:
    """The instruction files of every directory above the trial, up to the home directory.

    The work directory is inside a checkout, and a session loads the
    instructions of each ancestor. The global document is not an ancestor file.
    """
    excludes: list[str] = []
    for ancestor in cwd.parents:
        if ancestor in (home, ancestor.parent):
            break
        excludes += [str(ancestor / name) for name in INSTRUCTION_FILES]
    return excludes


def _mcp_config(names: list[str], home: Path) -> dict[str, Any]:
    live = json.loads((home / ".claude.json").read_text()).get("mcpServers", {})
    missing = [name for name in names if name not in live]
    if missing:
        raise InputError(f"no live MCP server: {', '.join(missing)}")
    servers = {n: {k: live[n][k] for k in MCP_KEYS if k in live[n]} for n in names}
    return {"mcpServers": servers}


def launch(
    launcher: Path,
    prompt: str,
    spec: dict[str, Any],
    arm: dict[str, Any],
    run_dir: Path,
    cwd: Path,
    home: Path,
) -> tuple[list[str], dict[str, str]]:
    """The argv and the environment of one trial. Both arms differ only in `arm`."""
    extra, variables, excluded = _apply(arm, run_dir, home)
    settings = {
        "disableClaudeAiConnectors": True,  # T3 launch parity
        "claudeMdExcludes": ancestor_excludes(cwd, home) + excluded,
    }
    settings_file = run_dir / "settings.json"
    settings_file.write_text(json.dumps(settings))
    argv = [str(launcher), "-p", prompt, "--model", spec["model"]]
    argv += ["--effort", spec["effort"], "--output-format", "stream-json", "--verbose"]
    argv += ["--permission-mode", "auto", "--settings", str(settings_file)]
    argv += ["--no-session-persistence"]
    argv += ["--max-budget-usd", str(spec["per_run_budget_usd"])]
    if spec["mcp_servers"] is not None:
        mcp_file = run_dir / "mcp.json"
        mcp_file.touch(mode=0o600)
        mcp_file.write_text(json.dumps(_mcp_config(spec["mcp_servers"], home)))
        argv += ["--strict-mcp-config", "--mcp-config", str(mcp_file)]
    if spec["disallowed_tools"]:
        argv += ["--disallowedTools", *spec["disallowed_tools"]]
    env = child_env(os.environ, run_dir / "hooklog")
    return argv + extra, {**env, **variables}
