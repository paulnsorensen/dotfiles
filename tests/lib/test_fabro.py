"""Run the command stages from the deployed DOT against a real Git fixture."""

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from typing import cast, override

WORKFLOWS = Path(os.environ["FABRO_HOME"]) / "workflows"
AUDIT = "sliced-bread-audit"
TRIAGE = "triage-sweep"


def branch(name: str, index: int, **output: object) -> dict[str, object]:
    return {
        "id": "review",
        "item_label": name,
        "index": index,
        "status": "succeeded",
        "context_updates": {"output.review": output},
    }


class Workflows(unittest.TestCase):
    repo: Path = Path()

    @override
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.repo = Path(tmp.name)
        for name, code in [("one", "from two import price"), ("two", "price = 0")]:
            path = self.repo / "src" / name / "api.py"
            path.parent.mkdir(parents=True)
            _ = path.write_text(code + "\n")
        (self.repo / "src/link.py").symlink_to("../outside.py")
        _ = (self.repo / "outside.py").write_text("outside scope")
        self.git("init", "-q")
        self.git("add", ".")
        self.git("commit", "-qm", "fixture")

    def git(self, *args: str) -> None:
        _ = subprocess.run(
            ["git", "-c", "user.name=t", "-c", "user.email=t@t", *args],
            cwd=self.repo,
            check=True,
        )

    def stage(
        self, workflow: str, stage: str, results: object = None, **inputs: str
    ) -> str:
        graph = (WORKFLOWS / workflow / "workflow.fabro").read_text()
        body = graph.split(f"    {stage} [", 1)[1]
        script = cast(str, json.loads(body.split("script=", 1)[1].splitlines()[0]))
        for key, value in inputs.items():
            script = script.replace("{{ inputs." + key + " }}", repr(value))
        path = self.repo / "command.py"
        _ = path.write_text(script)
        result = subprocess.run(
            [sys.executable, str(path)],
            cwd=self.repo,
            text=True,
            capture_output=True,
            check=False,
            input=json.dumps(results),
            env={**os.environ, "PATH": f"{self.repo}:{os.environ['PATH']}"},
        )
        if result.returncode:
            raise ValueError(result.stderr)
        return result.stdout

    def test_audit_reviews_two_slices_and_imports_and_checks_exact_lines(self) -> None:
        tasks = cast(
            list[dict[str, object]],
            json.loads(self.stage(AUDIT, "gather", scope="src"))["context_updates"][
                "work"
            ],
        )
        self.assertEqual(
            [task["name"] for task in tasks], ["one", "two", "cross-slice"]
        )
        self.assertNotIn("outside", str(tasks))
        self.assertIn("from two import price", str(tasks[-1]))
        finding = {
            "file": "src/one/api.py",
            "line": 1,
            "quote": "from two import price",
            "severity": "high",
            "dimension": "crust-integrity",
            "claim": "Bypass",
            "impact": "Coupling",
            "recommendation": "Use API",
        }
        results = [
            branch("one", 0, findings=[finding]),
            branch("two", 1, findings=[]),
            branch("cross-slice", 2, findings=[finding]),
        ]
        report = cast(
            dict[str, list[object]],
            json.loads(self.stage(AUDIT, "report", results, scope="src")),
        )
        self.assertEqual(len(report["findings"]), 1)
        finding["quote"] = "not in HEAD"
        with self.assertRaisesRegex(ValueError, "citation"):
            _ = self.stage(AUDIT, "report", results, scope="src")

    def test_audit_fails_on_missing_work_or_unsafe_scope(self) -> None:
        with self.assertRaisesRegex(ValueError, "coverage"):
            _ = self.stage(AUDIT, "report", [], scope="src")
        for scope in ["../", "/tmp", ":(glob)*", "missing"]:
            with self.subTest(scope=scope), self.assertRaisesRegex(ValueError, "scope"):
                _ = self.stage(AUDIT, "gather", scope=scope)

    def test_audit_rejects_oversized_source_packets(self) -> None:
        _ = (self.repo / "src/one/api.py").write_text("x" * 61440)
        self.git("commit", "-qam", "large")
        with self.assertRaisesRegex(ValueError, "60 KiB"):
            _ = self.stage(AUDIT, "gather", scope="src")

    def test_triage_batches_each_kind_and_never_recommends_an_unverified_close(
        self,
    ) -> None:
        gh = self.repo / "gh"
        _ = gh.write_text("""#!/usr/bin/env python3
import json, sys
kind = sys.argv[1]
assert sys.argv[2:4] == ['list', '--repo']
assert sys.argv[4] == 'org/repo' and '--state' in sys.argv and 'open' in sys.argv
nums = range(1, 6) if kind == 'issue' else [6]
print(json.dumps([dict(number=n, title='Bug', body='See src/two/api.py', files=[]) for n in nums]))
""")
        gh.chmod(0o755)
        raw = self.stage(TRIAGE, "gather", scope="both", repo="org/repo", limit="5")
        work = cast(list[dict[str, object]], json.loads(raw)["context_updates"]["work"])
        self.assertEqual(
            [w["name"] for w in work], ["issue 1 2 3 4", "issue 5", "pr 6"]
        )
        self.assertIn("price = 0", raw)
        row = {
            "number": 6,
            "route": "fix-now",
            "reason": "Zero amount",
            "file": "src/two/api.py",
            "line": 1,
            "quote": "price = 0",
        }
        results = [branch("pr 6", 0, items=[row])]
        self.assertEqual(
            json.loads(self.stage(TRIAGE, "report", results))["items"][0]["route"],
            "fix-now",
        )
        for change in [{"route": "close"}, {"quote": "fake"}]:
            results = [branch("pr 6", 0, items=[{**row, **change}])]
            report = cast(
                dict[str, list[dict[str, str]]],
                json.loads(self.stage(TRIAGE, "report", results)),
            )
            self.assertEqual(report["items"][0]["route"], "needs-human")
            if "quote" in change:
                self.assertEqual(report["items"][0]["quote"], "")
        for broken in [
            branch("pr 6", 0, items=[]),
            branch("pr 6", 0, items=[row, row]),
            {"status": "failed"},
        ]:
            with self.assertRaisesRegex(ValueError, "coverage"):
                _ = self.stage(TRIAGE, "report", [broken])
        self.assertEqual(json.loads(self.stage(TRIAGE, "report", []))["items"], [])

    def test_bad_triage_inputs_stop_before_gh(self) -> None:
        with self.assertRaisesRegex(ValueError, "repo"):
            _ = self.stage(TRIAGE, "gather", repo="--help", scope="both", limit="30")
        with self.assertRaisesRegex(ValueError, "limit"):
            _ = self.stage(TRIAGE, "gather", repo="org/repo", scope="both", limit="201")


if __name__ == "__main__":
    _ = unittest.main()
