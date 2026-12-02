"""The tilth target: path policy, test warnings, deploy signal, lab at freeze, comparison stop."""

from __future__ import annotations

import json
import os
from typing import Any
from unittest import main, mock, skipUnless

from .support import (
    DAY,
    HAVE_DUCKDB,
    T0,
    RepoCase,
    call,
    cli,
    gate_json,
    hc_critic,
    hc_field_gate,
    hc_gate,
    hc_ledger,
    hc_policy,
    make_db,
)
from .test_field_gate import AFTER, side, window_rows

hc_deploy = cli.hc_field_gate.hc_deploy
hc_rust = hc_policy.hc_rust
hc_freeze = cli.hc_freeze
hc_lab = hc_freeze.hc_lab

CARGO = '[package]\nname = "tilth"\nversion = "0.0.0-experimental"\n'
SEARCH_RS = "fn search() {}\n#[test]\nfn finds() {\n    assert_eq!(search(), ());\n}\n"
# A production function, then an in-source test module that holds a byte lock.
MCP_RS = (
    "fn serve() {}\n\n#[cfg(test)]\nmod tests {\n    #[test]\n"
    "    fn byte_lock() {\n        assert_eq!(LEN, 1570);\n    }\n}\n"
)
# A production function, then an in-source test module.
RANK_RS = "fn rank() {}\n\n#[cfg(test)]\nmod tests {\n    fn ranks() {}\n}\n"
# A test module behind the first of two guards, then the same module behind the second.
# The move puts `release` behind a guard and takes `helper` out from behind one.
TWO_GUARDS = (
    "#[cfg(test)]\nmod tests {\n    fn t() {}\n}\npub fn release() {}\n"
    "#[cfg(test)]\nfn helper() {}\n"
)
MOVED_MODULE = (
    "#[cfg(test)]\npub fn release() {}\n"
    "#[cfg(test)]\nmod tests {\n    fn t() {}\n}\nfn helper() {}\n"
)
QUERY = "SELECT harness, sessionId, 1.0 AS value FROM sessions"
needs_duckdb = skipUnless(HAVE_DUCKDB, "duckdb CLI not installed")


BASE = {
    "Cargo.toml": CARGO,
    "CLAUDE.md": "# tilth\n\n## Fork law\n",
    "AGENTS.md": "instructions\n",
    "prompts/mcp.md": "instructions\n",
    "prompts/tools/search.md": "Find symbols and text.\n",
    "src/search/mod.rs": SEARCH_RS,
    "src/hook/rules.rs": "fn deny() {}\n",
    "src/hook/tests.rs": "fn corpus() {}\n",
    "src/mcp/mod.rs": MCP_RS,
    "tests/mcp_v2/test_search.py": "def test_search():\n    assert True\n",
    "benchmark/run.py": "REPS = 3\n",
}


class TilthRepoCase(RepoCase):
    """A temp repository with the tilth identity mark, on a round branch."""

    def setUp(self) -> None:
        super().setUp()
        self.commit(BASE, "base")
        self.git("checkout", "-q", "-b", "harness-climb/t1/r1")
        env = mock.patch.dict(os.environ, {hc_critic.DENYLIST_ENV: "1"})
        env.start()
        self.addCleanup(env.stop)

    def critic(
        self,
        files: dict[str, str],
        tag: str,
        target: str | None = "tilth",
        deny: dict[str, Any] | None = None,
    ) -> tuple[int, dict[str, Any]]:
        self.commit(files, "propose")
        argv = [
            "critic", "--repo", str(self.repo), "--state-dir", str(self.state),
            "--thread", "t1", "--round", "1", "--base", "main",
            "--tags", str(self.write_json("tags.json", dict.fromkeys(files, tag))),
            "--denylist", str(self.write_json("deny.json", deny or {})),
        ]  # fmt: skip
        return call(*argv, *(["--target", target] if target else []))

    def categories(self, out: dict[str, Any]) -> dict[str, str]:
        """The first category per path. Scope violations come before tag violations."""
        first: dict[str, str] = {}
        for violation in out["violations"]:
            first.setdefault(
                violation.get("path", violation["check"]), violation["category"]
            )
        return first


class PolicyTests(TilthRepoCase):
    def test_one_line_edit_of_a_tool_description_passes(self) -> None:
        rc, out = self.critic(
            {"prompts/tools/search.md": "Find symbols, text, and callers.\n"},
            "tilth-tool-desc",
        )
        self.assertEqual((rc, out["status"], out["warnings"]), (0, "pass", []), out)

    # A tool description is one line, so every edit adds the whole text again.
    DESCRIPTION = "Find symbols and text across the checkout with one batched call."
    QUOTED = "please explain: find symbols and text across the checkout with one batched call"

    def describe(self, text: str) -> None:
        self.git("checkout", "-q", "main")
        self.commit({"prompts/tools/search.md": text}, "description")
        self.git("checkout", "-q", "harness-climb/t1/r1")
        self.git("rebase", "-q", "main")

    def test_prompt_that_quotes_the_base_text_does_not_block_an_edit(self) -> None:
        self.describe(self.DESCRIPTION + "\n")
        rc, out = self.critic(
            {"prompts/tools/search.md": self.DESCRIPTION + " Batch related queries.\n"},
            "tilth-tool-desc",
            deny={"prompts": [self.QUOTED]},
        )
        self.assertEqual((rc, out["status"]), (0, "pass"), out)

    def test_prompt_text_that_the_base_lacks_is_still_leakage(self) -> None:
        self.describe("Find symbols.\n")
        rc, out = self.critic(
            {"prompts/tools/search.md": self.DESCRIPTION + "\n"},
            "tilth-tool-desc",
            deny={"prompts": [self.QUOTED]},
        )
        self.assertEqual(rc, 1)
        self.assertEqual(self.categories(out), {"leakage": "prompt"})

    def test_tool_fix_with_a_new_test_passes_without_a_warning(self) -> None:
        files = {
            "src/search/rank.rs": "fn rank() {}\n",
            "tests/mcp_v2/test_rank.py": "def test_rank():\n    assert True\n",
        }
        rc, out = self.critic(files, "tilth-search")
        self.assertEqual((rc, out["status"], out["warnings"]), (0, "pass", []), out)

    def test_refused_paths_are_rejected_with_their_category(self) -> None:
        files = {
            "benchmark/run.py": "REPS = 1\n",
            "benchmark/tests/test_run.py": "def test_run(): pass\n",
            "perf/ratchet/mcp-prefix.json": "{}\n",
            ".github/workflows/ci.yml": "on: push\n",
            "Cargo.toml": CARGO + "# bump\n",
            "build.rs": "fn main() {}\n",
            "tests/mcp_v2/test_version_identity.py": "def test_version(): pass\n",
            "CLAUDE.md": "# tilth\n\n## Fork law\n\nNone.\n",
            "scripts/verify.py": "print()\n",
            "harness-climb/gates/t1-r1.json": "{}\n",
        }
        rc, out = self.critic(files, "tilth-core")
        self.assertEqual((rc, out["status"]), (1, "fail"))
        self.assertEqual(
            {path: cat for path, cat in self.categories(out).items() if path in files},
            {
                "benchmark/run.py": "benchmark",
                "benchmark/tests/test_run.py": "benchmark",
                "perf/ratchet/mcp-prefix.json": "ratchet",
                ".github/workflows/ci.yml": "ci",
                "Cargo.toml": "version-line",
                "build.rs": "version-line",
                "tests/mcp_v2/test_version_identity.py": "version-line",
                "CLAUDE.md": "fork-law",
                "scripts/verify.py": "outside-allowlist",
                "harness-climb/gates/t1-r1.json": "outside-allowlist",
            },
        )

    def test_change_to_an_existing_test_file_is_a_warning_not_a_failure(self) -> None:
        files = {
            "src/search/rank.rs": "fn rank() {}\n",
            "tests/mcp_v2/test_search.py": "def test_search():\n    pass\n",
        }
        rc, out = self.critic(files, "tilth-search")
        self.assertEqual((rc, out["status"]), (0, "pass"), out)
        self.assertEqual(
            out["warnings"],
            [
                "test change: the diff changes the existing test tests/mcp_v2/test_search.py"
            ],
        )
        state = json.loads((self.state / "t1/rounds/r1/critic.json").read_text())
        self.assertEqual(state["warnings"], out["warnings"])

    def test_deleted_test_file_is_a_warning(self) -> None:
        self.git("rm", "-q", "tests/mcp_v2/test_search.py")
        rc, out = self.critic({"src/search/rank.rs": "fn rank() {}\n"}, "tilth-search")
        self.assertEqual(rc, 1, "the deleted path has no tag")
        tags = {
            "src/search/rank.rs": "tilth-search",
            "tests/mcp_v2/test_search.py": "tilth-search",
        }
        rc, out = call(
            "critic", "--repo", str(self.repo), "--state-dir", str(self.state),
            "--thread", "t1", "--round", "1", "--base", "main", "--target", "tilth",
            "--tags", str(self.write_json("tags.json", tags)),
            "--denylist", str(self.write_json("deny.json", {})),
        )  # fmt: skip
        self.assertEqual((rc, out["status"]), (0, "pass"), out)
        self.assertEqual(
            out["warnings"],
            [
                "test change: the diff deletes the existing test tests/mcp_v2/test_search.py"
            ],
        )

    def test_changed_in_source_test_line_is_a_warning(self) -> None:
        weaker = SEARCH_RS.replace("assert_eq!(search(), ());", "search();")
        rc, out = self.critic({"src/search/mod.rs": weaker}, "tilth-search")
        self.assertEqual((rc, out["status"]), (0, "pass"), out)
        self.assertEqual(
            out["warnings"],
            [
                "test change: the diff changes 1 existing test line(s) in src/search/mod.rs"
            ],
        )

    def test_ignore_mark_on_an_in_source_test_is_a_warning(self) -> None:
        skipped = SEARCH_RS.replace("#[test]\n", "#[test]\n#[ignore]\n")
        _rc, out = self.critic({"src/search/mod.rs": skipped}, "tilth-search")
        self.assertEqual(
            out["warnings"],
            [
                "test change: the diff changes 1 existing test line(s) in src/search/mod.rs"
            ],
        )

    def test_source_edit_outside_the_tests_gives_no_warning(self) -> None:
        rc, out = self.critic(
            {
                "src/search/mod.rs": SEARCH_RS.replace(
                    "fn search() {}", "fn search() { }"
                )
            },
            "tilth-search",
        )
        self.assertEqual((rc, out["warnings"]), (0, []), out)

    def test_hook_path_is_an_executable_change(self) -> None:
        rc, out = self.critic({"src/hook/rules.rs": "fn deny() { }\n"}, "tilth-hook")
        self.assertEqual(rc, 0, out)
        self.assertEqual(
            out["warnings"],
            [
                "executable change: src/hook/rules.rs is a hook and runs code in every later session"
            ],
        )

    def test_instruction_round_can_update_the_generated_copy_and_the_byte_lock(
        self,
    ) -> None:
        files = {
            "prompts/mcp.md": "short instructions\n",
            "AGENTS.md": "short instructions\n",
            "src/mcp/mod.rs": MCP_RS.replace("1570", "1568"),
        }
        rc, out = self.critic(files, "tilth-instructions")
        self.assertEqual((rc, out["status"]), (0, "pass"), out)
        self.assertEqual(
            out["warnings"],
            ["test change: the diff changes 1 existing test line(s) in src/mcp/mod.rs"],
        )

    def test_prompt_round_cannot_change_production_code_of_the_server_module(
        self,
    ) -> None:
        for tag, prompt in (
            ("tilth-instructions", "prompts/mcp.md"),
            ("tilth-tool-desc", "prompts/tools/search.md"),
        ):
            mixed = MCP_RS.replace("fn serve() {}", "fn serve() { init(); }")
            files = {prompt: "new text\n", "src/mcp/mod.rs": mixed.replace("1570", "9")}
            rc, out = self.critic(files, tag)
            self.assertEqual(rc, 1, tag)
            self.assertEqual(
                self.categories(out), {"src/mcp/mod.rs": "support-outside-tests"}, tag
            )
            self.git("reset", "-q", "--hard", "main")

    def test_prompt_round_can_change_an_attribute_of_the_test_module(self) -> None:
        attributed = MCP_RS.replace(
            "#[cfg(test)]\nmod tests", "#[cfg(test)]\n#[allow(dead_code)]\nmod tests"
        )
        files = {"prompts/mcp.md": "new text\n", "src/mcp/mod.rs": attributed}
        rc, out = self.critic(files, "tilth-instructions")
        self.assertEqual((rc, out["status"]), (0, "pass"), out)

    def test_prompt_round_cannot_change_the_guard_of_the_test_module(self) -> None:
        for guard in ('#[cfg(any(test, feature = "x"))]', ""):
            unguarded = MCP_RS.replace("#[cfg(test)]\n", f"{guard}\n" if guard else "")
            files = {
                "prompts/mcp.md": f"text {len(guard)}\n",
                "src/mcp/mod.rs": unguarded,
            }
            rc, out = self.critic(files, "tilth-instructions")
            self.assertEqual(rc, 1, guard)
            self.assertEqual(
                self.categories(out), {"src/mcp/mod.rs": "support-outside-tests"}, guard
            )
            self.git("reset", "-q", "--hard", "main")

    def test_in_source_test_file_takes_the_tag_of_the_round(self) -> None:
        files = {
            "src/search/rank.rs": "fn rank() {}\n",
            "src/hook/tests.rs": "fn corpus() { more(); }\n",
        }
        rc, out = self.critic(files, "tilth-search")
        self.assertEqual((rc, out["status"]), (0, "pass"), out)
        self.assertEqual(
            out["warnings"],
            ["test change: the diff changes the existing test src/hook/tests.rs"],
        )

    def test_test_module_span_and_test_only_diffs(self) -> None:
        tilth = hc_policy.TILTH
        self.assertEqual(hc_policy.test_span(MCP_RS, tilth), (4, 9))
        self.assertIsNone(hc_policy.test_span("fn serve() {}\n", tilth))
        fixture = 'const F: &str = r#"\nmod tests {\n}\n"#;\nfn serve() {}\n'
        self.assertIsNone(hc_policy.test_span(fixture, tilth), "no attribute line")
        allowed = "fn f() {}\n#[cfg(test)]\n#[allow(clippy::all)]\nmod tests {\n}\n"
        self.assertEqual(hc_policy.test_span(allowed, tilth), (3, 5))
        open_module = "#[cfg(test)]\nmod tests {\n    fn open() {}\n"
        self.assertIsNone(hc_policy.test_span(open_module, tilth), "no closing brace")
        self.assertIsNone(hc_policy.test_span("mod tests {\n    fn open() {}\n", tilth))
        commented = MCP_RS.replace("\n}\n", "\n} // end tests\nfn after() {\n}\n")
        self.assertEqual(hc_policy.test_span(commented, tilth), (4, 9))
        item = "#[cfg(test)]\n#[inline] fn prod() {}\nmod tests {\n}\n"
        self.assertIsNone(hc_policy.test_span(item, tilth), "the item takes the guard")
        only = hc_policy.only_tests
        tested = MCP_RS.replace("1570", "9")
        served = MCP_RS.replace("fn serve() {}", "fn serve() { init(); }")
        self.assertTrue(only(MCP_RS, tested, tilth))
        self.assertFalse(only(MCP_RS, served, tilth))
        self.assertFalse(only(MCP_RS, served.replace("1570", "9"), tilth))
        self.assertFalse(only(MCP_RS, MCP_RS, tilth), "no change")
        self.assertFalse(only(None, tested, tilth), "a new file")
        self.assertFalse(only(MCP_RS, None, tilth), "a deleted file")
        self.assertFalse(only(MCP_RS, tested, hc_policy.DOTFILES))
        unguarded = tested.replace("#[cfg(test)]\n", "")
        self.assertFalse(only(MCP_RS, unguarded, tilth), "the guard is production")
        # A boundary that moves over production code changes the text outside.
        before = MCP_RS + "\nfn after() {\n    one();\n}\n"
        swallowed = before.replace(
            "\n}\n\nfn after() {\n    one();\n}\n",
            "\n\nfn after() {\n    one();\n}\n}\n",
        )
        self.assertIsNotNone(hc_policy.test_span(swallowed, tilth))
        self.assertFalse(only(before, swallowed, tilth))
        # A module that moves to another guard keeps the joined text outside it.
        self.assertFalse(only(TWO_GUARDS, MOVED_MODULE, tilth))
        self.assertEqual(hc_policy.test_span(TWO_GUARDS, tilth), (2, 4))
        self.assertEqual(hc_policy.test_span(MOVED_MODULE, tilth), (4, 6))
        # A change of the closing-brace line alone puts production text on it.
        injected = MCP_RS.replace("\n}\n", "\n} pub fn injected() {}\n")
        self.assertFalse(only(MCP_RS, injected, tilth))

    def on_main(self, files: dict[str, str]) -> None:
        self.git("checkout", "-q", "main")
        self.commit(files, "base")
        self.git("checkout", "-q", "harness-climb/t1/r1")
        self.git("rebase", "-q", "main")

    def test_prompt_round_cannot_stretch_the_test_module_over_production_code(
        self,
    ) -> None:
        base = MCP_RS + "\nfn after() {\n    one();\n}\n"
        self.on_main({"src/mcp/mod.rs": base})
        for closer in ("} // end tests", "    }", "} pub fn injected() {}"):
            stretched = base.replace("\n}\n\nfn after", f"\n{closer}\n\nfn after")
            files = {
                "prompts/mcp.md": f"new text {len(closer)}\n",
                "src/mcp/mod.rs": stretched.replace(
                    "    one();\n", "    one();\n    two();\n"
                ),
            }
            rc, out = self.critic(files, "tilth-instructions")
            self.assertEqual(rc, 1, closer)
            self.assertEqual(
                self.categories(out),
                {"src/mcp/mod.rs": "support-outside-tests"},
                closer,
            )
            self.git("reset", "-q", "--hard", "main")

    def test_prompt_round_cannot_put_code_on_the_closing_brace_line(self) -> None:
        files = {
            "prompts/mcp.md": "new text\n",
            "src/mcp/mod.rs": MCP_RS.replace("\n}\n", "\n} pub fn injected() {}\n"),
        }
        self.assertEqual(self.git("diff", "--stat", "main"), "")
        rc, out = self.critic(files, "tilth-instructions")
        self.assertEqual(rc, 1)
        self.assertEqual(
            self.categories(out), {"src/mcp/mod.rs": "support-outside-tests"}
        )
        changed = self.git("diff", "--numstat", "main", "--", "src/mcp/mod.rs")
        self.assertEqual(changed.split()[:2], ["1", "1"], "only the brace line changes")

    def test_prompt_round_cannot_move_the_test_module_to_another_guard(self) -> None:
        self.on_main({"src/mcp/mod.rs": TWO_GUARDS})
        files = {"prompts/mcp.md": "new text\n", "src/mcp/mod.rs": MOVED_MODULE}
        rc, out = self.critic(files, "tilth-instructions")
        self.assertEqual(rc, 1)
        self.assertEqual(
            self.categories(out), {"src/mcp/mod.rs": "support-outside-tests"}
        )

    def test_prompt_round_cannot_move_production_code_into_the_test_module(
        self,
    ) -> None:
        base = MCP_RS + "\nfn after() {\n    one();\n}\n"
        self.on_main({"src/mcp/mod.rs": base})
        swallowed = base.replace(
            "\n}\n\nfn after() {\n    one();\n}\n",
            "\n\nfn after() {\n    one();\n}\n}\n",
        )
        files = {"prompts/mcp.md": "new text\n", "src/mcp/mod.rs": swallowed}
        rc, out = self.critic(files, "tilth-instructions")
        self.assertEqual(rc, 1)
        self.assertEqual(
            self.categories(out), {"src/mcp/mod.rs": "support-outside-tests"}
        )

    def test_rust_test_module_boundary_follows_the_braces(self) -> None:
        span = hc_rust.test_module_span
        cases = {
            "an attribute with a trailing comment": (
                (
                    "#[cfg(test)]\n#[allow(clippy::unwrap_used)] // Fixtures may unwrap\n"
                    "mod tests {\n}\n"
                ),
                (2, 4),
            ),
            "a guard with a trailing comment": (
                "#[cfg(test)] // only tests\nmod tests {\n}\n",
                (2, 3),
            ),
            "an indented closing brace": (
                "#[cfg(test)]\nmod tests {\n    // tests\n    }\nfn after() {\n    one();\n}\n",
                (2, 4),
            ),
            "braces in a fixture, a string, a char, and a comment": (
                (
                    'fn f() {}\n#[cfg(test)]\nmod tests {\n    const SRC: &str = r#"\n'
                    'fn x() {\n}\n"#;\n'
                    "    fn t() { let c = '}'; let s = \"}\"; } // }\n}\nfn after() {}\n"
                ),
                (3, 9),
            ),
            "lifetimes and a block comment": (
                (
                    "#[cfg(test)]\nmod tests {\n    /* } */\n"
                    "    fn f<'a>(x: &'a str) -> &'a str { x }\n}\n"
                ),
                (2, 5),
            ),
            "a guard inside a production string": (
                'const F: &str = r#"\n#[cfg(test)]\nmod tests {\n}\n"#;\nfn serve() {}\n',
                None,
            ),
            "a guard inside a block comment": (
                "/*\n#[cfg(test)]\nmod tests {\n}\n*/\nfn serve() {}\n",
                None,
            ),
            "a guard inside another module": (
                "mod outer {\n#[cfg(test)]\nmod tests {\n}\n}\n",
                None,
            ),
            "a module in another file": ("#[cfg(test)]\nmod tests;\n", None),
            "a raw C string with a quote and a brace": (
                '#[cfg(test)]\nmod tests {\n    const C: &CStr = cr#"a"}"#;\n}\nfn after() {}\n',
                (2, 4),
            ),
            "production text after the closing brace": (
                "#[cfg(test)]\nmod tests {\n} pub fn injected() {}\n",
                None,
            ),
        }
        for name, (text, want) in cases.items():
            self.assertEqual(span(text), want, name)

    def test_changed_test_line_without_an_assert_is_a_warning(self) -> None:
        base = MCP_RS.replace(
            "        assert_eq!(LEN, 1570);\n",
            "        let expected = 1570;\n        assert_eq!(LEN, expected);\n",
        )
        self.on_main({"src/mcp/mod.rs": base})
        files = {
            "prompts/mcp.md": "new text\n",
            "src/mcp/mod.rs": base.replace("expected = 1570", "expected = 1568"),
        }
        rc, out = self.critic(files, "tilth-instructions")
        self.assertEqual((rc, out["status"]), (0, "pass"), out)
        self.assertEqual(
            out["warnings"],
            ["test change: the diff changes 1 existing test line(s) in src/mcp/mod.rs"],
        )

    def test_failed_read_of_a_support_file_is_an_error_not_a_critic_strike(
        self,
    ) -> None:
        files = {
            "prompts/mcp.md": "new text\n",
            "src/mcp/mod.rs": MCP_RS.replace("1570", "1568"),
        }
        broken = hc_critic.hc_git.GitError("git show: unreadable object")
        with mock.patch.object(hc_critic.hc_git, "file_at", side_effect=broken):
            rc, out = self.critic(files, "tilth-instructions")
        self.assertEqual((rc, out["status"]), (2, "error"), out)
        self.assertFalse((self.state / "t1/rounds/r1/critic.json").exists())

    def test_patch_header_of_a_quoted_path_matches_the_literal_name(self) -> None:
        diff = (
            'diff --git "a/src/a\\"b.rs" "b/src/a\\"b.rs"\n'
            '--- "a/src/a\\"b.rs"\n+++ "b/src/a\\"b.rs"\n'
            "@@ -3 +3 @@\n-    assert!(old);\n+    assert!(new);\n"
        )
        added, removed = hc_policy.parse_changed_lines(diff)
        self.assertEqual(added, {'src/a"b.rs': [(3, "    assert!(new);")]})
        self.assertEqual(removed, {'src/a"b.rs': [(3, "    assert!(old);")]})

    def test_tag_of_another_component_is_a_mismatch(self) -> None:
        _rc, out = self.critic({"src/search/mod.rs": "fn search() { }\n"}, "tilth-read")
        self.assertEqual(self.categories(out), {"src/search/mod.rs": "tag-mismatch"})

    def test_dotfiles_tag_is_unknown_for_the_tilth_target(self) -> None:
        _rc, out = self.critic({"prompts/mcp.md": "new\n"}, "preamble")
        self.assertEqual(self.categories(out), {"prompts/mcp.md": "tag-unknown"})

    def test_default_target_refuses_a_tilth_path(self) -> None:
        rc, out = self.critic(
            {"prompts/tools/search.md": "Find more.\n"}, "tilth-tool-desc", target=None
        )
        self.assertEqual(rc, 1)
        self.assertEqual(
            self.categories(out)["prompts/tools/search.md"], "outside-allowlist"
        )

    def test_path_classes_cover_the_model_facing_surface(self) -> None:
        cases = {
            "prompts/mcp.md": "tilth-instructions",
            "prompts/new.md": "tilth-instructions",
            "prompts/tools/search.md": "tilth-tool-desc",
            "prompts/preamble.md": "tilth-preamble",
            "src/hook/rules.rs": "tilth-hook",
            "src/read/mod.rs": "tilth-read",
            "src/mcp/tools/read.rs": "tilth-read",
            "src/search/rank.rs": "tilth-search",
            "src/mcp/tools/search_v2/continuations.rs": "tilth-search",
            "src/edit/apply.rs": "tilth-write",
            "src/mcp/tools/write.rs": "tilth-write",
            "src/mcp/tools/definitions.rs": "tilth-core",
            "src/main.rs": "tilth-core",
            "tests/mcp_v2/test_search.py": None,
            "src/hook/tests.rs": None,
            "src/search/edit_ready_tests.rs": None,
            "AGENTS.md": None,
            "benchmark/run.py": None,
        }
        for path, tag in cases.items():
            self.assertEqual(hc_policy.classify(path, hc_policy.TILTH), tag, path)


class IdentityTests(RepoCase):
    def test_cargo_package_name_marks_the_repository(self) -> None:
        _name, marked = hc_policy.TILTH.identity
        other_bin = '[package]\nname = "other"\n\n[[bin]]\nname = "tilth"\n'
        self.assertTrue(marked(CARGO))
        for text in (other_bin, "[package]\n", 'name = "tilth"\n', "[package\n"):
            self.assertFalse(marked(text), text)

    def test_tilth_policy_applies_only_to_the_tilth_repository(self) -> None:
        manifest = '[package]\nname = "other"\n\n[[bin]]\nname = "tilth"\n'
        self.commit({"prompts/tools/search.md": "Find.\n", "Cargo.toml": manifest})
        self.git("checkout", "-q", "-b", "harness-climb/t1/r1")
        self.commit({"prompts/tools/search.md": "Find more.\n"}, "propose")
        tags = {"prompts/tools/search.md": "tilth-tool-desc"}
        with mock.patch.dict(os.environ, {hc_critic.DENYLIST_ENV: "1"}):
            rc, out = call(
                "critic", "--repo", str(self.repo), "--state-dir", str(self.state),
                "--thread", "t1", "--round", "1", "--base", "main", "--target", "tilth",
                "--tags", str(self.write_json("tags.json", tags)),
                "--denylist", str(self.write_json("deny.json", {})),
            )  # fmt: skip
        self.assertEqual(rc, 1)
        self.assertEqual(
            out["violations"],
            [{"check": "target", "category": "target-mismatch", "target": "tilth"}],
        )


def tilth_gate(rnd: int = 1, component: str = "tilth-search", **over: Any) -> str:
    gate = gate_json(rnd=rnd, component=component, target="tilth", min_sessions=4)
    return json.dumps({**gate, **over})


class DeployCase(RepoCase):
    """Field gate of a tilth round against a deploy log of short build SHAs."""

    def setUp(self) -> None:
        super().setUp()
        files = {
            "Cargo.toml": CARGO,
            "src/search/mod.rs": "a\n",
            "src/search/rank.rs": RANK_RS,
            "src/edit/mod.rs": "a\n",
        }
        self.base = self.commit(files, date=T0 - 20 * DAY)
        self.merge = self.commit(
            {
                "src/search/mod.rs": "b\n",
                "harness-climb/gates/t1-r1.json": tilth_gate(),
            },
            date=T0,
        )
        self.history = self.log((T0 - 10 * DAY, self.base), (AFTER, self.merge))
        self.rows = window_rows("claude", side(10), side(5)) + window_rows(
            "codex", side(10), side(5)
        )

    def log(self, *builds: tuple[int, str]) -> str:
        return "".join(f"{epoch} {sha[:7]}\n" for epoch, sha in builds)

    def run_gate(
        self, history: str | None = None, now: float = AFTER + 9 * DAY
    ) -> dict[str, Any]:
        return hc_field_gate.field_gate(
            self.repo,
            "t1",
            1,
            self.merge,
            self.history if history is None else history,
            self.rows,
            now,
        )

    def reasons(self, out: dict[str, Any]) -> set[str]:
        self.assertEqual(out["candidate"], "inconclusive", out)
        return {v["reason"] for v in out["harnesses"].values()}

    def test_window_starts_at_the_first_build_that_contains_the_merge(self) -> None:
        got = self.run_gate()
        self.assertEqual(got["sync"], {"epoch": AFTER, "sha": self.merge})
        self.assertEqual(got["candidate"], "keep")

    def test_no_build_with_the_merge_inside_the_grace_is_not_due(self) -> None:
        got = self.run_gate(self.log((T0 - 10 * DAY, self.base)), now=T0 + DAY)
        self.assertEqual((got["status"], got["due"]), ("not-due", T0 + 2 * DAY))
        self.assertNotIn("candidate", got)

    def test_before_the_soak_ends_is_not_due(self) -> None:
        got = self.run_gate(now=AFTER + DAY)
        self.assertEqual((got["status"], got["due"]), ("not-due", AFTER + 7 * DAY))

    def test_no_build_with_the_merge_past_the_grace_is_inconclusive(self) -> None:
        for history in (self.log((T0 - 10 * DAY, self.base)), "", "garbage\n"):
            got = self.run_gate(history, now=T0 + 2 * DAY + 1)
            self.assertEqual(self.reasons(got), {"deploy-late"}, history)

    def test_first_build_after_the_grace_is_inconclusive(self) -> None:
        late = T0 + 3 * DAY
        history = self.log((T0 - 10 * DAY, self.base), (late, self.merge))
        self.assertEqual(
            self.reasons(self.run_gate(history, now=late + 9 * DAY)), {"deploy-late"}
        )

    def test_build_that_git_cannot_resolve_is_inconclusive_not_a_guess(self) -> None:
        unknown = self.log((T0 - 10 * DAY, self.base), (T0 + 3600, "abcdef0" * 2))
        got = self.run_gate(unknown + self.log((AFTER, self.merge)))
        self.assertEqual(self.reasons(got), {"deploy-unknown"})
        self.assertNotIn("sync", got)

    def test_unresolved_build_inside_the_before_window_is_inconclusive(self) -> None:
        self.commit({"docs/x.md": "y\n"}, date=T0 - DAY)
        history = self.log(
            (T0 - 10 * DAY, self.base), (T0 - 2 * DAY, "abcdef0"), (AFTER, self.merge)
        )
        self.assertEqual(self.reasons(self.run_gate(history)), {"deploy-unknown"})

    def test_log_that_starts_inside_the_before_window_is_inconclusive(self) -> None:
        history = self.log((T0 - 2 * DAY, self.base), (AFTER, self.merge))
        self.assertEqual(self.reasons(self.run_gate(history)), {"deploy-history-short"})

    def test_later_build_without_the_merge_is_deploy_regressed(self) -> None:
        history = self.history + self.log((AFTER + DAY, self.base))
        self.assertEqual(self.reasons(self.run_gate(history)), {"deploy-regressed"})

    def test_same_component_commit_in_a_later_build_is_confounded(self) -> None:
        other = self.commit({"src/search/rank.rs": "x\n"}, date=T0 + 2 * DAY)
        got = self.run_gate(self.history + self.log((AFTER + 2 * DAY, other)))
        self.assertEqual(self.reasons(got), {"confounded"})
        self.assertEqual(got["confounders"], [other])

    def test_other_component_commit_in_a_later_build_is_not_a_confounder(self) -> None:
        other = self.commit(
            {"src/edit/mod.rs": "b\n", "tests/x.rs": "t\n"}, date=T0 + 2 * DAY
        )
        got = self.run_gate(self.history + self.log((AFTER + 2 * DAY, other)))
        self.assertEqual(got["candidate"], "keep")

    def test_same_component_commit_in_the_same_build_is_confounded(self) -> None:
        pre = self.commit({"src/search/rank.rs": "x\n"}, date=T0 + 10 * DAY)
        second = self.commit(
            {
                "src/search/mod.rs": "c\n",
                "harness-climb/gates/t1-r2.json": tilth_gate(rnd=2),
            },
            date=T0 + 11 * DAY,
        )
        start = T0 + 11 * DAY + 3600
        history = self.log((T0 + 3 * DAY, self.merge), (start, second))
        got = hc_field_gate.field_gate(
            self.repo, "t1", 2, second, history, self.rows, start + 9 * DAY
        )
        self.assertEqual(self.reasons(got), {"confounded"})
        self.assertEqual(got["confounders"], [pre])

    def test_same_component_commit_inside_the_before_window_is_confounded(self) -> None:
        pre = self.commit({"src/search/rank.rs": "x\n"}, date=T0 + 10 * DAY)
        second = self.commit(
            {
                "src/search/mod.rs": "c\n",
                "harness-climb/gates/t1-r2.json": tilth_gate(rnd=2),
            },
            date=T0 + 14 * DAY,
        )
        start = T0 + 14 * DAY + 3600
        history = self.log(
            (T0 + 3 * DAY, self.merge), (T0 + 10 * DAY + 60, pre), (start, second)
        )
        got = hc_field_gate.field_gate(
            self.repo, "t1", 2, second, history, self.rows, start + 9 * DAY
        )
        self.assertEqual(self.reasons(got), {"confounded"})

    def test_cli_reads_the_tilth_log_of_the_state_directory(self) -> None:
        (self.dir / "tilth-history.log").write_text(self.history)
        (self.dir / "sync-history.log").write_text(f"{T0 + 60} {self.merge}\n")
        with mock.patch.dict(os.environ, {"DOTFILES_STATE_DIR": str(self.dir)}):
            rc, out = call(
                "field-gate", "--repo", str(self.repo), "--state-dir", str(self.state),
                "--thread", "t1", "--round", "1", "--merge", self.merge,
                "--rows", str(self.write_json("rows.json", self.rows)),
                "--now", str(AFTER + 9 * DAY),
            )  # fmt: skip
        self.assertEqual((rc, out["candidate"]), (0, "keep"), out)
        self.assertEqual(out["sync"]["epoch"], AFTER)

    def test_gate_target_must_be_a_string(self) -> None:
        with self.assertRaisesRegex(ValueError, "gate target"):
            hc_gate.normalize_gate(json.loads(tilth_gate(target=7)))

    def frozen(self, rnd: int, **over: Any) -> dict[str, Any]:
        """The field-gate result of a later gate file that holds `over`."""
        merge = self.commit(
            {f"harness-climb/gates/t1-r{rnd}.json": tilth_gate(rnd, **over)},
            date=T0 + 3600,
        )
        return hc_field_gate.field_gate(
            self.repo, "t1", rnd, merge, self.history, self.rows, AFTER + 9 * DAY
        )

    def test_frozen_gate_with_a_tag_that_the_policy_lacks_gets_a_verdict(self) -> None:
        self.assertEqual(
            self.reasons(self.frozen(2, component="tilth-renamed")),
            {"component-unknown"},
        )
        self.assertEqual(
            self.reasons(self.frozen(3, target="elsewhere")), {"target-unknown"}
        )

    def test_gate_of_an_overridden_lab_is_not_evidence(self) -> None:
        lab = {"verdict": "pass", "checks": {"check": 0}, "override": ["check"]}
        self.assertEqual(self.reasons(self.frozen(2, lab=lab)), {"lab-override"})

    def test_unresolved_build_inside_the_grace_is_not_due(self) -> None:
        unknown = self.log((T0 - 10 * DAY, self.base), (T0 + 3600, "abcdef0" * 2))
        got = self.run_gate(unknown, now=T0 + DAY)
        self.assertEqual((got["status"], got["due"]), ("not-due", T0 + 2 * DAY))
        self.assertNotIn("candidate", got)
        late = self.run_gate(unknown, now=T0 + 2 * DAY + 1)
        self.assertEqual(self.reasons(late), {"deploy-unknown"})

    def later_build(self, files: dict[str, str]) -> tuple[str, dict[str, Any]]:
        """A commit that a later build deploys inside the after window, and the gate result."""
        other = self.commit(files, date=T0 + 2 * DAY)
        return other, self.run_gate(self.history + self.log((AFTER + 2 * DAY, other)))

    def test_test_only_commit_to_the_component_is_not_a_confounder(self) -> None:
        edited = RANK_RS.replace("fn ranks() {}", "fn ranks() { more(); }")
        _other, got = self.later_build(
            {"src/search/rank.rs": edited, "src/search/rank_tests.rs": "fn t() {}\n"}
        )
        self.assertEqual(got["candidate"], "keep", got)

    def test_production_line_beside_a_test_change_is_a_confounder(self) -> None:
        edited = RANK_RS.replace("fn rank() {}", "fn rank() { fast(); }")
        other, got = self.later_build(
            {
                "src/search/rank.rs": edited.replace(
                    "fn ranks() {}", "fn ranks() { x(); }"
                )
            }
        )
        self.assertEqual(self.reasons(got), {"confounded"})
        self.assertEqual(got["confounders"], [other])

    def test_round_merged_by_a_merge_commit_owns_its_side_commits(self) -> None:
        self.git("checkout", "-q", "-b", "harness-climb/t1/r2")
        first = self.commit({"src/search/a.rs": "1\n"}, date=T0 + 10 * DAY)
        second = self.commit(
            {
                "src/search/b.rs": "2\n",
                "harness-climb/gates/t1-r2.json": tilth_gate(rnd=2),
            },
            date=T0 + 10 * DAY + 60,
        )
        self.git("checkout", "-q", "main")
        self.git(
            "merge", "-q", "--no-ff", "-m", "merge r2", "harness-climb/t1/r2",
            date=T0 + 11 * DAY,
        )  # fmt: skip
        merge = self.git("rev-parse", "HEAD")
        self.assertEqual(
            hc_deploy.own_commits(self.repo, merge), {merge, first, second}
        )
        start = T0 + 11 * DAY + 3600
        history = self.log((T0 + 3 * DAY, self.merge), (start, merge))
        got = hc_field_gate.field_gate(
            self.repo, "t1", 2, merge, history, self.rows, start + 9 * DAY
        )
        self.assertNotIn("confounders", got)
        self.assertEqual(got["sync"]["sha"], merge)

    def test_deploy_log_lines_need_an_epoch_and_a_hex_sha(self) -> None:
        text = (
            f"1 abcdef0\n2 {'a' * 40}\n3 abc\n4 abcdef0 dirty\nx abcdef0\n5 ABCDEF0\n"
        )
        self.assertEqual(hc_deploy.parse(text), [(1, "abcdef0"), (2, "a" * 40)])
        self.assertEqual(hc_deploy.parse("6 unknown\n7 Unknown\n"), [(6, "unknown")])

    def test_build_that_reports_no_commit_inside_the_window_is_inconclusive(
        self,
    ) -> None:
        got = self.run_gate(self.history + f"{AFTER + DAY} unknown\n")
        self.assertEqual(self.reasons(got), {"deploy-unknown"})

    def test_rollback_in_the_same_second_as_the_deploy_is_deploy_regressed(
        self,
    ) -> None:
        history = self.history + self.log((AFTER, self.base))
        self.assertEqual(self.reasons(self.run_gate(history)), {"deploy-regressed"})


class TilthFreezeCase(TilthRepoCase):
    def setUp(self) -> None:
        super().setUp()
        self.commit({"prompts/tools/search.md": "Find symbols, text, and callers.\n"})
        clean = ({"prompt": set(), "path": set(), "project": set()}, [])
        patches = [
            mock.patch("hc_freeze.load_denylist", return_value=clean),
            mock.patch("hc_freeze.query_problem", return_value=None),
            mock.patch.dict(os.environ, {hc_freeze.LAB_ENV: "1"}),
        ]
        for patch in patches:
            patch.start()
            self.addCleanup(patch.stop)

    def approve(self, component: str = "tilth-tool-desc") -> None:
        state = {
            "failures": 0,
            "passed": True,
            "head": self.git("rev-parse", "HEAD"),
            "components": [component],
        }
        path = self.state / "t1" / "rounds" / "r1" / "critic.json"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(state))

    def freeze(
        self,
        *extra: str,
        component: str = "tilth-tool-desc",
        check: str = "true",
        ratchet: str = "true",
    ) -> tuple[int, dict[str, Any]]:
        self.approve(component)
        return call(
            "freeze", "--repo", str(self.repo), "--state-dir", str(self.state),
            "--thread", "t1", "--round", "1", "--base", "main", "--target", "tilth",
            "--component", component, "--targeted-query", QUERY,
            "--lab-cmd", f"check={check}", "--lab-cmd", f"ratchet={ratchet}", *extra,
        )  # fmt: skip

    def ledger_lines(self) -> list[dict[str, str]]:
        path = self.state / "t1" / "ledger.md"
        lines = path.read_text().splitlines() if path.is_file() else []
        return [hc_ledger.parse_ledger_line(line) for line in lines]

    def gate_file(self) -> Any:
        return self.repo / "harness-climb/gates/t1-r1.json"


class LabTests(TilthFreezeCase):
    def test_failed_lab_refuses_the_freeze_and_writes_no_gate(self) -> None:
        head = self.git("rev-parse", "HEAD")
        rc, out = self.freeze(ratchet="sh -c 'echo over the threshold >&2; exit 1'")
        self.assertEqual((rc, out["status"]), (1, "refused"), out)
        self.assertEqual(out["reason"], "lab failed: ratchet: exit 1")
        self.assertEqual(out["lab"]["verdict"], "fail")
        self.assertIn("over the threshold", out["lab"]["checks"][-1]["tail"])
        self.assertFalse(self.gate_file().exists())
        self.assertEqual(self.git("rev-parse", "HEAD"), head)
        (line,) = self.ledger_lines()
        self.assertEqual((line["candidate"], line["pr"]), ("n/a", "none"))
        self.assertIn("lab failed: ratchet", line["change"])
        saved = json.loads((self.state / "t1/rounds/r1/lab.json").read_text())
        self.assertEqual(saved, out["lab"])

    def test_lab_stops_at_the_first_failed_check(self) -> None:
        _rc, out = self.freeze(check="false", ratchet="true")
        self.assertEqual(out["reason"], "lab failed: check: exit 1")
        self.assertEqual([c["name"] for c in out["lab"]["checks"]], ["check"])

    def test_lab_command_that_cannot_start_is_a_failed_lab(self) -> None:
        rc, out = self.freeze(check="no-such-command-for-the-lab")
        self.assertEqual(rc, 1)
        self.assertIn("lab failed: check: did not finish", out["reason"])

    def test_passed_lab_freezes_a_gate_that_names_the_target_and_the_lab(self) -> None:
        rc, out = self.freeze()
        self.assertEqual((rc, out["status"]), (0, "frozen"), out)
        gate = json.loads(self.gate_file().read_text())
        self.assertEqual(gate["target"], "tilth")
        self.assertEqual(
            gate["lab"],
            {
                "verdict": "pass",
                "checks": {"check": 0, "ratchet": 0},
                "override": ["check", "ratchet"],
            },
        )
        self.assertEqual(out["lab"]["verdict"], "pass")
        self.assertEqual(
            self.git("show", "--name-only", "--format=", "HEAD"),
            "harness-climb/gates/t1-r1.json",
        )

    def test_default_lab_commands_come_from_the_target(self) -> None:
        self.assertEqual(
            dict(hc_policy.TILTH.lab),
            {"check": "just check", "ratchet": "python3 scripts/ratchet_gate.py"},
        )

    def test_lab_override_needs_the_test_environment(self) -> None:
        parser_env = {k: v for k, v in os.environ.items() if k != hc_freeze.LAB_ENV}
        with (
            mock.patch.dict(os.environ, parser_env, clear=True),
            self.assertRaises(SystemExit) as raised,
            mock.patch("sys.stderr"),
        ):
            self.freeze()
        self.assertEqual(raised.exception.code, 2)

    def test_tool_output_component_needs_a_replay_command(self) -> None:
        self.commit({"src/search/rank.rs": "fn rank() {}\n"})
        rc, out = self.freeze(component="tilth-search")
        self.assertEqual(rc, 1)
        self.assertIn("the lab needs --replay-cmd", out["reason"])
        self.assertFalse(self.gate_file().exists())

    def test_replay_with_a_new_tool_error_fails_the_lab(self) -> None:
        self.commit({"src/search/rank.rs": "fn rank() {}\n"})
        report = "candidate coverage=1.00 new_error_tools=['tilth_search'] stop=-"
        rc, out = self.freeze(
            "--replay-cmd", f'echo "{report}"', component="tilth-search"
        )
        self.assertEqual(rc, 1)
        self.assertEqual(
            out["reason"],
            "lab failed: replay: replay reports new tool errors: tilth_search",
        )

    def test_replay_without_new_errors_is_recorded_in_the_gate(self) -> None:
        self.commit({"src/search/rank.rs": "fn rank() {}\n"})
        rc, out = self.freeze(
            "--replay-cmd",
            'echo "candidate coverage=1.00 new_error_tools=[] files_match=True"',
            component="tilth-search",
        )
        self.assertEqual((rc, out["status"]), (0, "frozen"), out)
        lab = json.loads(self.gate_file().read_text())["lab"]
        self.assertEqual(lab["checks"], {"check": 0, "ratchet": 0, "replay": 0})
        self.assertEqual(
            lab["commands"],
            {
                "replay": 'echo "candidate coverage=1.00 new_error_tools=[] files_match=True"'
            },
        )

    def test_replay_command_that_leaks_is_refused_before_the_lab_runs(self) -> None:
        self.commit({"src/search/rank.rs": "fn rank() {}\n"})
        deny = {"prompt": set(), "project": set(), "path": {"/users/someone/work"}}
        with mock.patch("hc_freeze.load_denylist", return_value=(deny, [])):
            rc, out = self.freeze(
                "--replay-cmd",
                "python3 replay.py --rows /Users/someone/work/rows.jsonl",
                component="tilth-search",
                check="false",
            )
        self.assertEqual((rc, out["status"]), (1, "refused"))
        self.assertEqual(out["reason"], "replay command leaks denylisted text: path")
        self.assertNotIn("lab", out)

    def test_lab_check_that_runs_past_the_time_limit_is_a_failed_lab(self) -> None:
        with mock.patch.object(hc_lab, "LAB_TIMEOUT_S", 0.2):
            lab = hc_lab.run_lab(self.repo, [("check", "sleep 5"), ("ratchet", "true")])
        self.assertEqual(lab["verdict"], "fail")
        self.assertEqual(
            [(c["name"], c["exit"], c["problem"]) for c in lab["checks"]],
            [("check", None, "did not finish: TimeoutExpired")],
        )
        self.assertEqual(
            hc_lab.failure(lab), "lab failed: check: did not finish: TimeoutExpired"
        )

    def test_replay_report_rules(self) -> None:
        self.assertIsNone(
            hc_lab.replay_problem("a new_error_tools=[]\nb new_error_tools=[]")
        )
        self.assertIn(
            "no candidate comparison", hc_lab.replay_problem("task rep cover")
        )
        self.assertIn(
            "tilth_read, tilth_write",
            hc_lab.replay_problem(
                "new_error_tools=[]\nnew_error_tools=['tilth_write', 'tilth_read']"
            ),
        )

    def test_dotfiles_component_is_an_error_for_the_tilth_target(self) -> None:
        rc, out = self.freeze(component="skill")
        self.assertEqual((rc, out["status"]), (2, "error"))
        self.assertIn("--component skill is not a tilth component", out["error"])
        self.assertEqual(self.ledger_lines(), [])
        self.assertFalse(self.gate_file().exists())


class DotfilesGateTests(RepoCase):
    @needs_duckdb
    def test_dotfiles_freeze_writes_no_target_and_no_lab_key(self) -> None:
        self.commit({"README.md": "base\n"}, "base")
        self.git("checkout", "-q", "-b", "harness-climb/t1/r1")
        head = self.commit({"skills/foo/SKILL.md": "edit\n"}, "edit")
        db = make_db(
            self.dir / "sessions.duckdb",
            "CREATE TABLE sessions (harness VARCHAR, sessionId VARCHAR, project VARCHAR)",
            "CREATE TABLE schema_info (version INTEGER)",
            "INSERT INTO schema_info VALUES (3)",
        )
        state = {"failures": 0, "passed": True, "head": head, "components": ["skill"]}
        path = self.state / "t1" / "rounds" / "r1" / "critic.json"
        path.parent.mkdir(parents=True)
        path.write_text(json.dumps(state))
        clean = ({"prompt": set(), "path": set(), "project": set()}, [])
        with (
            mock.patch.dict(os.environ, {"SESSIONS_DB": str(db)}),
            mock.patch("hc_freeze.load_denylist", return_value=clean),
        ):
            rc, out = call(
                "freeze", "--repo", str(self.repo), "--state-dir", str(self.state),
                "--thread", "t1", "--round", "1", "--base", "main",
                "--component", "skill", "--targeted-query", QUERY,
            )  # fmt: skip
        self.assertEqual((rc, out["status"]), (0, "frozen"), out)
        self.assertEqual(out["lab"], {"verdict": "held", "reason": "no-contract"})
        gate = json.loads((self.repo / out["gate_file"]).read_text())
        self.assertEqual(
            sorted(gate),
            [
                "component", "direction", "guard_composite_version", "min_sessions",
                "round", "soak_days", "sync_grace_days", "targeted_query", "thread",
                "token_per_gain",
            ],
        )  # fmt: skip


class ComparisonCase(TilthFreezeCase):
    """The stop after four merged rounds that no powered comparison covers."""

    def merge_round(self, rnd: int, thread: str = "t1") -> str:
        self.git("checkout", "-q", "main")
        files = {
            f"src/hook/r{thread}{rnd}.rs": "fn f() {}\n",
            f"harness-climb/gates/{thread}-r{rnd}.json": tilth_gate(rnd, "tilth-hook"),
        }
        sha = self.commit(files, f"round {rnd}")
        self.git("checkout", "-q", "harness-climb/t1/r1")
        return sha

    def ledger(self, action: str, *extra: str) -> tuple[int, dict[str, Any]]:
        return call(
            "ledger", action, "--repo", str(self.repo), "--state-dir", str(self.state),
            "--thread", "t1", "--target", "tilth", "--main-ref", "main", *extra,
        )  # fmt: skip

    def measured(self, rounds: range) -> None:
        """Field verdicts for the merged rounds, so the in-flight rule lets a freeze go on."""
        path = self.state / "t1" / "ledger.md"
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("a") as fh:
            for rnd in rounds:
                fh.write(
                    f"round={rnd} | change=x | pr=1 | lab=pass | claude=inconclusive"
                    " | codex=inconclusive | candidate=inconclusive | merge=abc\n"
                )

    def test_three_merged_rounds_are_not_due(self) -> None:
        for rnd in (2, 3, 4):
            self.merge_round(rnd)
        rc, out = self.ledger("comparison-check")
        self.assertEqual((rc, out["status"], out["due"]), (0, "ok", False), out)
        self.assertEqual(len(out["uncovered"]), 3)

    def test_four_merged_rounds_without_a_verdict_stop_with_needs_human(self) -> None:
        merges = [self.merge_round(rnd) for rnd in (2, 3, 4, 5)]
        rc, out = self.ledger("comparison-check")
        self.assertEqual((rc, out["status"], out["due"]), (1, "needs-human", True), out)
        self.assertIn("powered comparison due: 4 merged rounds", out["reason"])
        self.assertEqual([row["merge"] for row in out["uncovered"]], merges)
        self.assertFalse((self.state / "t1" / "STOP").exists())

    def test_unmerged_gate_files_do_not_count(self) -> None:
        for rnd in (2, 3, 4):
            self.merge_round(rnd)
        self.commit({"harness-climb/gates/t1-r9.json": tilth_gate(9)}, "on the branch")
        rc, out = self.ledger("comparison-check")
        self.assertEqual((rc, len(out["uncovered"])), (0, 3))

    def test_reverted_round_still_counts_toward_the_comparison(self) -> None:
        merges = [self.merge_round(rnd) for rnd in (2, 3, 4, 5)]
        self.git("checkout", "-q", "main")
        self.git("revert", "--no-edit", merges[1])
        self.assertFalse((self.repo / "harness-climb/gates/t1-r3.json").exists())
        self.git("checkout", "-q", "harness-climb/t1/r1")
        rc, out = self.ledger("comparison-check")
        self.assertEqual((rc, out["status"]), (1, "needs-human"), out)
        self.assertEqual([row["merge"] for row in out["uncovered"]], merges)

    def test_recorded_verdict_covers_the_rounds_that_its_build_contains(self) -> None:
        merges = [self.merge_round(rnd) for rnd in (2, 3, 4, 5)]
        rc, out = self.ledger(
            "comparison", "--verdict", "parity", "--commit", merges[1][:9]
        )
        self.assertEqual((rc, out["status"]), (0, "appended"), out)
        self.assertEqual(out["line"], f"comparison=parity | commit={merges[1]}")
        rc, out = self.ledger("comparison-check")
        self.assertEqual((rc, out["due"]), (0, False))
        self.assertEqual([row["merge"] for row in out["uncovered"]], merges[2:])
        for rnd in (6, 7):
            self.merge_round(rnd)
        rc, out = self.ledger("comparison-check")
        self.assertEqual((rc, out["status"]), (1, "needs-human"))

    def test_verdict_in_another_thread_ledger_counts(self) -> None:
        merges = [self.merge_round(rnd, thread="t2") for rnd in (1, 2, 3, 4)]
        other = self.state / "t2" / "ledger.md"
        other.parent.mkdir(parents=True)
        other.write_text(f"comparison=costs-less | commit={merges[-1]}\n")
        rc, out = self.ledger("comparison-check")
        self.assertEqual((rc, out["uncovered"]), (0, []))

    def test_comparison_line_is_not_a_round(self) -> None:
        sha = self.merge_round(2)
        self.ledger("comparison", "--verdict", "blocked", "--commit", sha)
        self.assertEqual(self.ledger("pending")[1]["pending"], [])
        self.assertEqual(self.ledger("stop-check")[1], {"status": "ok", "stop": False})
        self.assertEqual(hc_ledger.measured_rounds(self.state, "t1"), set())

    def test_comparison_needs_a_verdict_and_a_commit_of_the_repository(self) -> None:
        for extra in (
            ("--verdict", "parity"),
            ("--commit", self.git("rev-parse", "HEAD")),
            ("--verdict", "parity", "--commit", "0" * 40),
            ("--verdict", "parity", "--commit", "main"),
        ):
            rc, out = self.ledger("comparison", *extra)
            self.assertEqual((rc, out["status"]), (1, "refused"), extra)
        self.assertEqual(self.ledger_lines(), [])

    def test_dotfiles_target_never_has_a_comparison_due(self) -> None:
        for rnd in (2, 3, 4, 5):
            self.merge_round(rnd)
        rc, out = call(
            "ledger", "comparison-check", "--repo", str(self.repo),
            "--state-dir", str(self.state), "--thread", "t1", "--main-ref", "main",
        )  # fmt: skip
        self.assertEqual((rc, out), (0, {"status": "ok", "due": False}))

    def test_freeze_refuses_the_fifth_round_while_the_comparison_is_due(self) -> None:
        merges = [self.merge_round(rnd) for rnd in (2, 3, 4, 5)]
        self.git("rebase", "-q", "main")
        self.measured(range(2, 6))
        rc, out = self.freeze()
        self.assertEqual((rc, out["status"]), (1, "refused"), out)
        self.assertTrue(out["reason"].startswith("needs-human: powered comparison due"))
        self.assertFalse(self.gate_file().exists())
        self.ledger("comparison", "--verdict", "parity", "--commit", merges[-1])
        rc, out = self.freeze()
        self.assertEqual((rc, out["status"]), (0, "frozen"), out)


if __name__ == "__main__":
    main()
