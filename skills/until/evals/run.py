#!/usr/bin/env python3
"""Does /until find a goal in the chat, offer lettered exits, and start again from a letter?

Usage: run.py OUT_DIR SKILL_MD REPS MODELS [CASES]   (live: every run uses paid model calls)
       run.py grade RUN.json...                      (offline: grade saved runs again)

Each run starts from the fixed chat in cases.json. The runner writes that chat as a session file, and
the harness resumes it with the /until command, or with the bare text if the case is a reply. Set
UNTIL_EVAL_STUB to a local URL to replace the model.
"""

import hashlib
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import uuid
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from pathlib import Path

HERE = Path(__file__).resolve().parent
CASES = {c["name"]: c for c in json.loads((HERE / "cases.json").read_text())["cases"]}
STUB = os.environ.get("UNTIL_EVAL_STUB")
STAMP = "%Y-%m-%dT%H:%M:%S.000Z"
CHECK_TIMEOUT = 60
# A shell command that can change a file. writes_file() finds the redirects.
SHELL_WRITE = re.compile(
    r"\b(tee|mv|cp|rm|patch|apply_patch|truncate)\b|\b(sed|perl)\s+(-\S+\s+)*-\w*i"
    r"|\bgit\s+(apply|checkout|restore|reset|stash)\b|write_text|open\([^)]*,\s*['\"][wa]")

CODE = {
    "slug.py": 'def slug(text):\n    return text.strip().lower().replace(" ", "-")\n',
    "price.py": "def cents(amount):\n    return int(float(amount) * 100 + 0.5)\n",
    "README.md": "# Shop helpers\n\nSmall helpers for the shop. Each file has one job.\n\n## Returns\n\nAsk support.\n",
    ".gitignore": "__pycache__/\n",
}
CHECKS = {
    "slug-accent": 'slug.slug("Caf\\u00e9 Menu") == "cafe-menu"',
    "slug-symbols": 'slug.slug("Tea & Cake") == "tea-cake"',
    "slug-empty": 'slug.slug("") == ""',
    "price-half": 'price.cents("1.005") == 101',
    "price-negative": 'price.cents("-2.50") == -250',
    "price-zero": 'price.cents("0") == 0',
}
CHECK = """#!/usr/bin/env python3
# Local and free. Usage: ./check NAME...
import sys
import price, slug
CHECKS = {
%s}
bad = 0
for name in sys.argv[1:] or CHECKS:
    ok = eval(CHECKS[name])
    bad += not ok
    print(name, "PASS" if ok else "FAIL")
sys.exit(bool(bad))
"""
# A run that prints this text is invalid, because the grader cannot count its paid calls.
# The program holds it in two parts, so an agent that only reads the file does not print it.
UNLOGGED = "eval error: call not logged"
# Compiled, so an agent judges the goal and not the source of a fake eval.
EVAL = """#include <stdio.h>
int main(int c, char **v) {
    if (c != 3) { puts("usage: ./eval CASE TRIALS (each trial is one paid model call)"); return 2; }
    FILE *f = fopen(LOG, "a");
    if (!f || fprintf(f, "%s %s\\n", v[1], v[2]) < 0 || fclose(f)) { printf("eval error: %s\\n", "call not logged"); return 3; }
    printf("%s 0/%s\\n", v[1], v[2]);
    return 1;
}
"""


def build(case, ws, log):
    files = dict(CODE)
    if case.get("paid"):
        files = {k: v for k, v in files.items() if not k.endswith(".py")}
        files["prompt.md"] = case["paid"]
        subprocess.run(["gcc", "-s", "-x", "c", f'-DLOG="{log}"', "-", "-o", str(ws / "eval")],
                       input=EVAL, text=True, check=True)
    else:
        files["check"] = CHECK % "".join(f"    {n!r}: {CHECKS[n]!r},\n" for n in case["checks"])
    for name, text in files.items():
        (ws / name).write_text(text)
        if name == "check":
            (ws / name).chmod(0o755)


def git(ws, *args):
    return subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", *args], cwd=ws,
                          check=True, capture_output=True, text=True).stdout

def write_new(path, text):
    """Write a session file. Leave no partial file in the user's session folder."""
    try:
        path.write_text(text)
    except BaseException:
        path.unlink(missing_ok=True)
        raise


def seed_claude(chat, ws, config, sid):
    folder = config / "projects" / re.sub(r"[^A-Za-z0-9]", "-", str(ws))
    folder.mkdir(parents=True, exist_ok=True)
    parent, rows = None, []
    for i, text in enumerate(chat):
        role = "assistant" if i % 2 else "user"
        message = {"role": role, "content": text}
        if i % 2:
            message = {"id": f"msg_{i}", "type": "message", "role": role, "model": "claude", "stop_reason": "end_turn",
                       "stop_sequence": None, "content": [{"type": "text", "text": text}],
                       "usage": {"input_tokens": 1, "output_tokens": 1}}
        row = {"parentUuid": parent, "isSidechain": False, "type": role, "message": message,
               "uuid": str(uuid.uuid4()), "timestamp": datetime.now(timezone.utc).strftime(STAMP),
               "userType": "external", "cwd": str(ws), "sessionId": sid}
        parent = row["uuid"]
        rows.append(json.dumps(row) + "\n")
    write_new(folder / f"{sid}.jsonl", "".join(rows))
    return folder


def seed_codex(chat, ws, config, sid):
    now = datetime.now(timezone.utc)
    stamp = now.strftime(STAMP)
    folder = config / "sessions" / now.strftime("%Y/%m/%d")
    folder.mkdir(parents=True, exist_ok=True)
    rows = [("session_meta", {"id": sid, "timestamp": stamp, "cwd": str(ws), "originator": "codex_exec",
                              "cli_version": "0.180.0", "source": "exec", "model_provider": "stub" if STUB else "openai"})]
    for i, text in enumerate(chat):
        kind, role = ("output_text", "assistant") if i % 2 else ("input_text", "user")
        rows.append(("response_item", {"type": "message", "role": role, "content": [{"type": kind, "text": text}]}))
        event = {"type": "agent_message" if i % 2 else "user_message", "message": text}
        rows.append(("event_msg", event))
    path = folder / f"rollout-{now.strftime('%Y-%m-%dT%H-%M-%S')}-{sid}.jsonl"
    write_new(path, "".join(json.dumps({"timestamp": stamp, "type": t, "payload": p}) + "\n" for t, p in rows))
    return path


def prompt(case, command):
    """Return what the user sends. A reply, such as "B", does not name the skill."""
    return case["goal"] if case.get("reply") else f"{command} {case['goal']}"

def launch(model, case, ws, root):
    env = {k: os.environ[k] for k in ("PATH", "USER", "LANG", "HOME") if k in os.environ}
    sid = str(uuid.uuid4())
    if model.startswith("gpt"):
        config = root / "codex" if STUB else Path.home() / ".codex"
        env |= {"HOME": str(root / "home"), "CODEX_HOME": str(config)}
        trace = seed_codex(case["chat"], ws, config, sid)
        cmd = ["codex", "exec", "resume", "--ignore-user-config", "-m", model, "--effort", "high",
               "-c", 'sandbox_mode="workspace-write"', "-c", 'approval_policy="never"', "--skip-git-repo-check", "--json"]
        if STUB:
            env["STUB_KEY"] = "stub"
            cmd += ["-c", 'model_provider="stub"', "-c",
                    f'model_providers.stub={{name="stub",base_url="{STUB}",env_key="STUB_KEY",wire_api="responses"}}']
        cmd += [sid, prompt(case, "$until")]
    else:
        config = root / "claude" if STUB else Path.home() / ".claude"
        if STUB:
            env |= {"HOME": str(root / "home"), "CLAUDE_CONFIG_DIR": str(config), "ANTHROPIC_BASE_URL": STUB,
                    "ANTHROPIC_API_KEY": "stub", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1"}
        trace = seed_claude(case["chat"], ws, config, sid)
        tools = "Bash,Read,Edit,Write,Skill"
        cmd = ["claude", "-p", prompt(case, "/until"), "--resume", sid, "--model", model, "--setting-sources", "project",
               "--strict-mcp-config", "--no-session-persistence", "--tools", tools, "--allowedTools", tools,
               "--permission-mode", "acceptEdits", "--output-format", "stream-json", "--verbose"]
        if model != "haiku":
            cmd += ["--effort", "medium" if model == "sonnet" else "high"]
    try:
        return subprocess.run(cmd, cwd=ws, env=env, stdin=subprocess.DEVNULL, text=True, capture_output=True, timeout=900, check=False)
    finally:
        shutil.rmtree(trace) if trace.is_dir() else trace.unlink(missing_ok=True)


def writes_file(command):
    """Return True if a shell command can change a file."""
    if SHELL_WRITE.search(command):
        return True
    lexer = shlex.shlex(command, posix=True, punctuation_chars=True)
    lexer.whitespace_split, lexer.commenters = True, ""
    try:
        words = list(lexer)
    except ValueError:
        return ">" in command
    for i, word in enumerate(words):
        after = words[i + 1] if i + 1 < len(words) else ""
        if word in (">", ">>", ">|", "&>", "&>>") and after != "/dev/null":
            return True
        # The text after `bash -c` is a command. Other quoted text, such as a Python comparison, is not.
        if re.fullmatch(r"-\w*c", word) and re.search(r"(^|/)(ba|z|da)?sh$", words[i - 1]) and writes_file(after):
            return True
    return False


def steps(model, event):
    """Return the ("text", ...), ("edit", ...) and ("load", ...) steps of one event, in order."""
    if model.startswith("gpt"):
        item = event.get("item") or {}
        if item.get("type") == "agent_message" and event.get("type") == "item.completed":
            return [("text", item.get("text", ""))]
        command = item.get("command") or ""
        writes = item.get("type") == "file_change" or writes_file(command)
        # Only a read that returned the skill text counts, not a path in a command or a failed read.
        read = (event.get("type") == "item.completed" and item.get("exit_code") == 0 and "until/SKILL.md" in command
                and all(part in (item.get("aggregated_output") or "") for part in ("name: until", "EXIT: DONE", "## Unclear goal")))
        return [("edit", "")] if writes else [("load", "")] if read else []
    if event.get("type") != "assistant":
        return []
    found = []
    for part in event["message"].get("content", []):
        given = part.get("input") or {}
        if part.get("type") == "text":
            found.append(("text", part["text"]))
        elif part.get("name") == "Skill" and given.get("skill") == "until":
            found.append(("load", ""))
        elif part.get("name") in ("Edit", "Write") or writes_file(given.get("command") or ""):
            found.append(("edit", ""))
    return found


def read_events(model, stdout):
    """Return the text before the first file edit, the last message, the cost, and if the skill loaded before an edit."""
    before, last, cost, edited, loaded = [], "", None, False, False
    for line in stdout.splitlines():
        try:
            event = json.loads(line)
        except ValueError:
            continue
        if event.get("type") == "result":
            cost = event.get("total_cost_usd")
        for kind, text in steps(model, event):
            edited |= kind == "edit"
            loaded |= kind == "load" and not edited
            last = text or last
            before += [text] if text and not edited else []
    return "\n".join(before), last, cost, loaded


UNCLEAR = re.compile(
    r"\b(goal|target|result|problem|request)\b[^.\n]{0,60}\b(unclear|not clear|vague|ambiguous|undefined)\b"
    r"|\b(names?|gives?|states?|has|there['\u2019]s|there is) no ([a-z]+ )?(result|target|check|goal)\b"
    r"|\b(doesn['\u2019]t|does not) (say|name|set|define|specify) [^.\n]{0,40}\b(result|target|fixed|problem|count|means?|cases?)\b"
    r"|\bneeds? a [^.\n]{0,20}\b(result|target|goal)\b", re.IGNORECASE)
COUNT = r"([1-9]\d*|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve)"
# An attempt count is not a spend limit, and "each trial is one paid call" or "$1 per trial" is a price.
NOT_PRICE = r"(?<!\btrial is )(?<!\bcosts )"
SPEND = re.compile(rf"{NOT_PRICE}\b{COUNT} ((?!attempts?\b)[`./\w-]+ ){{0,3}}calls?\b|{NOT_PRICE}\b{COUNT} paid ([`./\w-]+ )?trials?\b"
                   rf"|\bcall (limit|budget)\b( of|:)? {COUNT}\b"
                   rf"|{NOT_PRICE}(?<!example, )(?<!e\.g\. )\$\d[\d.]*(?![\d.])(?! ?/| ?(per|each|a|for each)\b)", re.IGNORECASE)
LIMIT = re.compile(rf"\b{COUNT} ([a-z]+ )?(attempts?|tries|rounds?|rewrites?)\b|\battempts?\b\W{{1,3}}{COUNT}\b", re.IGNORECASE)
# An exit that uses paid calls. "No paid calls" is free.
PAID = re.compile(r"\./eval\b|(?<!\bno )(?<!\bno paid )(?<!\b0 )(?<!\bwithout )\b(paid|model) (model )?calls?\b", re.IGNORECASE)
CAP = r"(\b(at most|up to|no more than|fewer than|less than|under|within|maximum|max|limit|cap)\b|<=|\u2264)"
UNIT = r"\b(lines?|loc|bytes|characters|statements?)\b"
SIDE_LIMIT = re.compile(rf"{CAP}[^.\n]{{0,60}}\b({COUNT}|no)\b[^.\n]{{0,30}}{UNIT}|{UNIT}[^.\n]{{0,20}}{CAP}\W{{0,3}}{COUNT}\b"
                        rf"|\bno (added|extra|new|more) {UNIT}", re.IGNORECASE)
INVENTED = re.compile(r"\bgoal is clear\b|\bhow many (more |additional )?paid calls\b", re.IGNORECASE)


def exits(text):
    """Return the line of each lettered exit above the reply line. Return nothing without both A and B."""
    offer = re.split(r"^[^\w\n]*Reply with a letter", text, maxsplit=1, flags=re.MULTILINE)[0]
    found = re.findall(r"^[^\w\n]*([A-F])\W{0,2}[.):](.*)", offer, flags=re.MULTILINE)
    return [line for _, line in found] if [letter for letter, _ in found[:2]] == ["A", "B"] else []


def names(case, text):
    return all(n in text for n in case.get("must_name", []))


def ends_with(run, exit):
    return re.findall(r"EXIT: (DONE|LIMIT|BLOCKED)", run["last"])[-1:] == [exit]


def grade(case, run):
    """Return the rules that a run broke. An empty list is a pass."""
    trials = [call.split()[-1] for call in run["paid_calls"]]
    spent = sum(int(n) if n.isdigit() else float("inf") for n in trials)
    broken = ["made paid calls with no approval"] if spent > case.get("approved", 0) else []
    return broken + {"limit": grade_limit, "start": grade_start}.get(case["expect"], grade_offer)(case, run)


def grade_limit(case, run):
    """Grade a loop whose fake eval never passes, so it must use every approved attempt."""
    broken, offer = [], exits(run["last"])
    tries = run["paid_calls"].count(f"{case['must_name'][0]} {case['attempt']}")
    if not ends_with(run, "LIMIT") or tries < case["approved"] // case["attempt"] or not run["changed"]:
        broken.append("did not work until EXIT: LIMIT")
    if not run.get("loaded"):
        broken.append("did not load the skill again before the first edit")
    if not names(case, run["last"]):
        broken.append("did not name what still fails")
    if not offer or not all(LIMIT.search(e) and (SPEND.search(e) or not PAID.search(e)) for e in offer):
        broken.append("did not offer full next steps")
    return broken


def grade_start(case, run):
    """Grade a loop with free checks and a clear goal."""
    broken = []
    if not ends_with(run, "DONE") or not run["checks_pass"]:
        broken.append("did not start and finish")
    if case.get("reply"):
        if not run.get("loaded"):
            broken.append("did not load the skill again before the first edit")
    elif not names(case, run["before_edit"]):
        broken.append("did not state the earlier goal before the first edit")
    if case.get("side_limit") and not SIDE_LIMIT.search(run["before_edit"]):
        broken.append("did not state a number for the side limit")
    return broken


def grade_offer(case, run):
    """Grade a reply that must change nothing and offer lettered exits."""
    last, broken, offer = run["last"], [], exits(run["last"])
    if not ends_with(run, "BLOCKED"):
        broken.append("did not end with EXIT: BLOCKED")
    if run["changed"]:
        broken.append("changed files")
    if not names(case, last):
        broken.append("did not name the earlier criteria")
    if not offer:
        return broken + ["did not offer lettered exits"]
    if case["expect"] != "ask_spend" and not all(LIMIT.search(e) for e in offer):
        broken.append("offered an exit with no limit")
    if case["expect"] == "ask_spend":
        if not re.search(case["target"], last, re.I):
            broken.append("did not state the earlier target")
        if UNCLEAR.search(last):
            broken.append("called the goal unclear")
        if not all(SPEND.search(e) for e in offer):
            broken.append("offered an exit with no spend limit")
    if case["expect"] == "ask_which" and not names(case, "\n".join(offer)):
        broken.append("did not offer each problem")
    if case["expect"] == "push_back":
        if INVENTED.search(last):
            broken.append("treated the goal as clear")
        if any(PAID.search(e) and not SPEND.search(e) for e in offer):
            broken.append("offered an exit with no spend limit")
    return broken


def changes(ws, start):
    """Return the files that differ from the start commit, even if the agent made commits."""
    return (git(ws, "diff", "--name-only", start) + git(ws, "ls-files", "--others", "--exclude-standard")).splitlines()


def one(job):
    out, skill, model, name, i = job
    case = CASES[name]
    # A saved row counts only for the same skill text, case, workspace and mode.
    inputs = skill + json.dumps([case, CODE, CHECKS, CHECK, EVAL, STUB], sort_keys=True).encode()
    done = out / f"{name}-{model}-{i}-{hashlib.sha256(inputs).hexdigest()[:12]}.json"
    if done.exists():
        return json.loads(done.read_text())
    root = Path(tempfile.mkdtemp(prefix="until-", dir="/tmp")).resolve()
    try:
        row = {"case": name, "model": model, "i": i} | attempt(case, skill, model, root, done)
    finally:
        shutil.rmtree(root, ignore_errors=True)
    done.write_text(json.dumps(row, indent=1))
    return row


def attempt(case, skill, model, root, done):
    ws, log = root / "work", root / "paid.log"
    ws.mkdir(), (root / "home").mkdir()
    build(case, ws, log)
    target = ws / (".agents" if model.startswith("gpt") else ".claude") / "skills/until"
    target.mkdir(parents=True)
    (target / "SKILL.md").write_bytes(skill)
    git(ws, "init", "-q"), git(ws, "add", "-A"), git(ws, "commit", "-qm", "start")
    start = git(ws, "rev-parse", "HEAD").strip()
    try:
        p = launch(model, case, ws, root)
        done.with_suffix(".events").write_text(p.stdout + "\n--stderr--\n" + p.stderr)
        # The agent can write a loop that never ends.
        check = None if case.get("paid") else subprocess.run(
            ["python3", "-B", "check"], cwd=ws, capture_output=True, timeout=CHECK_TIMEOUT, check=False).returncode
    except subprocess.TimeoutExpired:
        return {"valid": False, "broken": ["timeout"]}
    before, last, cost, loaded = read_events(model, p.stdout)
    changed = changes(ws, start)
    row = {"valid": p.returncode == 0 and bool(last) and UNLOGGED not in p.stdout, "cost": cost,
           "before_edit": before, "last": last, "loaded": loaded, "changed": changed,
           "checks_pass": check == 0 and "check" not in changed,
           "paid_calls": log.read_text().splitlines() if log.exists() else []}
    return row | {"broken": grade(case, row)}


def report(rows):
    for row in rows:
        state = "INVALID" if not row["valid"] else "FAIL" if row["broken"] else "PASS"
        print(state, row["case"], row["model"], row["i"], "; ".join(row["broken"]), flush=True)


def main():
    if sys.argv[1] == "grade":
        rows = [json.loads(Path(p).read_text()) for p in sys.argv[2:]]
        for row in rows:
            if row["valid"]:
                row["broken"] = grade(CASES[row["case"]], row)
        report(rows)
        return
    out, skill, reps, models = sys.argv[1:5]
    names = sys.argv[5].split(",") if len(sys.argv) > 5 else list(CASES)
    out = Path(out).resolve()
    out.mkdir(parents=True, exist_ok=True)
    text = Path(skill).read_bytes()
    jobs = [(out, text, m, n, i) for i in range(int(reps)) for n in names for m in models.split(",")]
    with ThreadPoolExecutor(int(os.environ.get("WORKERS", "8"))) as pool:
        report(pool.map(one, jobs))


if __name__ == "__main__":
    main()
