import os
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path


WORKFLOWS = Path(__file__).resolve().parents[2] / ".github/workflows"
RELEASES = ("publish-image.yml", "reconcile-ops.yml")


class ReleaseWorkflowTest(unittest.TestCase):
    def test_push_classifications_and_deployments_are_queued(self):
        for name in ("ci.yml", *RELEASES):
            workflow = (WORKFLOWS / name).read_text()
            queue = workflow.split("\nconcurrency:\n")[1].split("\njobs:")[0]
            self.assertIn("queue: max", queue)
            self.assertNotIn("cancel-in-progress: true", queue)
            if name in RELEASES:
                self.assertIn("group: backend-production-release\n", queue)

    def test_delivery_retries(self):
        for name in RELEASES:
            workflow = (WORKFLOWS / name).read_text()
            start = workflow.index("          request_started_at=")
            end = workflow.index("          response_completed_at=", start)
            request = textwrap.dedent(workflow[start:end])
            # Run the actual workflow loop with a local curl double. A duplicate
            # acknowledges a lost response only after our first request.
            for statuses, expected in (
                    ("202", True), ("000 200", True), ("503 200", True),
                    ("429 503 202", True), ("401", False), ("200", False),
                    ("503 503 503", False)):
                with self.subTest(name=name, replies=statuses), tempfile.TemporaryDirectory() as scratch:
                    script = """
set -euo pipefail
DEPLOY_SECRET=synthetic
OPS_SECRET=synthetic
DEPLOY_URL=https://example.invalid/
OPS_URL=$DEPLOY_URL
response_file=response
payload_file=payload
sleep() { :; }
curl() {
    read -r header
    [[ "$header" == "Authorization: Bearer synthetic" && "$*" != *synthetic* ]] || return 1
    echo request >> calls
    status="${replies[$((attempt - 1))]}"
    printf '%s' "$status"
    [[ "$status" != 000 ]]
}
replies=("$@")
"""
                    result = subprocess.run(
                        ["bash", "-c", script + request, "--", *statuses.split()],
                        cwd=scratch, env={"PATH": os.defpath}, capture_output=True, text=True)
                    self.assertEqual(expected, result.returncode == 0, result.stderr)
                    self.assertEqual(len(statuses.split()), len((Path(scratch) / "calls").read_text().splitlines()))
