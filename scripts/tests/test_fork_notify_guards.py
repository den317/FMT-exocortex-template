#!/usr/bin/env python3
"""Fork regression guard for author notification workflows (PR #31, R1).

Checks statically:
- notify-security.yml executes only in the upstream author repository on push;
- the author's urgent-entry and secret-gate checks stay intact;
- notify-update.yml keeps its repository + event guard for build, the
  ready-gated send job, and no push trigger / duplicate notify-security job;
- every workflow that can reach an author broadcast channel keeps a
  repository guard; no workflow uses pull_request_target.

No network, no real secrets, no webhook calls.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
WF_DIR = ROOT / ".github" / "workflows"
AUTHOR_REPO = "TserenTserenov/FMT-exocortex-template"
FORK_REPO = "den317/FMT-exocortex-template"
SECURITY_GUARD = (
    "github.repository == 'TserenTserenov/FMT-exocortex-template' "
    "&& github.event_name == 'push'"
)


def read_workflow(name: str) -> str:
    return (WF_DIR / name).read_text(encoding="utf-8")


def jobs_section_lines(text: str) -> list[str]:
    lines = text.splitlines()
    start = None
    for i, line in enumerate(lines):
        if re.match(r"^jobs:\s*$", line):
            start = i
            break
    if start is None:
        raise AssertionError("no jobs: section")
    section = []
    for line in lines[start + 1:]:
        if line and not line.startswith((" ", "\t", "#")):
            break
        section.append(line)
    return section


def job_block(text: str, job: str) -> str:
    lines = jobs_section_lines(text)
    start = None
    for i, line in enumerate(lines):
        if re.fullmatch(r"  " + re.escape(job) + r":\s*", line):
            start = i
            break
    if start is None:
        raise AssertionError(f"job {job!r} not found")
    block = [lines[start]]
    for line in lines[start + 1:]:
        if re.match(r"^  [A-Za-z0-9_-]+:\s*$", line):
            break
        block.append(line)
    return "\n".join(block)


def job_names(text: str) -> list[str]:
    return [m.group(1) for m in (re.match(r"^  ([A-Za-z0-9_-]+):\s*$", line)
                                 for line in jobs_section_lines(text)) if m]


def job_if(text: str, job: str) -> str:
    block = job_block(text, job)
    for line in block.splitlines():
        m = re.match(r"^    if:\s*(.+?)\s*$", line)
        if m:
            return re.sub(r"\s+", " ", m.group(1)).strip()
    raise AssertionError(f"job {job!r} has no job-level if")


def on_block(text: str) -> str:
    lines = text.splitlines()
    start = None
    for i, line in enumerate(lines):
        if re.match(r"^on:\s*", line):
            start = i
            break
    if start is None:
        raise AssertionError("no on: block")
    block = [lines[start]]
    for line in lines[start + 1:]:
        if line and not line.startswith((" ", "\t", "#")):
            break
        block.append(line)
    return "\n".join(block)


def guard_allows(expr: str, repo: str, event: str) -> bool:
    """Evaluate the simple GitHub Actions job-if expression for a fixture."""
    py = expr.replace("github.repository", repr(repo)).replace("github.event_name", repr(event))
    py = py.replace("&&", " and ").replace("||", " or ")
    return bool(eval(py, {"__builtins__": {}}, {}))  # noqa: S307 - only literals/booleans


class NotifySecurityGuardTests(unittest.TestCase):
    def setUp(self) -> None:
        self.text = read_workflow("notify-security.yml")
        self.guard = job_if(self.text, "notify-security")

    def test_job_guard_exact(self) -> None:
        self.assertEqual(self.guard, SECURITY_GUARD)
        self.assertEqual(job_names(self.text), ["notify-security"])

    def test_trigger_is_push_main_only(self) -> None:
        on = on_block(self.text)
        self.assertRegex(on, r"(?m)^  push:")
        self.assertRegex(on, r"branches:\s*\[\s*['\"]?main['\"]?\s*\]")
        self.assertNotIn("pull_request_target", self.text)

    def test_permissions_read_only(self) -> None:
        self.assertRegex(self.text, r"(?m)^permissions:\s*\n  contents: read\s*$")
        self.assertNotRegex(self.text, r"(?m)^\s+[a-z-]+:\s*write\s*$")

    def test_author_checks_preserved(self) -> None:
        for needle in (
            "scripts/changelog-diff-lines.sh",
            "--act-now-only",
            "has_urgent=true",
            "if [ -z \"${BOT_WEBHOOK_URL}\" ] && [ -z \"${TEMPLATE_WEBHOOK_SECRET}\" ]; then",
            "if [ -z \"${BOT_WEBHOOK_URL}\" ] || [ -z \"${TEMPLATE_WEBHOOK_SECRET}\" ]; then",
            "scripts/security-notice-build.py",
            "PUSH_COMMIT_COUNT",
            "-X POST \"${BOT_WEBHOOK_URL}/api/template-update\"",
        ):
            self.assertIn(needle, self.text)

    def test_fork_scenarios_skip(self) -> None:
        # fork + push main + urgent entry + both secrets -> job-level if is false: skip
        self.assertFalse(guard_allows(self.guard, FORK_REPO, "push"))
        # fork + push main + urgent entry + no secrets -> job-level if is false: skip
        self.assertFalse(guard_allows(self.guard, FORK_REPO, "push"))
        # fork never runs this job on any event
        for event in ("workflow_dispatch", "schedule", "pull_request"):
            self.assertFalse(guard_allows(self.guard, FORK_REPO, event))

    def test_upstream_push_scenario_runs_author_logic(self) -> None:
        self.assertTrue(guard_allows(self.guard, AUTHOR_REPO, "push"))
        # other events in the author repository do not run the push-only job
        for event in ("workflow_dispatch", "schedule", "pull_request"):
            self.assertFalse(guard_allows(self.guard, AUTHOR_REPO, event))


class NotifyUpdateGuardTests(unittest.TestCase):
    def setUp(self) -> None:
        self.text = read_workflow("notify-update.yml")
        self.on = on_block(self.text)

    def test_no_push_trigger_and_no_duplicate_security_job(self) -> None:
        self.assertNotRegex(self.on, r"(?m)^  push:")
        self.assertIn("schedule:", self.on)
        self.assertIn("workflow_dispatch:", self.on)
        self.assertNotIn("notify-security", job_names(self.text))

    def test_build_job_repository_and_event_guard(self) -> None:
        build_if = job_if(self.text, "build")
        self.assertEqual(
            build_if,
            "github.repository == 'TserenTserenov/FMT-exocortex-template' "
            "&& (github.event_name == 'schedule' || github.event_name == 'workflow_dispatch')",
        )
        self.assertFalse(guard_allows(build_if, FORK_REPO, "push"))
        self.assertFalse(guard_allows(build_if, FORK_REPO, "schedule"))
        self.assertFalse(guard_allows(build_if, AUTHOR_REPO, "push"))
        self.assertTrue(guard_allows(build_if, AUTHOR_REPO, "schedule"))
        self.assertTrue(guard_allows(build_if, AUTHOR_REPO, "workflow_dispatch"))

    def test_send_job_requires_ready_and_author_events(self) -> None:
        send_if = job_if(self.text, "send")
        self.assertIn("needs.build.outputs.ready == 'true'", send_if)
        self.assertIn("github.event_name == 'schedule'", send_if)
        self.assertIn("inputs.dry_run == false", send_if)
        self.assertRegex(self.text, r"(?m)^permissions:\s*\n  contents: read\s*$")


class OtherBroadcastPathsTests(unittest.TestCase):
    def test_every_broadcast_workflow_has_repository_guard(self) -> None:
        markers = (
            "secrets.BOT_WEBHOOK_URL",
            "secrets.TEMPLATE_WEBHOOK_SECRET",
            "/api/template-update",
        )
        found = []
        for wf in sorted(WF_DIR.glob("*.yml")):
            text = wf.read_text(encoding="utf-8")
            if any(marker in text for marker in markers):
                found.append(wf.name)
                self.assertIn(
                    "github.repository == 'TserenTserenov/FMT-exocortex-template'",
                    text,
                    f"{wf.name}: broadcast path without author-repository guard",
                )
                self.assertNotIn("pull_request_target", text, f"{wf.name}: dangerous trigger")
        self.assertIn("notify-update.yml", found)
        self.assertIn("notify-security.yml", found)


if __name__ == "__main__":
    unittest.main(verbosity=2)
