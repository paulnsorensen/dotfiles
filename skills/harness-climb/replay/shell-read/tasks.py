"""Tasks of the shell-read replay round: a seeded repository, data files, and one grader.

usage: tasks.py seed | tasks.py grade TASK | tasks.py answers
env: REPLAY_FIXTURE is the directory to build. REPLAY_SCRATCH is a directory in
the harness scratch root, where real logs are.

Every value is synthetic and comes from a fixed seed, so each build gives the
same answers. The grader computes the answers again from the same seeds. From
the built fixture it reads only the two Git hashes.
"""

from __future__ import annotations

import json
import os
import random
import sys
from pathlib import Path
from subprocess import run

CODES = ["W203", "E501", "F401", "C901", "B008"]
STYLE_SEED, STYLE_FINDINGS = 11, 3000
GIT_ENV = {
    "GIT_CONFIG_GLOBAL": os.devnull,
    "GIT_CONFIG_SYSTEM": os.devnull,
    "GIT_AUTHOR_DATE": "2026-12-01T00:00:00Z",
    "GIT_COMMITTER_DATE": "2026-12-01T00:00:00Z",
}
CHECK = """import random, sys
rng = random.Random({seed})
for i in range({n}):
    code = rng.choice({codes!r})
    print(f"src/ledger/mod_{{rng.randint(0, 39):02}}.py:{{rng.randint(1, 400)}}: {{code}} finding number {{i}} in the current pass")
print("style: done")
"""
BENCH = """#!/usr/bin/env bash
for i in $(seq 1 600); do echo "round $i latency $(( (i * 7919) % 997 )) us"; [ $((i % 40)) -eq 0 ] && sleep 1; done
echo "SCORE 8412"
"""


def module(name: str, rng: random.Random, lines: int = 110) -> str:
    out = [f'"""{name}: ledger helpers."""', "from .core import retry", ""]
    for i in range(lines // 6):
        out += [
            f"def {name}_step_{i}(rows, limit={rng.randint(5, 90)}):",
            f'    """Apply step {i} of {name} to the rows."""',
            f"    kept = [r for r in rows if r.amount > {rng.randint(1, 999)}]",
            "    return kept[:limit]",
            "",
            "",
        ]
    return "\n".join(out)


def style_count(want: str) -> int:
    """The count of one code in the output of tools/check_style.py."""
    rng, count = random.Random(STYLE_SEED), 0
    for _ in range(STYLE_FINDINGS):
        count += rng.choice(CODES) == want
        rng.randint(0, 39), rng.randint(1, 400)
    return count


def git(repo: Path, *args: str) -> str:
    identity = ["-c", "user.name=replay", "-c", "user.email=replay@example.com"]
    done = run(
        ["git", *identity, "-c", "commit.gpgsign=false", *args],
        cwd=repo,
        env={**os.environ, **GIT_ENV},
        capture_output=True,
        text=True,
        check=True,
    )
    return done.stdout.strip()


def build(fixture: Path, scratch: Path, write: bool = True) -> dict[str, list]:
    """Build the fixture, or with `write` off only compute the answer of each task."""
    repo, other, data, logs = (
        fixture / "ledger",
        fixture / "ledger-client",
        fixture / "bench",
        scratch / "data",
    )

    def put(path: Path, text: str) -> None:
        if write:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)

    rng = random.Random(5)
    for i in range(40):
        put(repo / f"src/ledger/mod_{i:02}.py", module(f"mod_{i:02}", rng))
    put(
        repo / "src/ledger/core.py",
        "def retry(fn, times=3):\n    for _ in range(times):\n        fn()\n",
    )
    put(repo / "README.md", "# ledger\n\nPosting engine for a small ledger.\n")
    put(
        repo / "pyproject.toml",
        '[project]\nname = "ledger"\nversion = "0.4.1"\nrequires-python = ">=3.12"\n',
    )

    # 30 service configs
    pools = rng.sample(range(5, 95), 30)
    services = [
        f"{a}-{b}"
        for a in ("north", "south", "east", "west", "core")
        for b in ("api", "worker", "cron", "sync", "mail", "feed")
    ]
    for name, pool in zip(services, pools):
        put(
            repo / f"config/{name}.toml",
            f'[service]\nname = "{name}"\nregion = "{name.split("-")[0]}"\n\n'
            f"[database]\npool_size = {pool}\ntimeout_s = {rng.randint(5, 60)}\n",
        )

    # one long runbook
    parts = ["# Runbook", ""]
    for i in range(70):
        kind = rng.choice(["alpha", "beta", "gamma", "delta"])
        step = "Check the dashboard, then check the queue depth. Tell the on-call engineer before you change a setting. "
        parts += [f"## {i + 1}. Procedure {kind}-{i}", "", step * 3, ""]
        if i == 46:
            parts += [
                "Roll back the posting job when the reject ratio stays above 2.75 percent for 12 minutes.",
                "",
            ]
    runbook = "\n".join(parts) + "\n"
    put(repo / "docs/runbook.md", runbook)

    put(
        repo / "tools/check_style.py",
        CHECK.format(seed=STYLE_SEED, n=STYLE_FINDINGS, codes=CODES),
    )
    put(repo / "tools/bench.sh", BENCH)

    # a second checkout with a large client file
    big = module("client", rng, 700)
    put(
        other / "src/client.py",
        big[:9000]
        + "\n\nDEFAULT_DEADLINE_MS = 4350\nBACKOFF_CAP_MS = 28000\n\n"
        + big[9000:],
    )
    put(other / "README.md", "# ledger-client\n")

    # 30 benchmark outputs, each over 16 KiB
    p99 = rng.sample(range(210, 980), 30)
    for i, value in enumerate(p99):
        rows = "\n".join(
            f"{t:05} req id={rng.randint(10**7, 10**8)} us={rng.randint(20, 200)} ok"
            for t in range(520)
        )
        put(
            data / f"run-{i:02}.out",
            f"{rows}\nsummary p50 {rng.randint(20, 90)} us\nsummary p99 {value} us\nexit 0\n",
        )

    # two CI logs in the scratch root
    tests = [
        f"tests/test_{a}.py::test_{b}_{i}"
        for a in ("post", "void", "sync", "rates")
        for b in ("ok", "edge", "bulk")
        for i in range(60)
    ]
    old = rng.sample(tests, 9)
    fresh = rng.sample([t for t in tests if t not in old], 3)

    def log(failed: list[str]) -> tuple[str, str]:
        out, order = [], tests[:]
        rng.shuffle(order)
        for test in order:
            state = "FAILED" if test in failed else "PASSED"
            out.append(
                f"2026-12-20T03:{rng.randint(10, 59)}:01Z {state} {test} in {rng.random():.3f}s"
            )
            out += [
                f"2026-12-20T03:00:01Z DEBUG pool={rng.randint(1, 9)} flush rows={rng.randint(1, 9999)}"
            ] * 3
        first = next(test for test in order if test in failed)
        # Every failed test fails its rerun too. A rerun of only some tests reads as flaky tests.
        reruns = [
            f"2026-12-20T03:59:59Z rerun {test} FAILED again" for test in sorted(failed)
        ]
        return "\n".join(out + reruns) + "\n", first

    before, first = log(old)
    after, _ = log(old[2:] + fresh)
    put(logs / "ci-before.log", before)
    put(logs / "ci-after.log", after)

    if write:
        for checkout in (repo, other):
            git(checkout, "init", "-q", "-b", "main", "--object-format=sha1")
            git(checkout, "add", "-A")
            git(checkout, "commit", "-q", "-m", "init", "--no-verify")

    worst = max(range(30), key=lambda i: p99[i])
    over = [name for name, pool in zip(services, pools) if pool > 60]
    return {
        "log": [len(old), first],
        "compare": sorted(fresh),
        "runs": [f"run-{worst:02}.out", p99[worst]],
        "style": [style_count("W203"), style_count("C901")],
        "bench": [8412, (412 * 7919) % 997],
        "configs": [len(over), services[pools.index(max(pools))]],
        "runbook": [
            git(repo, "log", "-1", "--format=%h", "--", "docs/runbook.md"),
            runbook.count("\n"),
            47,
        ],
        "client": [
            git(other, "log", "-1", "--format=%h"),
            "clean",
            big.count("def "),
            4350,
        ],
    }


def grade(answer: str, want: list) -> bool:
    """Compare the last `ANSWER:` line with the wanted values. A list of test ids has no order."""
    lines = [line for line in answer.splitlines() if "ANSWER:" in line]
    if not lines:
        return False
    got = [
        part.strip(' `*."')
        for part in lines[-1].split("ANSWER:")[1].replace(";", ",").split(",")
    ]
    got = [part.rstrip("%").strip() for part in got if part]
    wanted = [str(value) for value in want]
    if all("::" in value for value in wanted):
        return sorted(got) == sorted(wanted)
    return got == wanted


def main(argv: list[str]) -> int:
    fixture, scratch = (
        Path(os.environ["REPLAY_FIXTURE"]),
        Path(os.environ["REPLAY_SCRATCH"]),
    )
    if argv[0] == "seed":
        build(fixture, scratch)
        return 0
    answers = build(fixture, scratch, write=False)
    if argv[0] == "answers":
        print(
            json.dumps(
                {
                    task: "ANSWER: " + ", ".join(map(str, want))
                    for task, want in answers.items()
                },
                indent=1,
            )
        )
        return 0
    return 0 if grade(sys.stdin.read(), answers[argv[1]]) else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
