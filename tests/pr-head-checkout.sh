#!/usr/bin/env bash
# Regression tests for the issue_comment PR-head checkout resolution.
#
# An `issue_comment` payload carries no pull_request, so a checkout without an
# explicit ref lands on the default branch instead of the PR head. action.yml
# and the reusable workflow each carry an identical "Resolve PR head for
# comment triggers" step that looks the head sha up through the API. This test:
#   1. extracts both copies and asserts they are identical after dedenting, so
#      a one-sided edit is caught;
#   2. asserts the step wiring and the checkout refs that consume its output;
#   3. executes the extracted script against fake github/context/core objects.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ACTION="$ROOT/action.yml"
WORKFLOW="$ROOT/.github/workflows/claude-auto-review.yml"
PY="${PYTHON:-python3}"
NODE="${NODE:-node}"

if ! command -v "$NODE" >/dev/null 2>&1; then
  echo "FAIL: node is required to execute the PR head resolution script" >&2
  exit 1
fi

tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT

"$PY" - "$ACTION" "$WORKFLOW" "$tmpdir" <<'PY'
import sys

action, workflow, out = sys.argv[1:4]
STEP_NAME = "Resolve PR head for comment triggers"


def read(path):
    return open(path, encoding="utf-8").read().splitlines()


def steps(path):
    """[(start_index, name, header_lines, body_text)] for every `- name:` step."""
    lines = read(path)
    found = []
    for i, line in enumerate(lines):
        stripped = line.strip()
        if not stripped.startswith("- name:"):
            continue
        indent = len(line) - len(line.lstrip())
        name = stripped[len("- name:"):].strip()
        body = []
        for j in range(i + 1, len(lines)):
            nxt = lines[j]
            if nxt.strip() and (len(nxt) - len(nxt.lstrip())) <= indent \
                    and nxt.lstrip().startswith("- "):
                break
            body.append(nxt)
        # Header = everything before the step body's script/with contents.
        found.append((i, name, "\n".join(lines[i:i + 12]), "\n".join(body)))
    return found


def extract_script(path):
    lines = read(path)
    start = next(
        (i for i, l in enumerate(lines)
         if l.strip() == f"- name: {STEP_NAME}"), None)
    if start is None:
        raise SystemExit(f"FAIL: {path}: step '{STEP_NAME}' not found")
    step_indent = len(lines[start]) - len(lines[start].lstrip())
    script_idx = next(
        (i for i in range(start, len(lines)) if lines[i].strip() == "script: |"),
        None)
    if script_idx is None or script_idx - start > 12:
        raise SystemExit(f"FAIL: {path}: step '{STEP_NAME}' has no 'script: |'")
    body_indent = len(lines[script_idx]) - len(lines[script_idx].lstrip()) + 2
    body = []
    for line in lines[script_idx + 1:]:
        if line.strip() and (len(line) - len(line.lstrip())) <= step_indent:
            break
        body.append(line[body_indent:] if len(line) >= body_indent else "")
    text = "\n".join(body).rstrip() + "\n"
    if "pulls.get(" not in text:
        raise SystemExit(f"FAIL: {path}: step '{STEP_NAME}' does not call pulls.get")
    return text


action_script = extract_script(action)
workflow_script = extract_script(workflow)
if action_script != workflow_script:
    raise SystemExit(
        "FAIL: the PR head resolution scripts drifted between action.yml and "
        ".github/workflows/claude-auto-review.yml (edit both together)")
open(f"{out}/action.js", "w", encoding="utf-8").write(action_script)
print(f"ok   action.yml and workflow: '{STEP_NAME}' scripts are identical")


# --- action.yml wiring ------------------------------------------------------
action_steps = steps(action)
action_names = [name for _, name, _, _ in action_steps]
if STEP_NAME not in action_names or "Checkout repository" not in action_names:
    raise SystemExit("FAIL: action.yml: missing the PR head or checkout step")
if action_names.index(STEP_NAME) > action_names.index("Checkout repository"):
    raise SystemExit("FAIL: action.yml: the PR head step runs after 'Checkout repository'")
action_step_header = next(h for _, n, h, _ in action_steps if n == STEP_NAME)
if "id: pr_head" not in action_step_header:
    raise SystemExit("FAIL: action.yml: PR head step does not set id: pr_head")
if "github.event_name == 'issue_comment'" not in action_step_header:
    raise SystemExit("FAIL: action.yml: PR head step is not gated on issue_comment")
if "steps.check.outputs.too_large != 'true'" not in action_step_header:
    raise SystemExit("FAIL: action.yml: PR head step lost its too_large guard")
print("ok   action.yml: the PR head step runs before the checkout and is gated")

checkout_body = next(b for _, n, _, b in action_steps if n == "Checkout repository")
expected_ref = "ref: ${{ github.event.pull_request.head.sha || steps.pr_head.outputs.sha || github.ref }}"
if expected_ref not in checkout_body:
    raise SystemExit(
        "FAIL: action.yml: 'Checkout repository' does not consume steps.pr_head.outputs.sha")
print("ok   action.yml: checkout consumes steps.pr_head.outputs.sha")

# --- workflow wiring --------------------------------------------------------
wf_lines = read(workflow)
wf_text = "\n".join(wf_lines)
if "head_sha: ${{ steps.pr_head.outputs.sha }}" not in wf_text:
    raise SystemExit("FAIL: workflow: setup job does not expose head_sha")
print("ok   workflow: the setup job exposes head_sha from steps.pr_head.outputs.sha")

setup_start = next(i for i, l in enumerate(wf_lines) if l.strip() == "setup:")
review_start = next(i for i, l in enumerate(wf_lines) if l.strip() == "review:")
wf_steps = steps(workflow)
pr_head_step = next((s for s in wf_steps if s[1] == STEP_NAME), None)
if pr_head_step is None:
    raise SystemExit("FAIL: workflow: PR head step not found")
if not (setup_start < pr_head_step[0] < review_start):
    raise SystemExit("FAIL: workflow: PR head step is not in the setup job")
if "id: pr_head" not in pr_head_step[2]:
    raise SystemExit("FAIL: workflow: PR head step does not set id: pr_head")
if "github.event_name == 'issue_comment'" not in pr_head_step[2]:
    raise SystemExit("FAIL: workflow: PR head step is not gated on issue_comment")
if "steps.plan.outputs.too_large != 'true'" not in pr_head_step[2]:
    raise SystemExit("FAIL: workflow: PR head step lost its too_large guard")
print("ok   workflow: the setup job resolves the PR head before the review job")

checkouts = [b for _, n, _, b in wf_steps if n == "Checkout repository"]
if len(checkouts) != 2:
    raise SystemExit(f"FAIL: workflow: expected 2 'Checkout repository' steps, found {len(checkouts)}")
for body in checkouts:
    if "ref: ${{ needs.setup.outputs.head_sha }}" not in body:
        raise SystemExit(
            "FAIL: workflow: a 'Checkout repository' step does not pass needs.setup.outputs.head_sha")
if "fetch-depth: 1" not in "".join(checkouts):
    raise SystemExit("FAIL: workflow: checkout lost its shallow clone")
print("ok   workflow: both checkouts (review, summarize) pin needs.setup.outputs.head_sha")

scripts_checkout = next(
    (b for _, _, _, b in wf_steps if "path: .gatellm-code-review" in b), None)
if scripts_checkout is None:
    raise SystemExit("FAIL: workflow: scripts checkout not found")
if "ref: ${{ job.workflow_sha }}" not in scripts_checkout:
    raise SystemExit("FAIL: workflow: scripts checkout ref was changed")
if "head_sha" in scripts_checkout:
    raise SystemExit("FAIL: workflow: scripts checkout must not use the PR head")
print("ok   workflow: scripts checkout still uses job.workflow_sha")
PY

# --- behavior of the extracted script --------------------------------------
cat > "$tmpdir/run.js" <<'JS'
const fs = require('fs');
const [scriptPath, scenarioName] = process.argv.slice(2);
const body = fs.readFileSync(scriptPath, 'utf8');

const SHA = 'b'.repeat(40);
const outputs = {};
const notices = [];
const infos = [];
let failed = null;
const calls = [];

const context = {
  repo: { owner: 'acme', repo: 'widget' },
  payload: {
    issue: { number: 42, pull_request: { url: 'https://api.github.com/repos/acme/widget/pulls/42' } },
  },
};
const head = { sha: SHA, repo: { full_name: 'acme/widget' } };
let getImpl = async (args) => {
  calls.push(args);
  return { data: { number: 42, head } };
};

const scenarios = {
  internal: () => {},
  fork: () => { head.repo = { full_name: 'someone/widget' }; },
  'deleted-fork': () => { head.repo = null; },
  'api-error': () => {
    getImpl = async (args) => {
      calls.push(args);
      throw new Error('boom');
    };
  },
  'non-pr-issue': () => { delete context.payload.issue.pull_request; },
};
if (!scenarios[scenarioName]) {
  console.error(`unknown scenario ${scenarioName}`);
  process.exit(2);
}
scenarios[scenarioName]();

const github = { rest: { pulls: { get: (args) => getImpl(args) } } };
const core = {
  setOutput: (k, v) => { outputs[k] = v; },
  setFailed: (m) => { failed = m; },
  notice: (m) => { notices.push(m); },
  info: (m) => { infos.push(m); },
};

(async () => {
  let error = null;
  try {
    const fn = new Function(
      'github', 'context', 'core',
      `return (async () => {\n${body}\n})();`,
    );
    await fn(github, context, core);
  } catch (e) {
    error = e && e.message ? e.message : String(e);
  }
  console.log(JSON.stringify({ outputs, notices, infos, failed, calls, error }));
})();
JS

cat > "$tmpdir/verify.py" <<'PY'
import json
import sys

path, scenario = sys.argv[1:3]
r = json.load(open(path, encoding="utf-8"))
SHA = "b" * 40

def check(cond, msg):
    if not cond:
        raise SystemExit(f"FAIL [{scenario}]: {msg}")

check(r["error"] is None or scenario == "api-error",
      f"unexpected error: {r['error']}")
if scenario == "internal":
    check(r["outputs"].get("sha") == SHA, f"sha output is {r['outputs'].get('sha')!r}")
    check(r["failed"] is None, f"failed unexpectedly: {r['failed']}")
    check(r["notices"] == [], f"unexpected notice: {r['notices']}")
    check(r["calls"] == [{"owner": "acme", "repo": "widget", "pull_number": 42}],
          f"pulls.get called with {r['calls']}")
elif scenario == "fork":
    check("sha" not in r["outputs"], "a fork head sha must not be emitted")
    check(r["failed"] is None, f"failed unexpectedly: {r['failed']}")
    check(len(r["notices"]) == 1, f"expected one notice, got {r['notices']}")
    check(len(r["calls"]) == 1, "pulls.get was not called")
elif scenario == "deleted-fork":
    check("sha" not in r["outputs"], "a deleted fork head sha must not be emitted")
    check(r["failed"] is None, f"failed unexpectedly: {r['failed']}")
    check(len(r["notices"]) == 1, f"expected one notice, got {r['notices']}")
elif scenario == "api-error":
    check("sha" not in r["outputs"], "no sha may be emitted when the lookup fails")
    check(r["error"] == "boom", f"the API error must propagate, got {r['error']!r}")
    check(len(r["calls"]) == 1, "pulls.get was not called")
elif scenario == "non-pr-issue":
    check("sha" not in r["outputs"], "no sha may be emitted for a plain issue")
    check(r["failed"], "a non-PR issue_comment must fail the step")
    check(r["calls"] == [], "pulls.get must not be called for a plain issue")
else:
    raise SystemExit(f"unknown scenario {scenario}")
PY

for scenario in internal fork deleted-fork api-error non-pr-issue; do
  "$NODE" "$tmpdir/run.js" "$tmpdir/action.js" "$scenario" > "$tmpdir/out-$scenario.json"
  "$PY" "$tmpdir/verify.py" "$tmpdir/out-$scenario.json" "$scenario"
  echo "ok   behavior: $scenario"
done

echo "all PR head checkout tests passed"
