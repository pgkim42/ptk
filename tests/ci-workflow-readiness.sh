#!/usr/bin/env bash
set -euo pipefail

fail() {
  printf 'not ok - %s\n' "$1" >&2
  exit 1
}

pass() {
  printf 'ok - %s\n' "$1"
}

assert_file() {
  local path="$1"
  [[ -f "$path" ]] || fail "$path exists"
  pass "$path exists"
}
assert_contains() {
  local path="$1"
  local expected="$2"
  grep -Fq -- "$expected" "$path" || fail "$path contains: $expected"
  pass "$path contains: $expected"
}

validate_workflow() {
  python3 - <<'PY'
from pathlib import Path
import re
import sys

workflow = Path(".github/workflows/ci.yml").read_text()
failures = []

def require(condition, message):
    if not condition:
        failures.append(message)

forbidden = (
    r"continue-on-error:\s*true",
    r"\|\|\s*true",
    r"set\s+\+e",
    r"--skip(?:\b|=)",
    r"PTK_CI_[A-Z_]*SKIP",
    r"(?:-suppress-warnings|--disable-warnings|SWIFT_SUPPRESS_WARNINGS|GCC_WARN_INHIBIT_ALL_WARNINGS)",
    r"(?:^|\s)(?:1?>|2>)\s*/dev/null",
)
for pattern in forbidden:
    require(re.search(pattern, workflow, re.MULTILINE) is None, f"workflow rejects suppression: {pattern}")

_, _, jobs = workflow.partition("\njobs:\n")
job_names = re.findall(r"^  ([A-Za-z0-9_-]+):", jobs, re.MULTILINE)
require(job_names == ["repository-metadata"], "CI runs only the repository metadata job")
if job_names == ["repository-metadata"]:
    job = jobs
    require(re.findall(r"^    runs-on: ([^\n]+)$", job, re.MULTILINE) == ["ubuntu-latest"], "metadata job uses ubuntu-latest")
    require("GH_TOKEN: ${{ github.token }}" in job, "publication check receives the GitHub token")
    for command in (
        "tests/open-source-readiness.sh",
        "tests/release-readiness.sh",
        "tests/release-publication-readiness.sh",
        "tests/ci-workflow-readiness.sh",
    ):
        require(re.search(rf"^        run: {re.escape(command)}(?: |$)", job, re.MULTILINE),
                f"repository metadata runs {command}")
for command in ("swift test", "swift build", "tests/package-readiness.sh", "scripts/package-release.sh"):
    require(command not in jobs, f"metadata CI does not run {command}")
require("uses: actions/checkout@v6.0.2" in workflow, "workflow uses the pinned checkout action")
require("uses: actions/checkout@v4" not in workflow, "workflow does not use checkout v4")
require(re.search(r"\bxcodebuild\b", workflow) is None, "workflow does not run xcodebuild")

draft = Path(".github/workflows/release-draft.yml").read_text()
require('tags:' in draft and '"v[0-9]+.[0-9]+.[0-9]+"' in draft, "draft workflow is tag-triggered")
require(re.search(r"^    runs-on: macos-latest$", draft, re.MULTILINE), "draft workflow uses macOS")
require(re.search(r"^        run: swift test$", draft, re.MULTILINE), "draft workflow tests the Swift package")
require("contents: write" in draft, "draft workflow can create a draft release")
require("--draft" in draft, "draft workflow creates a draft release")
require("gh release create" in draft, "draft workflow uses gh release create")
require("scripts/package-release.sh" in draft, "draft workflow packages unsigned artifacts")
require("uses: actions/checkout@v6.0.2" in draft, "draft workflow uses the pinned checkout action")
require(re.search(r"\bxcodebuild\b", draft) is None, "draft workflow does not run xcodebuild")
require("continue-on-error:" not in draft, "draft workflow does not continue on error")

if failures:
    for failure in failures:
        print(f"not ok - {failure}", file=sys.stderr)
    sys.exit(1)
PY
}

assert_file .github/workflows/ci.yml
assert_file .github/workflows/release-draft.yml
assert_file tests/release-publication-readiness.sh
validate_workflow
assert_contains macos/Tests/PTKAppTests/MenuBarControllerTests.swift "@Suite(.serialized) struct MenuBarControllerTests"

pass "ci-workflow-readiness"
