#!/usr/bin/env bash
# Regression tests for the dsh review engine.
#
# Everything runs offline against test doubles in tests/fixtures: fake node,
# fake npm, fake dsh and fake gh. The GitHub wiring (input declarations, step
# gating, step order) is asserted by parsing the YAML textually, the same way
# tests/resolve-token-limits.sh does, so no third-party YAML parser is needed.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DSH_DIR="$ROOT/scripts/engines/dsh"
FIXTURES="$ROOT/tests/fixtures"
PY="${PYTHON:-python3}"
BASH_BIN="${BASH_BIN:-${BASH:-bash}}"
# Resolve to an absolute path now: several cases run with a restricted PATH
# that contains no `bash`, and a bare name would then fail to launch.
BASH_BIN="$(command -v "$BASH_BIN" || true)"
[ -n "$BASH_BIN" ] || { echo "FAIL: cannot resolve the bash interpreter" >&2; exit 1; }

if ! command -v node >/dev/null 2>&1; then
  echo "FAIL: node is required to run the dsh engine tests" >&2
  exit 1
fi

tmpdir="$(mktemp -d)"
cleanup() {
  rm -rf "$tmpdir"
  rm -rf /tmp/dsh-execution-output-test-*
  rm -rf /tmp/dsh-home-test-*
}
trap cleanup EXIT

failures=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; failures=$((failures + 1)); }

dump_context() {
  # The last command's captured output, so a CI failure is diagnosable.
  [ -s "$tmpdir/out" ] && { echo "    --- last output ---"; sed 's/^/    /' "$tmpdir/out" | tail -n 15; }
}
assert_eq() { # name expected actual
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (expected '$2', got '$3')"; dump_context; fi
}
assert_contains() { # name haystack needle
  case "$2" in
    *"$3"*) ok "$1" ;;
    *) bad "$1 (missing '$3')" ;;
  esac
}
assert_not_contains() { # name haystack needle
  case "$2" in
    *"$3"*) bad "$1 (unexpected '$3')" ;;
    *) ok "$1" ;;
  esac
}

# --- Sandbox --------------------------------------------------------------
# A minimal PATH holding only the tools the scripts use, so `command -v dsh`
# and `command -v npm` cannot accidentally find the developer's real tools.
# `fold`/`seq`/`base64` are additionally exercised by this harness itself (the
# wrapped-base64 case), so a missing one is a prerequisite error, not a puzzling
# assertion failure: check them up front.
for tool in base64 fold seq; do
  command -v "$tool" >/dev/null 2>&1 ||
    { echo "FAIL: $tool is required to run the dsh engine tests" >&2; exit 1; }
done
# Resolve sed before any test prepends a fake to PATH: the fake `sed` forwards
# the calls it does not fail deliberately, and must not assume /usr/bin/sed.
REAL_SED="$(command -v sed)"
mkdir -p "$tmpdir/tools" "$tmpdir/bin" "$tmpdir/home" "$tmpdir/workspace" "$tmpdir/empty"
for tool in tr grep head sed dirname mktemp cp mv mkdir rm chmod cat ln env bash sh wc tee find base64 fold seq true; do
  # `type -P` forces a PATH lookup: `command -v true` would return the shell
  # builtin's name, and a symlink to that is broken.
  src="$(type -P "$tool" 2>/dev/null || true)"
  [ -n "$src" ] && ln -sf "$src" "$tmpdir/tools/$tool"
done
ln -sf "$FIXTURES/fake-gh" "$tmpdir/bin/gh"
ln -sf "$FIXTURES/fake-npm" "$tmpdir/bin/npm"
# run.sh bounds both dsh invocations with `timeout` when it is on PATH; the
# double records the invocations and runs the command unchanged.
ln -sf "$FIXTURES/fake-timeout" "$tmpdir/bin/timeout"
# run.sh shells out to node for patch.mjs; use the real interpreter.
ln -sf "$(command -v node)" "$tmpdir/bin/node"

SANDBOX_PATH="$tmpdir/bin:$tmpdir/tools"
SANDBOX_HOME="$tmpdir/home"

new_out() { : > "$tmpdir/out"; }
read_out() { cat "$tmpdir/out" 2>/dev/null || true; }

# ==========================================================================
echo "== check-node.sh =="
# check-node.sh is builtin-only, so it can run with an empty PATH.
node_case() { # version expected
  local dir="$tmpdir/node-$1"
  mkdir -p "$dir"
  printf '#!/bin/sh\necho "%s"\n' "$1" > "$dir/node"
  chmod +x "$dir/node"
  : > "$tmpdir/gh_output"
  PATH="$dir" HOME="$SANDBOX_HOME" \
    FAKE_NODE_VERSION="$1" GITHUB_OUTPUT="$tmpdir/gh_output" GITHUB_PATH="$tmpdir/gh_path" \
    DSH_NODE_SEARCH_DIRS='' \
    "$BASH_BIN" "$DSH_DIR/check-node.sh" > "$tmpdir/out" 2>&1
  tr -d '\r' < "$tmpdir/gh_output" | grep -q '^node_ok=true$' && echo true || echo false
}
assert_eq "node 22.19.0 is too old" false "$(node_case v22.19.0)"
assert_eq "node 24.8.0 is too old" false "$(node_case v24.8.0)"
assert_eq "node 24.9.0 is accepted" true "$(node_case v24.9.0)"
assert_eq "node 25.1.0 is accepted" true "$(node_case v25.1.0)"

: > "$tmpdir/gh_output"
PATH="$tmpdir/empty" HOME="$SANDBOX_HOME" GITHUB_OUTPUT="$tmpdir/gh_output" \
  GITHUB_PATH="$tmpdir/gh_path" DSH_NODE_SEARCH_DIRS='' \
  "$BASH_BIN" "$DSH_DIR/check-node.sh" > "$tmpdir/out" 2>&1
assert_eq "no node anywhere -> node_ok=false" "node_ok=false" "$(tr -d '\r' < "$tmpdir/gh_output")"

# A node only in the nvm layout is found and its directory is exported. The
# search list is pinned to the nvm tree so a runner's own Homebrew/usr-local
# node cannot win the race and change which directory gets exported.
mkdir -p "$tmpdir/home/.nvm/versions/node/v24.10.0/bin"
printf '#!/bin/sh\necho v24.10.0\n' > "$tmpdir/home/.nvm/versions/node/v24.10.0/bin/node"
chmod +x "$tmpdir/home/.nvm/versions/node/v24.10.0/bin/node"
: > "$tmpdir/gh_output"; : > "$tmpdir/gh_path"
PATH="$tmpdir/empty" HOME="$tmpdir/home" GITHUB_OUTPUT="$tmpdir/gh_output" GITHUB_PATH="$tmpdir/gh_path" \
  DSH_NODE_SEARCH_DIRS="$tmpdir/home/.nvm/versions/node/*/bin" \
  "$BASH_BIN" "$DSH_DIR/check-node.sh" > "$tmpdir/out" 2>&1
assert_eq "nvm-installed node is found" "node_ok=true" "$(tr -d '\r' < "$tmpdir/gh_output")"
assert_contains "nvm node dir is added to GITHUB_PATH" "$(cat "$tmpdir/gh_path")" "$tmpdir/home/.nvm/versions/node/v24.10.0/bin"

# ==========================================================================
echo "== detect.sh =="
detect() { # dsh_version -> stdout path
  : > "$tmpdir/gh_output"
  PATH="$SANDBOX_PATH" HOME="$SANDBOX_HOME" DSH_VERSION="$1" GITHUB_OUTPUT="$tmpdir/gh_output" \
    "$BASH_BIN" "$DSH_DIR/detect.sh" > "$tmpdir/out" 2>&1
  sed -n 's/^dsh_path=//p' "$tmpdir/gh_output" | tail -1
}

assert_eq "detect: nothing installed" "" "$(detect '')"
assert_contains "detect: warns when nothing is found" "$(cat "$tmpdir/out")" "::warning::dsh CLI not found"

mkdir -p "$SANDBOX_HOME/.local/bin"
cp "$FIXTURES/fake-dsh" "$SANDBOX_HOME/.local/bin/dsh"
chmod +x "$SANDBOX_HOME/.local/bin/dsh"
export FAKE_DSH_VERSION="0.2.2-rc.1"

assert_eq "detect: finds ~/.local/bin/dsh" "$SANDBOX_HOME/.local/bin/dsh" "$(detect '')"
assert_eq "detect: any version accepted when unset" "$SANDBOX_HOME/.local/bin/dsh" "$(detect '')"
assert_eq "detect: matching dsh_version accepted" "$SANDBOX_HOME/.local/bin/dsh" "$(detect '0.2.2-rc.1')"
assert_eq "detect: mismatched dsh_version rejected" "" "$(detect '9.9.9')"
assert_contains "detect: mismatch is reported" "$(cat "$tmpdir/out")" "::notice::"

# Build metadata must validate; matching ignores it (semver precedence rules),
# so a preinstalled `1.2.3+build` matches either spelling of the request.
export FAKE_DSH_VERSION="1.2.3+build"
assert_eq "detect: build-metadata version accepted" "$SANDBOX_HOME/.local/bin/dsh" "$(detect '1.2.3+build')"
assert_eq "detect: build-metadata build matches the bare version" "$SANDBOX_HOME/.local/bin/dsh" "$(detect '1.2.3')"
export FAKE_DSH_VERSION="0.2.2-rc.1"

# --- version grammar (lib.sh) ----------------------------------------------
# normalize_version and is_valid_version must agree on the same grammar.
version_valid() { ( . "$DSH_DIR/lib.sh"; is_valid_version "$1" ) && echo yes || echo no; }
version_norm() { ( . "$DSH_DIR/lib.sh"; normalize_version "$1" ); }
assert_eq "lib: plain semver validates" yes "$(version_valid '1.2.3')"
assert_eq "lib: pre-release validates" yes "$(version_valid '0.2.2-rc.1')"
assert_eq "lib: build metadata validates" yes "$(version_valid '1.2.3+build')"
assert_eq "lib: pre-release plus build metadata validates" yes "$(version_valid '1.2.3-rc.1+build.5')"
assert_eq "lib: junk is rejected" no "$(version_valid '1.2.3 x')"
assert_eq "lib: npm spec is rejected" no "$(version_valid 'latest')"
assert_eq "lib: normalize drops build metadata" "1.2.3" "$(version_norm 'dsh 1.2.3+build (abcdef)')"
assert_eq "lib: normalize drops build metadata after a pre-release" \
  "1.2.3-rc.1" "$(version_norm '1.2.3-rc.1+build.5')"
assert_eq "lib: a validated version normalizes to a stable core version" "1.2.3" \
  "$(version_norm "$(version_norm 'v1.2.3+build')")"

# A broken binary must be skipped in favour of a later working one.
rm -rf "$SANDBOX_HOME/.local"
mkdir -p "$tmpdir/bin2" "$SANDBOX_HOME/.npm-global/bin"
printf '#!/bin/sh\nexit 7\n' > "$tmpdir/bin2/dsh"
chmod +x "$tmpdir/bin2/dsh"
cp "$FIXTURES/fake-dsh" "$SANDBOX_HOME/.npm-global/bin/dsh"
chmod +x "$SANDBOX_HOME/.npm-global/bin/dsh"
: > "$tmpdir/gh_output"
PATH="$tmpdir/bin2:$SANDBOX_PATH" HOME="$SANDBOX_HOME" DSH_VERSION='' GITHUB_OUTPUT="$tmpdir/gh_output" \
  "$BASH_BIN" "$DSH_DIR/detect.sh" > "$tmpdir/out" 2>&1
assert_eq "detect: skips a dsh that fails --version" "$SANDBOX_HOME/.npm-global/bin/dsh" \
  "$(sed -n 's/^dsh_path=//p' "$tmpdir/gh_output" | tail -1)"
rm -rf "$tmpdir/bin2" "$SANDBOX_HOME/.npm-global"

# The action's own tool cache is a candidate too.
rm -rf "$SANDBOX_HOME/.local"
CACHE="$tmpdir/toolcache/gatellm-code-review/dsh/0.2.2-rc.1/node_modules/.bin"
mkdir -p "$CACHE"
cp "$FIXTURES/fake-dsh" "$CACHE/dsh"
chmod +x "$CACHE/dsh"
: > "$tmpdir/gh_output"
PATH="$SANDBOX_PATH" HOME="$SANDBOX_HOME" RUNNER_TOOL_CACHE="$tmpdir/toolcache" DSH_VERSION='' \
  GITHUB_OUTPUT="$tmpdir/gh_output" "$BASH_BIN" "$DSH_DIR/detect.sh" > "$tmpdir/out" 2>&1
assert_eq "detect: finds the action tool cache" "$CACHE/dsh" \
  "$(sed -n 's/^dsh_path=//p' "$tmpdir/gh_output" | tail -1)"

# Invalid input is rejected loudly.
: > "$tmpdir/gh_output"
PATH="$SANDBOX_PATH" HOME="$SANDBOX_HOME" DSH_VERSION='1.0; rm -rf /' GITHUB_OUTPUT="$tmpdir/gh_output" \
  "$BASH_BIN" "$DSH_DIR/detect.sh" > "$tmpdir/out" 2>&1
assert_eq "detect: rejects an invalid dsh_version" 1 "$?"

# ==========================================================================
echo "== install.sh =="
install_run() { # dsh_version [extra env...]
  : > "$tmpdir/gh_output"; : > "$tmpdir/npm.log"
  : > "$tmpdir/out"
  local version="$1"; shift
  env PATH="$SANDBOX_PATH" HOME="$SANDBOX_HOME" RUNNER_TOOL_CACHE="$tmpdir/toolcache" \
    DSH_VERSION="$version" GITHUB_OUTPUT="$tmpdir/gh_output" FAKE_NPM_LOG="$tmpdir/npm.log" \
    FAKE_NPM_GLOBAL_BIN="$SANDBOX_HOME/.local/bin" "$@" \
    "$BASH_BIN" "$DSH_DIR/install.sh" > "$tmpdir/out" 2>&1
  echo $?
}
installed_path() { sed -n 's/^dsh_path=//p' "$tmpdir/gh_output" | tail -1; }

rm -rf "$tmpdir/toolcache" "$SANDBOX_HOME/.local" "$SANDBOX_HOME/.npm-global"
status="$(install_run '')"
assert_eq "install: empty dsh_version installs the pinned default" 0 "$status"
assert_contains "install: uses the DEFAULT_VERSION pin" "$(cat "$tmpdir/npm.log")" "@deepseek-ai/dsh@0.2.2-rc.1"
assert_eq "install: global flag is used first" 1 "$(grep -c 'npm install -g' "$tmpdir/npm.log")"
assert_eq "install: path comes from the global bin" "$SANDBOX_HOME/.local/bin/dsh" "$(installed_path)"

rm -rf "$SANDBOX_HOME/.local" "$tmpdir/toolcache"
status="$(install_run '0.2.1' FAKE_NPM_GLOBAL_EXIT=1)"
assert_eq "install: falls back successfully when -g fails" 0 "$status"
assert_contains "install: fallback uses --prefix" "$(cat "$tmpdir/npm.log")" "--prefix"
assert_eq "install: fallback path is inside the tool cache" \
  "$tmpdir/toolcache/gatellm-code-review/dsh/0.2.1/node_modules/.bin/dsh" "$(installed_path)"

rm -rf "$SANDBOX_HOME/.local" "$tmpdir/toolcache"
status="$(install_run '' FAKE_NPM_GLOBAL_EXIT=1 FAKE_NPM_PREFIX_EXIT=1)"
assert_eq "install: fails when every attempt fails" 1 "$status"
assert_contains "install: failure is an ::error::" "$(cat "$tmpdir/out")" "::error::"

rm -rf "$SANDBOX_HOME/.local" "$tmpdir/toolcache"
status="$(install_run '' FAKE_NPM_SKIP_WRITE=1)"
assert_eq "install: fails when no binary appears" 1 "$status"

# Build metadata must install the same version detection matches: npm gets the
# normalized form, never a `+build` spelling the registry may not publish.
rm -rf "$SANDBOX_HOME/.local" "$tmpdir/toolcache"
status="$(install_run '0.2.1+build')"
assert_eq "install: build metadata is accepted" 0 "$status"
assert_contains "install: npm receives the normalized version" "$(cat "$tmpdir/npm.log")" "@deepseek-ai/dsh@0.2.1"
assert_not_contains "install: npm never receives build metadata" "$(cat "$tmpdir/npm.log")" "+build"

status="$(install_run 'not a version')"
assert_eq "install: rejects an invalid version" 1 "$status"
assert_eq "install: invalid version never reaches npm" 0 "$(grep -c '@deepseek-ai/dsh' "$tmpdir/npm.log" || true)"

# Without npm, fail early with an accurate message instead of blaming the tool
# cache. The tools-only PATH has bash's helpers but no npm (and no dsh).
: > "$tmpdir/gh_output"; : > "$tmpdir/out"
env PATH="$tmpdir/tools" HOME="$SANDBOX_HOME" RUNNER_TOOL_CACHE="$tmpdir/toolcache" \
  DSH_VERSION='' GITHUB_OUTPUT="$tmpdir/gh_output" \
  "$BASH_BIN" "$DSH_DIR/install.sh" > "$tmpdir/out" 2>&1
assert_eq "install: missing npm fails" 1 "$?"
assert_contains "install: missing npm is named in the error" "$(cat "$tmpdir/out")" "npm is required"
assert_not_contains "install: missing npm does not blame the tool cache" \
  "$(cat "$tmpdir/out")" "npm install into the action tool cache failed"

# ==========================================================================
echo "== patch.mjs =="
make_patch() { # out file, then assignments for node
  local out="$1"; shift
  env DSH_PATCH_FILE="$out" "$@" node "$DSH_DIR/patch.mjs" 2>&1
}

PATCH="$tmpdir/patch/review.patch.yml"
rm -rf "$tmpdir/patch"
out="$(make_patch "$PATCH" MODEL='deepseek-v4-pro[1m]' ANTHROPIC_BASE_URL='https://gw.example/v1' \
  CLAUDE_CODE_MAX_CONTEXT_TOKENS=1000000 CLAUDE_CODE_MAX_OUTPUT_TOKENS=64000)"
assert_contains "patch: [1m] is stripped" "$(cat "$PATCH")" '"model": "deepseek-v4-pro"'
assert_not_contains "patch: no [1m] left behind" "$(cat "$PATCH")" 'deepseek-v4-pro[1m]'
assert_contains "patch: targets agent-default-model" "$(cat "$PATCH")" '"id": "agent-default-model"'
assert_contains "patch: targets llm-pi-ai" "$(cat "$PATCH")" '"id": "llm-pi-ai"'
assert_contains "patch: uses anthropic-messages" "$(cat "$PATCH")" '"api": "anthropic-messages"'
# dsh appends /v1/messages, so a trailing /v1 must be removed.
assert_contains "patch: strips a trailing /v1 from baseURL" "$(cat "$PATCH")" '"baseURL": "https://gw.example"'
assert_contains "patch: numeric contextWindow" "$(cat "$PATCH")" '"contextWindow": 1000000'
assert_contains "patch: numeric maxTokens" "$(cat "$PATCH")" '"maxTokens": 64000'
assert_contains "patch: references the key by name" "$(cat "$PATCH")" '"apiKeyEnv": "GATELLM_REVIEW_API_KEY"'
assert_contains "patch: prints a summary" "$out" "provider=gatellm-review"

make_patch "$PATCH" MODEL='m' ANTHROPIC_BASE_URL='' > /dev/null 2>&1
assert_contains "patch: empty baseURL falls back to the public API" \
  "$(cat "$PATCH")" '"baseURL": "https://api.anthropic.com"'

make_patch "$PATCH" MODEL='m' ANTHROPIC_BASE_URL='https://gw.example/v1/' > /dev/null 2>&1
assert_contains "patch: handles a trailing slash before /v1" \
  "$(cat "$PATCH")" '"baseURL": "https://gw.example"'

# Only a *trailing* /v1 segment is stripped. A /v1 followed by a path segment
# is part of the gateway's base path and must survive untouched, otherwise the
# request would land on the wrong URL.
make_patch "$PATCH" MODEL='m' ANTHROPIC_BASE_URL='https://gw.example/v1/tenant' > /dev/null 2>&1
assert_contains "patch: keeps /v1 when a path segment follows it" \
  "$(cat "$PATCH")" '"baseURL": "https://gw.example/v1/tenant"'

make_patch "$PATCH" MODEL='m' ANTHROPIC_BASE_URL='https://gw.example/' > /dev/null 2>&1
assert_contains "patch: strips a lone trailing slash" \
  "$(cat "$PATCH")" '"baseURL": "https://gw.example"'

# --- patch shape is pinned to the version it was verified against -----------
# The overlay relies on `config` being a full-line replacement (not a deep
# merge) and on the two plugin ids below, both verified against this version
# only. Pinning the version and the emitted shape here means a dsh bump cannot
# change that assumption without a deliberate edit to this test.
assert_eq "patch: DEFAULT_VERSION is the version the schema was verified against" \
  "0.2.2-rc.1" "$(tr -d '[:space:]' < "$DSH_DIR/DEFAULT_VERSION")"
make_patch "$PATCH" MODEL='m' ANTHROPIC_BASE_URL='' > /dev/null 2>&1
assert_eq "patch: emits exactly two plugin layers" 2 \
  "$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).length)' "$PATCH")"
assert_eq "patch: agent-default-model config is exactly provider+model" "provider,model" \
  "$(node -e 'const p=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); console.log(Object.keys(p[0].config).join(","))' "$PATCH")"
assert_eq "patch: llm-pi-ai config is exactly providers" "providers" \
  "$(node -e 'const p=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); console.log(Object.keys(p[1].config).join(","))' "$PATCH")"

# The secret must never be written to disk.
make_patch "$PATCH" MODEL='m' ANTHROPIC_API_KEY='sk-secret-value-123' \
  GATELLM_REVIEW_API_KEY='sk-secret-value-123' > /dev/null 2>&1
assert_eq "patch: the API key never reaches the file" 0 \
  "$(grep -rl 'sk-secret-value-123' "$tmpdir/patch" 2>/dev/null | wc -l | tr -d ' ')"

out="$(make_patch "$PATCH" MODEL='')"
assert_contains "patch: an empty model is rejected" "$out" "::error::MODEL is required"

# ==========================================================================
echo "== compose.sh =="
compose() { # role mode
  ROLE="$1" MODE="$2" REPO='o/r' PR_NUMBER='7' USER_REQUEST='' \
    REVIEW_LANGUAGE='Japanese' REVIEW_PROMPT='REVIEW-BODY' \
    "$BASH_BIN" "$ROOT/scripts/prompt/compose.sh"
}
single="$(compose review single)"
assert_contains "compose: review has the repo" "$single" "REPO: o/r"
assert_contains "compose: review loads the previous review" "$single" "Load your last review comment"
assert_contains "compose: review carries the language" "$single" "MUST be written in Japanese"
assert_contains "compose: review carries the caller prompt" "$single" "REVIEW-BODY"
assert_contains "compose: review posts with gh pr comment" "$single" "gh pr comment"
assert_contains "compose: single mode carries the collapse marker" "$single" "<!-- gatellm-code-review:dsh -->"

multi="$(compose review multi)"
assert_contains "compose: multi says not to post" "$multi" "Do NOT post any comment"
assert_contains "compose: multi writes the output file itself" "$multi" "./claude-review-output.md"
assert_not_contains "compose: multi does not post through gh pr comment" "$multi" "leave your review as a comment"

summary="$(compose summarize multi)"
assert_contains "compose: summary reads the reviews" "$summary" "./claude-reviews/"
assert_contains "compose: summary applies the caller guidelines" "$summary" "<review-guidelines>"
assert_contains "compose: summary posts exactly one comment" "$summary" "exactly one"
assert_contains "compose: summary carries the marker" "$summary" "<!-- gatellm-code-review:summary:"

# User input must stay inert text.
injected="$(ROLE=review MODE=single REPO='o/r' PR_NUMBER='7' REVIEW_PROMPT='x' \
  USER_REQUEST='$(touch /tmp/dsh-pwned) and `touch /tmp/dsh-pwned2`' \
  "$BASH_BIN" "$ROOT/scripts/prompt/compose.sh")"
assert_contains "compose: command substitution stays literal" "$injected" '$(touch /tmp/dsh-pwned)'
if [ -e /tmp/dsh-pwned ] || [ -e /tmp/dsh-pwned2 ]; then
  bad "compose: user input was executed"
  rm -f /tmp/dsh-pwned /tmp/dsh-pwned2
else
  ok "compose: user input was not executed"
fi

# ==========================================================================
echo "== run.sh =="
run_case() { # slug [extra env...]
  local slug="$1"; shift
  : > "$tmpdir/argv"; : > "$tmpdir/env"; : > "$tmpdir/run_gh_output"
  env PATH="$SANDBOX_PATH" HOME="$SANDBOX_HOME" GITHUB_OUTPUT="$tmpdir/run_gh_output" \
    ROLE=review MODE=single MODEL='deepseek-v4-pro' REPO='o/r' PR_NUMBER='7' \
    USER_REQUEST='' REVIEW_LANGUAGE='English' REVIEW_PROMPT='do the thing' \
    ANTHROPIC_BASE_URL='' ANTHROPIC_API_KEY='sk-test' GH_TOKEN='ghs_test' \
    CLAUDE_CODE_MAX_CONTEXT_TOKENS=1000000 CLAUDE_CODE_MAX_OUTPUT_TOKENS=64000 \
    DSH_BIN="$FIXTURES/fake-dsh" LOG_SLUG="$slug" \
    GITHUB_WORKSPACE="$tmpdir/workspace" GITHUB_RUN_ID='1' GITHUB_RUN_ATTEMPT='1' \
    FAKE_DSH_ARGV_FILE="$tmpdir/argv" FAKE_DSH_ENV_FILE="$tmpdir/env" \
    "$@" \
    "$BASH_BIN" "$DSH_DIR/run.sh" > "$tmpdir/out" 2>&1
  echo $?
}

status="$(run_case test-pass)"
assert_eq "run: exits with dsh's status" 0 "$status"
assert_contains "run: a normal run reports that it was not skipped" \
  "$(cat "$tmpdir/run_gh_output")" "skipped=false"
assert_eq "run: profile + headless + patch + prompt" "#argc=5" "$(sed -n '1p' "$tmpdir/argv")"
assert_eq "run: first arg is --profile" "--profile" "$(sed -n '2p' "$tmpdir/argv")"
assert_eq "run: second arg is headless" "headless" "$(sed -n '3p' "$tmpdir/argv")"
assert_eq "run: third arg is --patch" "--patch" "$(sed -n '4p' "$tmpdir/argv")"
assert_contains "run: fourth arg is the patch file" "$(sed -n '5p' "$tmpdir/argv")" "review.patch.yml"
assert_contains "run: the prompt is the last argv element" "$(tail -n +6 "$tmpdir/argv")" "do the thing"
assert_contains "run: danger-full-access is exported" "$(cat "$tmpdir/env")" "DSH_PERMISSION_MODE=danger-full-access"
assert_contains "run: telemetry is disabled" "$(cat "$tmpdir/env")" "DSH_TELEMETRY_DISABLED=1"
assert_contains "run: the key is exposed to dsh" "$(cat "$tmpdir/env")" "GATELLM_REVIEW_API_KEY=sk-test"
assert_contains "run: DSH_HOME is isolated under /tmp" "$(cat "$tmpdir/env")" "DSH_HOME=/tmp/dsh-home-test-pass-"
assert_contains "run: dsh runs from the workspace" "$(cat "$tmpdir/env")" "PWD=$tmpdir/workspace"

status="$(run_case test-fail FAKE_DSH_EXIT=3)"
assert_eq "run: a failed turn keeps dsh's exit code" 3 "$status"

# A stalled turn must not pin a self-hosted runner: both invocations go through
# `timeout` when the runner has it (the test double records each call). `-k` is
# passed too, so a process that ignores SIGTERM is still killed.
: > "$tmpdir/timeout.log"
status="$(run_case test-timeout FAKE_TIMEOUT_LOG="$tmpdir/timeout.log")"
assert_eq "run: a timeout-wrapped run succeeds" 0 "$status"
assert_eq "run: the probe and the turn both go through timeout" 2 \
  "$(grep -c 'fake-dsh' "$tmpdir/timeout.log" || true)"
assert_contains "run: the probe uses the short timeout" \
  "$(grep 'fake-dsh' "$tmpdir/timeout.log" | sed -n '1p')" "timeout 120 kill=30 fake-dsh"
assert_contains "run: the turn uses the long timeout" \
  "$(grep 'fake-dsh' "$tmpdir/timeout.log" | sed -n '2p')" "timeout 3600 kill=30 fake-dsh"

: > "$tmpdir/timeout.log"
status="$(run_case test-timeout-custom DSH_TURN_TIMEOUT=42 FAKE_TIMEOUT_LOG="$tmpdir/timeout.log")"
assert_eq "run: a custom turn timeout still succeeds" 0 "$status"
assert_contains "run: DSH_TURN_TIMEOUT overrides the turn timeout" \
  "$(grep 'fake-dsh' "$tmpdir/timeout.log" | sed -n '2p')" "timeout 42 kill=30 fake-dsh"

: > "$tmpdir/timeout.log"
status="$(run_case test-timeout-kill DSH_KILL_AFTER=5 FAKE_TIMEOUT_LOG="$tmpdir/timeout.log")"
assert_eq "run: a custom kill grace still succeeds" 0 "$status"
assert_contains "run: DSH_KILL_AFTER overrides the SIGKILL grace" \
  "$(grep 'fake-dsh' "$tmpdir/timeout.log" | sed -n '2p')" "kill=5 fake-dsh"

: > "$tmpdir/timeout.log"
status="$(run_case test-timeout-invalid DSH_TURN_TIMEOUT=abc FAKE_TIMEOUT_LOG="$tmpdir/timeout.log")"
assert_eq "run: an invalid turn timeout still succeeds" 0 "$status"
assert_contains "run: an invalid DSH_TURN_TIMEOUT falls back to the default" \
  "$(grep 'fake-dsh' "$tmpdir/timeout.log" | sed -n '2p')" "timeout 3600 kill=30 fake-dsh"

# The --dump-config probe is diagnostic only: its body is collected, and a
# failing probe must not change the turn's outcome.
status="$(run_case test-dump-body FAKE_DSH_DUMP_CONFIG='apiKeyEnv: GATELLM_REVIEW_API_KEY')"
assert_eq "run: a config probe still succeeds" 0 "$status"
assert_contains "run: the probe body is collected" \
  "$(cat /tmp/dsh-execution-output-test-dump-body-1-attempt1/dump-config.txt 2>/dev/null)" "apiKeyEnv"
status="$(run_case test-dump-fail FAKE_DSH_DUMP_CONFIG_EXIT=2)"
assert_eq "run: a failing config probe does not fail the turn" 0 "$status"

: > "$tmpdir/step_summary"
status="$(run_case test-fork FAKE_GH_CROSS_REPO=true GITHUB_STEP_SUMMARY="$tmpdir/step_summary")"
assert_eq "run: a fork PR is skipped successfully" 0 "$status"
assert_contains "run: the fork skip is a notice" "$(cat "$tmpdir/out")" "::notice::"
assert_contains "run: the fork skip is recorded in the step summary" \
  "$(cat "$tmpdir/step_summary")" "dsh review skipped"
# The workflow must be able to tell a skip apart from a failure so it does not
# package a "no output" placeholder for a PR the engine refused to read.
assert_contains "run: a fork skip reports skipped=true to the workflow" \
  "$(cat "$tmpdir/run_gh_output")" "skipped=true"
if [ -s "$tmpdir/argv" ]; then
  bad "run: dsh must not be invoked for a fork PR"
else
  ok "run: dsh is not invoked for a fork PR"
fi

# Only an exact `false` may proceed: an unexpected value must fail closed.
status="$(run_case test-fork-null FAKE_GH_CROSS_REPO=null)"
assert_eq "run: an unexpected isCrossRepository value fails closed" 1 "$status"
assert_contains "run: the unexpected value is named" "$(cat "$tmpdir/out")" "instead of true or false"
if [ -s "$tmpdir/argv" ]; then
  bad "run: dsh must not be invoked for an unevaluable fork check"
else
  ok "run: dsh is not invoked for an unevaluable fork check"
fi

status="$(run_case test-ghfail FAKE_GH_EXIT=1)"
assert_eq "run: an unevaluable fork check fails closed" 1 "$status"

# The fork guard needs gh; a runner without it must say so up front.
status="$(run_case test-nogh PATH="$tmpdir/tools")"
assert_eq "run: a missing gh fails closed" 1 "$status"
assert_contains "run: a missing gh is named in the error" "$(cat "$tmpdir/out")" "GitHub CLI (gh)"

status="$(run_case test-no-bin DSH_BIN='')"
assert_eq "run: a missing DSH_BIN fails" 1 "$status"

# Multi mode: the model writes the output file itself (claude-code parity).
outfile="$tmpdir/multi-out.md"
rm -f "$outfile"
status="$(run_case test-multi MODE=multi OUTPUT_FILE="$outfile" \
  FAKE_DSH_WRITE_FILE="$outfile" FAKE_DSH_WRITE_CONTENT='REVIEW OUTPUT' FAKE_DSH_STDOUT='STDOUT NOISE')"
assert_eq "run: multi review succeeds" 0 "$status"
assert_eq "run: multi review uses the file the model wrote" "REVIEW OUTPUT" "$(cat "$outfile" 2>/dev/null)"
assert_not_contains "run: the file wins over noisy stdout" "$(cat "$outfile" 2>/dev/null)" "STDOUT NOISE"
# The body must come from the real invocation, not the --dump-config probe:
# fake-dsh performs no run side effect during that probe, so the absence of the
# fallback warning proves the file was written by the review turn itself.
assert_not_contains "run: the multi body does not come from the stdout fallback" \
  "$(cat "$tmpdir/out")" "falling back to its stdout"

# Fallback: if the model ignored the instruction, stdout is used but announced.
rm -f "$outfile"
status="$(run_case test-multi-stdout MODE=multi OUTPUT_FILE="$outfile" FAKE_DSH_STDOUT='STDOUT REVIEW')"
assert_eq "run: multi review still succeeds from stdout" 0 "$status"
assert_eq "run: stdout fallback writes the output file" "STDOUT REVIEW" "$(cat "$outfile" 2>/dev/null)"
assert_contains "run: the stdout fallback is announced" "$(cat "$tmpdir/out")" "falling back to its stdout"

rm -f "$outfile"
status="$(run_case test-multi-empty MODE=multi OUTPUT_FILE="$outfile")"
assert_eq "run: empty output still succeeds" 0 "$status"
if [ -e "$outfile" ]; then
  bad "run: empty output must not create the file"
else
  ok "run: empty output leaves the file unwritten"
fi

# Credentials must be scrubbed from the diagnostics that get uploaded, and from
# the stderr echo that goes into the workflow log.
status="$(run_case test-secret FAKE_DSH_STDOUT='stdout sk-test and ghs_test' \
  FAKE_DSH_STDERR='stderr sk-test and ghs_test')"
assert_eq "run: a run whose output echoes secrets succeeds" 0 "$status"
log_dir="/tmp/dsh-execution-output-test-secret-1-attempt1"
assert_eq "run: the collected diagnostics no longer contain the gateway key" 0 \
  "$(grep -rl 'sk-test' "$log_dir" 2>/dev/null | wc -l | tr -d ' ')"
assert_eq "run: the collected diagnostics no longer contain the GitHub token" 0 \
  "$(grep -rl 'ghs_test' "$log_dir" 2>/dev/null | wc -l | tr -d ' ')"
assert_contains "run: the redaction marker is in stdout and stderr" \
  "$(cat "$log_dir/final.md" "$log_dir/stderr.log" 2>/dev/null)" "***REDACTED***"
assert_not_contains "run: the workflow log echo is redacted too" "$(cat "$tmpdir/out")" "sk-test"

# Encoded forms: a tool that prints `env | base64` must not survive either.
b64_key="$(printf '%s' 'sk-test' | base64 | tr -d '\r\n')"
status="$(run_case test-secret-b64 FAKE_DSH_STDERR="encoded $b64_key")"
assert_eq "run: a run that echoes a base64-encoded secret succeeds" 0 "$status"
b64_log="/tmp/dsh-execution-output-test-secret-b64-1-attempt1"
assert_eq "run: the collected diagnostics no longer contain the base64 form" 0 \
  "$(grep -rlF "$b64_key" "$b64_log" 2>/dev/null | wc -l | tr -d ' ')"
assert_contains "run: the base64 form is replaced by the marker" \
  "$(cat "$b64_log/stderr.log" 2>/dev/null)" "***REDACTED***"

# GNU base64 wraps at 76 columns; each wrapped line must still be scrubbed.
long_key="sk-ant-$(printf 'a%.0s' $(seq 1 120))"
wrapped="$(printf '%s' "$long_key" | base64 | fold -w 76)"
status="$(run_case test-secret-wrap ANTHROPIC_API_KEY="$long_key" FAKE_DSH_STDERR="$wrapped")"
assert_eq "run: a run that echoes a wrapped base64 secret succeeds" 0 "$status"
wrap_log="/tmp/dsh-execution-output-test-secret-wrap-1-attempt1"
wrap_first="$(printf '%s\n' "$wrapped" | head -1)"
assert_eq "run: the wrapped base64 form no longer leaks" 0 \
  "$(grep -rlF "$wrap_first" "$wrap_log" 2>/dev/null | wc -l | tr -d ' ')"
assert_contains "run: the wrapped base64 form is replaced by the marker" \
  "$(cat "$wrap_log/stderr.log" 2>/dev/null)" "***REDACTED***"

# A failed scrub must never be silent: the file cannot be proven clean, so it is
# removed from the upload and the failure is announced in the job log. The fake
# sed fails only the rewrite pass (the escape pass has no -e), so this exercises
# the per-file branch; the assertions below key on its own wording, which the
# scrubber-build branch never prints.
mkdir -p "$tmpdir/badsed"
printf '#!/bin/sh\nfor a in "$@"; do [ "$a" = "-e" ] && exit 1; done\nexec "$REAL_SED" "$@"\n' \
  > "$tmpdir/badsed/sed"
chmod +x "$tmpdir/badsed/sed"
status="$(run_case test-redact-fail PATH="$tmpdir/badsed:$SANDBOX_PATH" REAL_SED="$REAL_SED")"
assert_eq "run: an unscrubbable diagnostics file does not fail the turn" 0 "$status"
# Pin the per-file branch specifically: the generic "Could not redact
# credentials" prefix is also printed when the scrubber cannot be built at all.
assert_contains "run: the per-file redaction failure is announced" \
  "$(cat "$tmpdir/out")" "removed it from the published diagnostics"
assert_not_contains "run: a per-file failure does not block the whole upload" \
  "$(cat "$tmpdir/out")" "withholding all dsh diagnostics"
bad_log="/tmp/dsh-execution-output-test-redact-fail-1-attempt1"
if [ -e "$bad_log/stderr.log" ] || [ -e "$bad_log/dump-config.txt" ] || [ -e "$bad_log/final.md" ]; then
  bad "run: an unscrubbable file must not be left in the upload directory"
else
  ok "run: an unscrubbable file is removed before upload"
fi
rm -rf "$tmpdir/badsed"

# The other failure branch: if the scrubber itself cannot be built (here: sed
# fails even on the escape pass), nothing at all is published and the message
# must not be the per-file one.
mkdir -p "$tmpdir/nosed"
printf '#!/bin/sh\nexit 1\n' > "$tmpdir/nosed/sed"
chmod +x "$tmpdir/nosed/sed"
status="$(run_case test-redact-nopattern PATH="$tmpdir/nosed:$SANDBOX_PATH")"
assert_eq "run: an unusable scrubber does not fail the turn" 0 "$status"
assert_contains "run: a scrubber-build failure is announced" \
  "$(cat "$tmpdir/out")" "failed to escape a scrubber pattern"
assert_not_contains "run: a scrubber-build failure is not reported as per-file" \
  "$(cat "$tmpdir/out")" "removed it from the published diagnostics"
nopattern_log="/tmp/dsh-execution-output-test-redact-nopattern-1-attempt1"
if [ -e "$nopattern_log/stderr.log" ] || [ -e "$nopattern_log/dump-config.txt" ] || [ -e "$nopattern_log/final.md" ]; then
  bad "run: a scrubber-build failure must not publish any diagnostics"
else
  ok "run: a scrubber-build failure publishes no diagnostics"
fi
rm -rf "$tmpdir/nosed"

# If a file can be neither scrubbed nor deleted, nothing at all is published:
# the upload directory stays empty instead of shipping the unscrubbed file.
mkdir -p "$tmpdir/badboth"
printf '#!/bin/sh\nfor a in "$@"; do [ "$a" = "-e" ] && exit 1; done\nexec "$REAL_SED" "$@"\n' \
  > "$tmpdir/badboth/sed"
printf '#!/bin/sh\nexit 1\n' > "$tmpdir/badboth/rm"
chmod +x "$tmpdir/badboth/sed" "$tmpdir/badboth/rm"
status="$(run_case test-redact-blocked PATH="$tmpdir/badboth:$SANDBOX_PATH" REAL_SED="$REAL_SED")"
assert_eq "run: an unscrubbable, undeletable file does not fail the turn" 0 "$status"
assert_contains "run: withholding the diagnostics is announced" \
  "$(cat "$tmpdir/out")" "withholding all dsh diagnostics"
blocked_log="/tmp/dsh-execution-output-test-redact-blocked-1-attempt1"
if [ -e "$blocked_log/stderr.log" ] || [ -e "$blocked_log/dump-config.txt" ] || [ -e "$blocked_log/final.md" ]; then
  bad "run: a blocked run must not publish any diagnostics"
else
  ok "run: a blocked run publishes no diagnostics"
fi
rm -rf "$tmpdir/badboth"

# The isolated harness home must not survive the run.
assert_eq "run: DSH_HOME is removed on exit" 0 \
  "$(ls -d /tmp/dsh-home-test-pass-* 2>/dev/null | wc -l | tr -d ' ')"

big="$(printf 'x%.0s' $(seq 1 130000))"
status="$(run_case test-big REVIEW_PROMPT="$big")"
assert_eq "run: an oversized prompt fails" 1 "$status"
assert_contains "run: the oversized prompt explains the limit" "$(cat "$tmpdir/out")" "MAX_ARG_STRLEN"

# --- comment collection: parts stitched in order, gaps fail ----------------
COLLECT="$ROOT/scripts/collect-review-comments.py"
collect_dir="$tmpdir/collect-ok"
printf '%s\n' \
  '{"body":"<!-- gatellm-code-review:multi:123:1:model-b:2/2 -->\nSECOND"}' \
  '{"body":"<!-- gatellm-code-review:multi:123:1:model-b:1/2 -->\nFIRST"}' \
  '{"body":"<!-- gatellm-code-review:multi:123:1:model-a -->\nONLY"}' \
  | "$PY" "$COLLECT" "$collect_dir" > "$tmpdir/out" 2>&1
assert_eq "collect: out-of-order parts are accepted" 0 "$?"
assert_eq "collect: parts are stitched in numeric order" "FIRSTSECOND" \
  "$(cat "$collect_dir/model-b.md")"
assert_eq "collect: a single-part review keeps its body" "ONLY" \
  "$(cat "$collect_dir/model-a.md")"
printf '%s\n' \
  '{"body":"<!-- gatellm-code-review:multi:123:model-d -->\nOLD"}' \
  | "$PY" "$COLLECT" "$collect_dir" > "$tmpdir/out" 2>&1
if [ -e "$collect_dir/model-d.md" ]; then
  bad "collect: an attempt-less marker must be ignored"
else
  ok "collect: an attempt-less marker is ignored"
fi

collect_dir="$tmpdir/collect-gap"
printf '%s\n' \
  '{"body":"<!-- gatellm-code-review:multi:123:1:model-c:1/3 -->\nFIRST"}' \
  '{"body":"<!-- gatellm-code-review:multi:123:1:model-c:3/3 -->\nTHIRD"}' \
  | "$PY" "$COLLECT" "$collect_dir" > "$tmpdir/out" 2>&1
assert_eq "collect: a missing middle part fails the step" 1 "$?"
assert_contains "collect: the gap is reported" "$(cat "$tmpdir/out")" \
  "missing review part(s) for model-c at attempt 1: 2"
if [ -e "$collect_dir/model-c.md" ]; then
  bad "collect: a truncated review must not be written"
else
  ok "collect: a truncated review is not written"
fi

# A re-run reposts a leg at a higher attempt; only that attempt may be used.
printf '%s\n' \
  '{"body":"<!-- gatellm-code-review:multi:123:1:model-e:2/2 -->\nOLD-TWO"}' \
  '{"body":"<!-- gatellm-code-review:multi:123:1:model-e:1/2 -->\nOLD-ONE"}' \
  '{"body":"<!-- gatellm-code-review:multi:123:2:model-e:1/1 -->\nNEW"}' \
  | "$PY" "$COLLECT" "$collect_dir" > "$tmpdir/out" 2>&1
assert_eq "collect: a re-run leg is accepted" 0 "$?"
assert_eq "collect: the highest attempt wins without mixing parts" "NEW" \
  "$(cat "$collect_dir/model-e.md")"

# A newer attempt with a gap fails rather than falling back to a stale review.
printf '%s\n' \
  '{"body":"<!-- gatellm-code-review:multi:123:1:model-g:1/2 -->\nOLD-ONE"}' \
  '{"body":"<!-- gatellm-code-review:multi:123:1:model-g:2/2 -->\nOLD-TWO"}' \
  '{"body":"<!-- gatellm-code-review:multi:123:2:model-g:1/2 -->\nNEW-ONE"}' \
  | "$PY" "$COLLECT" "$collect_dir" > "$tmpdir/out" 2>&1
assert_eq "collect: an incomplete newest attempt fails" 1 "$?"
assert_contains "collect: the newer attempt gap is reported" "$(cat "$tmpdir/out")" \
  "missing review part(s) for model-g at attempt 2: 2"
if [ -e "$collect_dir/model-g.md" ]; then
  bad "collect: a stale attempt must not be written"
else
  ok "collect: a stale attempt is not written"
fi

# A post interrupted after part 2/3 must fail even though the observed max is 2.
printf '%s\n' \
  '{"body":"<!-- gatellm-code-review:multi:123:1:model-f:1/3 -->\nFIRST"}' \
  '{"body":"<!-- gatellm-code-review:multi:123:1:model-f:2/3 -->\nSECOND"}' \
  | "$PY" "$COLLECT" "$collect_dir" > "$tmpdir/out" 2>&1
assert_eq "collect: a declared total that was not reached fails" 1 "$?"
assert_contains "collect: the unposted tail is reported" "$(cat "$tmpdir/out")" \
  "missing review part(s) for model-f at attempt 1: 3"

printf '%s\n' \
  '{"body":"<!-- gatellm-code-review:multi:123:1:model-h:1001/1001 -->\nHUGE"}' \
  | "$PY" "$COLLECT" "$collect_dir" > "$tmpdir/out" 2>&1
assert_eq "collect: an out-of-range part marker fails" 1 "$?"
assert_contains "collect: the invalid marker is reported" "$(cat "$tmpdir/out")" \
  "invalid review part marker for model-h"

printf '%s\n' 'not json' \
  | "$PY" "$COLLECT" "$collect_dir" > "$tmpdir/out" 2>&1
assert_eq "collect: a non-JSON input line fails" 1 "$?"
assert_contains "collect: the bad line is reported" "$(cat "$tmpdir/out")" \
  "cannot parse a review-comment line"

printf '%s\n' '{"body":null}' \
  | "$PY" "$COLLECT" "$collect_dir" > "$tmpdir/out" 2>&1
assert_eq "collect: a non-string body fails" 1 "$?"
assert_contains "collect: the non-string body is reported" "$(cat "$tmpdir/out")" \
  "non-string body"

collect_dir="$tmpdir/collect-unplanned"
printf '%s\n' \
  '{"body":"<!-- gatellm-code-review:multi:123:1:model-z:1/1 -->\nFAKE"}' \
  | EXPECTED_MATRIX='[{"slug":"model-a"}]' "$PY" "$COLLECT" "$collect_dir" > "$tmpdir/out" 2>&1
assert_eq "collect: an unplanned slug is ignored" 0 "$?"
if [ -e "$collect_dir/model-z.md" ]; then
  bad "collect: an unplanned slug was written"
else
  ok "collect: an unplanned slug is not written"
fi
assert_contains "collect: the unplanned slug is reported" "$(cat "$tmpdir/out")" \
  "unplanned model"

# Round-trip through the real chunker and the real collector. The chunker
# splits on UTF-8 bytes, so every posted body stays under GitHub's 65536
# (UTF-8 bytes >= characters) and rejoins byte-for-byte.
CHUNK="$ROOT/scripts/chunk-review-comment.py"
roundtrip=$("$PY" - "$CHUNK" "$COLLECT" "$tmpdir" <<'PY'
import json, pathlib, subprocess, sys
chunk, collect, tmp = sys.argv[1:4]
text = ("第一行 ✓ 🚀\n" * 8000) + "tail"
src = pathlib.Path(tmp, "review-src.md")
src.write_text(text, encoding="utf-8")
base = pathlib.Path(tmp, "review-part")
proc = subprocess.run(
    [sys.executable, chunk, str(src), "big", "999", "3", str(base)],
    capture_output=True,
    text=True,
)
if proc.returncode != 0:
    print(f"chunk exit {proc.returncode}: {proc.stderr.strip()}")
else:
    files = [pathlib.Path(p) for p in proc.stdout.split()]
    sizes = [p.stat().st_size for p in files]
    mid_line = [
        p.name
        for p in files[:-1]
        if not p.read_text(encoding="utf-8").endswith("\n")
    ]
    lines = [
        json.dumps({"body": p.read_text(encoding="utf-8")}, ensure_ascii=False)
        for p in files
    ]
    out = pathlib.Path(tmp, "collect-roundtrip")
    run = subprocess.run(
        [sys.executable, collect, str(out)],
        input="\n".join(lines) + "\n",
        text=True,
        capture_output=True,
    )
    got = (out / "big.md").read_text(encoding="utf-8") if run.returncode == 0 else ""
    if len(files) < 2:
        print(f"test bug: {len(text)} chars produced one part")
    elif mid_line:
        print(f"parts split mid-line: {','.join(mid_line)}")
    elif max(sizes) >= 65536:
        print(f"part size {max(sizes)} reaches the 65536 limit")
    elif run.returncode != 0:
        print(f"collect exit {run.returncode}: {run.stderr.strip()}")
    else:
        print("ok" if got == text else f"mismatch {len(got)} != {len(text)}")
PY
)
assert_eq "chunk+collect: a large UTF-8 review round-trips" "ok" "$roundtrip"

# The summarize job's expected-leg check must fail when a leg posted nothing.
VERIFY="$ROOT/scripts/verify-review-outputs.py"
verify_dir="$tmpdir/verify"
mkdir -p "$verify_dir"
: > "$verify_dir/m0-a.md"
EXPECTED_MATRIX='[{"slug":"m0-a"},{"slug":"m1-b"}]' \
  "$PY" "$VERIFY" "$verify_dir" > "$tmpdir/out" 2>&1
assert_eq "verify: a missing model leg fails" 1 "$?"
assert_contains "verify: the missing leg is named" "$(cat "$tmpdir/out")" "m1-b"
: > "$verify_dir/m1-b.md"
EXPECTED_MATRIX='[{"slug":"m0-a"},{"slug":"m1-b"}]' \
  "$PY" "$VERIFY" "$verify_dir" > "$tmpdir/out" 2>&1
assert_eq "verify: all planned legs pass" 0 "$?"

# The delete step is executable via a fake gh: only a confirmed summary may
# delete, and the failure branches stay non-fatal.
DELETE="$ROOT/scripts/delete-leg-comments.sh"
fakebin="$tmpdir/fakebin"
mkdir -p "$fakebin"
cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${GH_LOG:?}"
case "$*" in
  *"-X DELETE"*) [ "${FAKE_DELETE_FAIL:-0}" = "1" ] && exit 1; exit 0 ;;
  *"summary:"*) if [ "${FAKE_SUMMARY_FAIL:-0}" = "1" ]; then exit 1; fi
                [ "${FAKE_SUMMARY:-1}" = "1" ] && printf '9001\n'; exit 0 ;;
  *"multi:"*) if [ "${FAKE_LIST_FAIL:-0}" = "1" ]; then exit 1; fi
              printf '9002\n9003\n'; exit 0 ;;
esac
exit 0
SH
chmod +x "$fakebin/gh"
run_delete() { # name env...
  local name="$1"; shift
  : > "$tmpdir/gh.log"
  PATH="$fakebin:$PATH" GH_LOG="$tmpdir/gh.log" REPO=o/r PR_NUMBER=5 \
    RUN_ID=77 RUN_ATTEMPT=2 RUNNER_TEMP="$tmpdir" "$@" bash "$DELETE" > "$tmpdir/out" 2>&1
  echo "$?" > "$tmpdir/status"
  rm -f "$tmpdir/summary-posted-77-2"
}

run_delete "summary marker" env FAKE_SUMMARY=1
assert_eq "delete: a posted summary deletes the legs" 0 "$(cat "$tmpdir/status")"
assert_eq "delete: exactly the listed IDs are deleted" 2 \
  "$(grep -c -- '-X DELETE' "$tmpdir/gh.log" || true)"
assert_contains "delete: the first leg is deleted" "$(cat "$tmpdir/gh.log")" "comments/9002"
assert_contains "delete: the second leg is deleted" "$(cat "$tmpdir/gh.log")" "comments/9003"

# A successful summarize step without an observed summary comment must not
# delete the only copy of the reviews.
: > "$tmpdir/summary-posted-77-2"
run_delete "signal without comment" env FAKE_SUMMARY=0
assert_eq "delete: a signal without a comment deletes nothing" 0 \
  "$(grep -c -- '-X DELETE' "$tmpdir/gh.log" || true)"
assert_eq "delete: a signal without a comment fails visibly" 1 "$(cat "$tmpdir/status")"

run_delete "no summary" env FAKE_SUMMARY=0
assert_eq "delete: a missing summary fails visibly" 1 "$(cat "$tmpdir/status")"
assert_eq "delete: nothing is deleted without a summary" 0 \
  "$(grep -c -- '-X DELETE' "$tmpdir/gh.log" || true)"
assert_contains "delete: the missing summary is an error" "$(cat "$tmpdir/out")" \
  "::error::no summary could be confirmed"

run_delete "summary listing fails" env FAKE_SUMMARY_FAIL=1
assert_eq "delete: a listing failure stays non-fatal" 0 "$(cat "$tmpdir/status")"
assert_contains "delete: the listing failure is an error" "$(cat "$tmpdir/out")" \
  "::error::could not verify the summary marker"

run_delete "leg listing fails" env FAKE_SUMMARY=1 FAKE_LIST_FAIL=1
assert_eq "delete: a leg-listing failure stays non-fatal" 0 "$(cat "$tmpdir/status")"
assert_contains "delete: the leg-listing failure is a warning" "$(cat "$tmpdir/out")" \
  "::warning::could not list leg comments"

run_delete "delete fails" env FAKE_SUMMARY=1 FAKE_DELETE_FAIL=1
assert_eq "delete: a delete failure stays non-fatal" 0 "$(cat "$tmpdir/status")"
assert_eq "delete: every ID is still attempted" 2 \
  "$(grep -c -- '-X DELETE' "$tmpdir/gh.log" || true)"
assert_contains "delete: failures are counted" "$(cat "$tmpdir/out")" \
  "failed to delete 2 leg comment(s)"

# ==========================================================================
echo "== GitHub wiring =="
"$PY" - "$ROOT/action.yml" "$ROOT/.github/workflows/claude-auto-review.yml" <<'PY'
import os
import re
import sys

action, workflow = sys.argv[1:3]

failures = 0


def fail(message):
    global failures
    failures += 1
    print("FAIL " + message)


def ok(message):
    print("ok   " + message)


def read(path):
    with open(path, encoding="utf-8") as fh:
        return fh.read().splitlines()


def input_block(path, name):
    """Raw text of one key inside the file's first `inputs:` section."""
    lines = read(path)
    start = next((i for i, l in enumerate(lines) if l.strip() == "inputs:"), None)
    if start is None:
        return None
    section_indent = len(lines[start]) - len(lines[start].lstrip())
    key_indent = None
    block = []
    for line in lines[start + 1:]:
        stripped = line.strip()
        indented = len(line) - len(line.lstrip())
        if stripped and indented <= section_indent:
            break
        if key_indent is None:
            if stripped.split(":")[0] == name:
                key_indent = indented
                block.append(line)
            continue
        if stripped and indented <= key_indent:
            break
        block.append(line)
    return "\n".join(block) if block else None


def steps(path, job_re=None):
    """[(line_no, name, body)] for every `- name:` step, optionally per job."""
    lines = read(path)
    jobs = []
    if job_re:
        starts = [i for i, l in enumerate(lines) if re.match(job_re, l)]
        for idx, start in enumerate(starts):
            end = starts[idx + 1] if idx + 1 < len(starts) else len(lines)
            jobs.append((lines[start].strip(), start, end))
    else:
        jobs.append(("<file>", 0, len(lines)))

    found = []
    for job, start, end in jobs:
        for i in range(start, end):
            m = re.match(r"^(\s*)- name:\s*(.*)$", lines[i])
            if not m:
                continue
            indent = len(m.group(1))
            body = []
            for j in range(i + 1, end):
                line = lines[j]
                if line.strip() and (len(line) - len(line.lstrip())) <= indent \
                        and line.lstrip().startswith("- "):
                    break
                body.append(line)
            found.append((job, i + 1, m.group(2).strip(), "\n".join(body)))
    return found


# --- inputs -----------------------------------------------------------------
engine = input_block(action, "engine")
if engine is None or "default: \"claude-code\"" not in engine:
    fail("action.yml: 'engine' must be declared with default \"claude-code\"")
else:
    ok("action.yml: 'engine' defaults to claude-code")

ver = input_block(action, "dsh_version")
if ver is None or 'default: ""' not in ver:
    fail("action.yml: 'dsh_version' must be declared with an empty default")
else:
    ok("action.yml: 'dsh_version' defaults to empty")

engine = input_block(workflow, "engine")
if engine is None or "vars.CODE_REVIEW_ENGINE" not in engine:
    fail("workflow: 'engine' must default to vars.CODE_REVIEW_ENGINE")
else:
    ok("workflow: 'engine' defaults to vars.CODE_REVIEW_ENGINE")

ver = input_block(workflow, "dsh_version")
if ver is None or 'default: ""' not in ver:
    fail("workflow: 'dsh_version' must be declared with an empty default")
else:
    ok("workflow: 'dsh_version' defaults to empty")

# --- engine gating ----------------------------------------------------------
CLAUDE_STEP_PREFIXES = ("Automatic PR Review", "Summarize reviews")
CLAUDE_CLI_STEPS = ("Detect Claude CLI path", "Install Claude CLI if missing")

for path in (action, workflow):
    for job, line, name, body in steps(path, r"^  [A-Za-z0-9_-]+:$" if path == workflow else None):
        if "anthropics/claude-code-action" in body:
            if "'claude-code'" not in body:
                fail(f"{path}:{line} [{job}] {name!r} is not gated on the claude-code engine")
        if "scripts/engines/dsh/run.sh" in body:
            if "'dsh'" not in body:
                fail(f"{path}:{line} [{job}] {name!r} is not gated on the dsh engine")
    ok(f"{path}: every engine-specific step is gated")

# --- step names must not collide with the token-limit test's expectations ---
for path in (action, workflow):
    for job, line, name, body in steps(path, r"^  [A-Za-z0-9_-]+:$" if path == workflow else None):
        if "scripts/engines/dsh/run.sh" not in body and "dsh" not in name.lower():
            continue
        if name.startswith(CLAUDE_STEP_PREFIXES):
            fail(f"{path}:{line} {name!r} starts with a Claude CLI step prefix")
        if name in CLAUDE_CLI_STEPS:
            fail(f"{path}:{line} {name!r} collides with a Claude CLI step name")
ok("step names do not collide with the token-limit test's expectations")

# --- detection/installation order and gating -------------------------------
SEQUENCE = [
    "Check Node.js for dsh",
    "Set up Node.js 24 for dsh",
    "Detect dsh CLI path",
    "Install dsh CLI if missing",
]

by_job = {}
for path in (action, workflow):
    job_re = r"^  [A-Za-z0-9_-]+:$" if path == workflow else None
    for job, line, name, body in steps(path, job_re):
        by_job.setdefault((path, job), []).append((line, name, body))

expected_runs = {action: 1, workflow: 2}
seen_runs = {action: 0, workflow: 0}

for (path, job), entries in by_job.items():
    names = [n for _, n, _ in entries]
    if "Run dsh review" not in names and "Run dsh summary" not in names:
        continue
    seen_runs[path] += 1
    positions = [names.index(n) if n in names else -1 for n in SEQUENCE]
    if -1 in positions:
        fail(f"{path} [{job}]: missing a dsh setup step (have {names})")
        continue
    if positions != sorted(positions):
        fail(f"{path} [{job}]: dsh setup steps are out of order (have {names})")
    else:
        ok(f"{path} [{job}]: dsh setup steps run in order")

    node_body = dict((n, b) for _, n, b in entries)["Check Node.js for dsh"]
    if "setup-node" in dict((n, b) for _, n, b in entries)["Set up Node.js 24 for dsh"]:
        setup_body = dict((n, b) for _, n, b in entries)["Set up Node.js 24 for dsh"]
        if "node_ok != 'true'" not in setup_body:
            fail(f"{path} [{job}]: setup-node is not gated on node_ok != 'true'")
        else:
            ok(f"{path} [{job}]: setup-node only runs when Node is missing")

    install_body = dict((n, b) for _, n, b in entries)["Install dsh CLI if missing"]
    if "dsh_path == ''" not in install_body:
        fail(f"{path} [{job}]: install is not gated on dsh_path == ''")
    else:
        ok(f"{path} [{job}]: install only runs when no dsh was detected")

for path, expected in expected_runs.items():
    if seen_runs[path] != expected:
        fail(f"{path}: expected {expected} dsh run step(s), found {seen_runs[path]}")
    else:
        ok(f"{path}: {expected} dsh run step(s)")

# --- reusable workflow must check out its own scripts ----------------------
for job, line, name, body in steps(workflow, r"^  [A-Za-z0-9_-]+:$"):
    if "Run dsh review" not in body and "Run dsh summary" not in body:
        continue
    job_steps = [b for j, _, _, b in steps(workflow, r"^  [A-Za-z0-9_-]+:$") if j == job]
    joined = "\n".join(job_steps)
    if "job.workflow_sha" not in joined or ".gatellm-code-review" not in joined:
        fail(f"workflow [{job}]: dsh steps must check out the action's own scripts at job.workflow_sha")
    elif "job.workflow_repository" not in joined:
        fail(f"workflow [{job}]: the scripts checkout does not set repository: job.workflow_repository"
             " (it would silently clone the caller's repository instead)")
    else:
        ok(f"workflow [{job}]: scripts are checked out from job.workflow_repository @ job.workflow_sha")

# --- dsh artifacts are scoped to this run ----------------------------------
# An unanchored glob can pick up another in-flight run's session transcripts on
# a shared self-hosted runner.
action_text = "\n".join(read(action))
workflow_text = "\n".join(read(workflow))
# org policy: no Actions artifact uploads/downloads. Multi-model review handoff
# uses hidden-marker PR comments instead (collected by the summarize job).
for label, text in (("action.yml", action_text), ("workflow", workflow_text)):
    for artifact_action in ("actions/upload-artifact", "actions/download-artifact"):
        if artifact_action in text:
            fail(f"{label}: still uses {artifact_action}")
        else:
            ok(f"{label}: does not use {artifact_action}")
if "<!-- gatellm-code-review:multi:" not in workflow_text:
    fail("workflow: multi-model handoff marker missing")
else:
    ok("workflow: multi-model review handoff uses hidden PR-comment markers")

# --- a dsh fork skip must not become a placeholder review ------------------
workflow_steps = steps(workflow, r"^  [A-Za-z0-9_-]+:$")
for step_name in ("Package review output", "Post review output as PR comment"):
    body = next((b for _, _, n, b in workflow_steps if n == step_name), None)
    if body is None or "steps.review_dsh.outputs.skipped != 'true'" not in body:
        fail(f"workflow: '{step_name}' is not gated on the dsh skip result")
    elif "needs.setup.outputs.handoff_blocked != 'true'" not in body:
        fail(f"workflow: '{step_name}' posts when the fork handoff is blocked")
    else:
        ok(f"workflow: '{step_name}' is skipped for a fork PR")

if "is_fork: ${{ steps.plan.outputs.is_fork }}" not in workflow_text:
    fail("workflow: the setup job does not expose is_fork")
elif "needs.setup.outputs.handoff_blocked != 'true'" not in workflow_text:
    fail("workflow: the summarize job is not gated on the blocked fork handoff")
elif "!(needs.setup.outputs.mode == 'multi' && needs.setup.outputs.handoff_blocked == 'true'" not in workflow_text:
    fail("workflow: the review matrix still runs for a blocked fork handoff")
elif "Explain skipped multi-model review on forks" not in workflow_text:
    fail("workflow: a blocked fork multi-model skip is silent")
else:
    ok("workflow: blocked fork handoffs skip review and explain the skip")

# The early-return paths must still fill is_fork (issue_comment payloads have no
# head repo), or a dsh fork PR reaches summarize with zero artifacts.
fills = workflow_text.count("await fillForkFromApi();")
if fills != 2:
    fail(f"workflow: expected both early-return paths to fill is_fork, found {fills}")
elif "leaving is_fork unset" not in workflow_text:
    fail("workflow: the best-effort fork lookup is not guarded by a catch")
else:
    ok("workflow: both early-return paths fill is_fork best-effort")

# --- dsh diagnostics are cleaned up on every run ---------------------------
# A reused self-hosted runner must not accumulate one session transcript per run.
for path in (action, workflow):
    job_re = r"^  [A-Za-z0-9_-]+:$" if path == workflow else None
    entries = steps(path, job_re)
    cleanups = [
        (job, line, name, body)
        for job, line, name, body in entries
        if name.startswith("Clean up dsh diagnostics")
    ]
    if not cleanups:
        fail(f"{path}: no dsh diagnostics cleanup step")
    for job, line, name, body in cleanups:
        if "always()" not in body:
            fail(f"{path}:{line} [{job}] the cleanup step is not gated on always()")
        elif "dsh-execution-output-" not in body or "attempt*" not in body:
            fail(f"{path}:{line} [{job}] the cleanup step does not remove this run's dsh diagnostics")
        else:
            ok(f"{path}:{line} [{job}] dsh diagnostics are cleaned up on every run")

# --- comment handoff: author-scoped, slug-validated, success-gated ----------
author_filter = 'select(.user.login == \\"github-actions[bot]\\"'
delete_script = open(os.path.join(os.path.dirname(action), "scripts/delete-leg-comments.sh"), encoding="utf-8").read()
collect_body = next((b for _, _, n, b in workflow_steps if n == "Collect review comments"), "")
if author_filter not in collect_body:
    fail("workflow: collection does not filter by bot author")
elif delete_script.count(author_filter) < 2:
    fail("delete: the summary check and ID sweep are not both bot-scoped")
else:
    ok("workflow: collect and both delete queries filter by bot author")

chunker_text = open(
    os.path.join(os.path.dirname(action), "scripts/chunk-review-comment.py"),
    encoding="utf-8",
).read()
if "multi:{run_id}:{attempt}:{slug}:{i}/{total}" not in chunker_text:
    fail("chunker: posted markers do not carry the attempt and part total")
elif "LIMIT = 60000" not in chunker_text or 'len(ch.encode("utf-8"))' not in chunker_text:
    fail("chunker: parts are not bounded by UTF-8 bytes")
elif "chunk-review-comment.py" not in workflow_text:
    fail("workflow: the post step does not call the tested chunker")
elif "multi:${RUN_ID}:" not in workflow_text:
    fail("workflow: collection/deletion are not scoped to the run id")
elif "multi:${RUN_ID}:${RUN_ATTEMPT}:" in workflow_text:
    fail("workflow: collection/deletion filter by attempt, breaking partial re-runs")
else:
    ok("workflow: markers carry the attempt; collect/delete scope the run only")

collector_text = open(os.path.join(os.path.dirname(action), "scripts/collect-review-comments.py"), encoding="utf-8").read()
if "[A-Za-z0-9][A-Za-z0-9._-]*" not in collector_text:
    fail("collector: collected slug is not validated against a strict pattern")
else:
    ok("collector: collected slug is validated before writing a file")

delete_step = next((b for _, _, n, b in steps(workflow, r"^  [A-Za-z0-9_-]+:$") if n == "Delete per-leg review comments"), "")
if "always()" in delete_step:
    fail("workflow: leg comments are deleted on failure, losing the only review copy")
elif "steps.summarize_1.outcome == 'success'" not in delete_step or "steps.summary_dsh.outcome == 'success'" not in delete_step:
    fail("workflow: leg-comment deletion is not gated on a successful summary")
elif "delete-leg-comments.sh" not in delete_step:
    fail("workflow: the delete step does not run the tested script")
elif 'summary:${RUN_ID}:${RUN_ATTEMPT}' not in delete_script:
    fail("delete: the summary marker is not scoped to the run attempt")
elif "gatellm-code-review:summary:" not in delete_script or "summary_count" not in delete_script:
    fail("delete: a summary marker is not verified before deleting")
elif "sub(" not in delete_script:
    fail("delete: the summary marker is not matched tolerantly of leading whitespace")
elif "multi:${RUN_ID}:" not in delete_script:
    fail("delete: the sweep is not limited to this run")
elif ' -le "$RUN_ID"' in delete_script:
    fail("delete: the sweep also touches older runs")
elif '> "$ids_file"' not in delete_script or 'done < "$ids_file"' not in delete_script:
    fail("delete: comment IDs are not resolved before deleting (pagination can skip IDs)")
elif "delete_failed" not in delete_script:
    fail("delete: failed comment deletions are silent")
elif "command -v gh" not in delete_script:
    fail("delete: deletion does not fail clearly when gh is missing")
elif "fromdateiso8601" in delete_script:
    fail("delete: a wall-clock sweep can delete a concurrent run's leg comments")
elif "summary-posted" in workflow_text:
    fail("workflow: deletion is gated on a signal instead of an observed summary")
elif workflow_text.count("Check workflow-repo checkout context") < 2:
    fail("workflow: a missing job.workflow_* context reports an opaque checkout error")
elif "handoff_blocked: ${{ steps.plan.outputs.handoff_blocked }}" not in workflow_text:
    fail("workflow: the setup job does not expose handoff_blocked")
elif not all(
    any("emitHandoffBlocked(" in later for later in workflow_text.splitlines()[i + 1:i + 3])
    for i, line in enumerate(workflow_text.splitlines())
    if "core.setOutput('is_fork'" in line
):
    fail("workflow: an is_fork assignment does not emit handoff_blocked")
else:
    ok("workflow: deletion is gated, attempt-scoped and delegated to the tested script")

if "steps.review_1.outputs.execution_file" not in workflow_text or \
   "steps.summarize_1.outputs.execution_file" not in workflow_text or \
   "steps.review_1.outputs.execution_file" not in action_text:
    fail("workflow/action: Claude execution logs are not echoed to the job log")
elif workflow_text.count("ANTHROPIC_SECRET") < 2 or "ANTHROPIC_SECRET" not in action_text:
    fail("workflow/action: echoed Claude logs are not redacted")
elif workflow_text.count('text="$(tail -n 200 "$EXEC_FILE" 2>/dev/null || true)"') < 2 or 'text="$(tail -n 200 "$EXEC_FILE" 2>/dev/null || true)"' not in action_text:
    fail("workflow/action: the echoed log tail is not bounded or is fatal on read errors")
elif workflow_text.count("| sed 's/^/  /'") < 2 or "| sed 's/^/  /'" not in action_text:
    fail("workflow/action: echoed Claude logs are not indented against workflow commands")
else:
    ok("workflow/action: execution log tails are redacted and indented")

run_sh_text = open(os.path.join(os.path.dirname(action), "scripts/engines/dsh/run.sh"), encoding="utf-8").read()
if 'sed \'s/^/  /\' "$LOG_DIR/dump-config.txt"' not in run_sh_text or \
   'sed \'s/^/  /\' "$LOG_DIR/stderr.log"' not in run_sh_text:
    fail("dsh run.sh: echoed diagnostics are not indented against workflow commands")
else:
    ok("dsh run.sh: echoed diagnostics are indented")

if "command -v gh >/dev/null 2>&1" not in workflow_text.split("Require python3 for the multi-model handoff")[1][:800]:
    fail("workflow: the multi-model gate does not require gh")
else:
    ok("workflow: the multi-model gate requires gh")
python3_gate = workflow_text.split("Require python3 for the multi-model handoff")[1][:400]
if "steps.plan.outputs.too_large != 'true'" not in python3_gate:
    fail("workflow: python3 gate runs even when the PR is skipped as too large")
elif "steps.plan.outputs.handoff_blocked == 'true'" not in python3_gate:
    fail("workflow: python3 gate runs for a blocked fork handoff")
else:
    ok("workflow: python3 gate skips oversized PRs and blocked fork handoffs")

if '<!-- gatellm-code-review:summary:${{ github.run_id }}:${{ github.run_attempt }} -->' not in workflow_text:
    fail("workflow: summarize prompt does not ask for the summary marker")
elif 'GITHUB_RUN_ATTEMPT' not in open(os.path.join(os.path.dirname(action), "scripts/prompt/compose.sh"), encoding="utf-8").read():
    fail("scripts/prompt/compose.sh: dsh summarize prompt lacks the summary marker")
else:
    ok("workflow/prompt: both summarize engines emit the summary marker")

if "currentLegMarker" not in workflow_text:
    fail("workflow: minimize step does not exclude current-run leg comments")
elif workflow_text.count("github.paginate(") < 2:
    fail("workflow: minimize steps list only the first page of comments")
else:
    ok("workflow: minimize leaves current-run legs visible and paginates all comments")

repo_dir = os.path.dirname(action)
bad_queries = []
for name in (
    action,
    os.path.join(repo_dir, "scripts/prompt/compose.sh"),
    workflow,
):
    for line_no, line in enumerate(read(name), 1):
        if "--slurp" in line and "--jq" in line:
            bad_queries.append(f"{name}:{line_no}")
if bad_queries:
    fail("prompt context queries combine --slurp with --jq (gh rejects it): " + ", ".join(bad_queries))
elif "sort=created&direction=desc" not in workflow_text or "sort=created&direction=desc" not in action_text:
    fail("last-review query does not read the newest comments first")
elif 'contains("<!-- gatellm-code-review:multi:")' not in action_text:
    fail("action.yml last-review query can select a multi-model leg comment")
else:
    ok("prompt queries are valid and the action excludes leg comments")

compose_text = open(os.path.join(os.path.dirname(action), "scripts/prompt/compose.sh"), encoding="utf-8").read()
if 'contains("<!-- gatellm-code-review:multi:") | not' not in workflow_text:
    fail("workflow: last-review query can pick up sibling multi-model leg comments")
elif 'contains("<!-- gatellm-code-review:multi:") | not' not in compose_text:
    fail("scripts/prompt/compose.sh: last-review query can pick up sibling leg comments")
else:
    ok("workflow/prompt: last-review query excludes multi-model leg comments")

if "review-comment-$SLUG.parts" not in workflow_text or "chunk-review-comment.py" not in workflow_text:
    fail("workflow: long reviews are not chunked across marker comments")
elif 'startswith(\\"<!-- gatellm-code-review:multi:' not in workflow_text:
    fail("workflow: leg markers are not matched on the first line")
else:
    ok("workflow: long reviews are chunked and markers are first-line matched")

if 'startswith(\\"${summary_marker}' not in delete_script:
    fail("workflow: summary marker is not matched on the first line")
else:
    ok("workflow: summary marker is matched on the first line")

post_step = next((b for _, _, n, b in steps(workflow, r"^  [A-Za-z0-9_-]+:$") if n == "Post review output as PR comment"), "")
collect_step = next((b for _, _, n, b in steps(workflow, r"^  [A-Za-z0-9_-]+:$") if n == "Collect review comments"), "")
for label, body in (("posting", post_step), ("collection", collect_step)):
    if "command -v python3" not in body:
        fail(f"workflow: the {label} step does not check for python3")
    elif "command -v gh" not in body:
        fail(f"workflow: the {label} step does not check for gh")
    else:
        ok(f"workflow: the {label} step fails clearly when python3/gh is missing")
if "for attempt in 1 2 3" not in post_step or "sleep $((attempt * 5))" not in post_step:
    fail("workflow: part posting is not retried on transient API failures")
else:
    ok("workflow: each review part is retried before the leg fails")
if "./.gatellm-code-review/scripts/collect-review-comments.py ./claude-reviews" not in collect_step:
    fail("workflow: collection does not use the workflow repository's collector")
elif "command -v gh" not in collect_step:
    fail("workflow: collection does not fail clearly when gh is missing")
elif "rm -rf ./claude-reviews" not in collect_step:
    fail("workflow: collection reuses tracked files from the caller checkout")
else:
    ok("workflow: collection uses the tested collector and requires gh")

verify_step = next((b for _, _, n, b in steps(workflow, r"^  [A-Za-z0-9_-]+:$") if n == "Verify review outputs"), "")
if "needs.setup.outputs.matrix" not in verify_step or "verify-review-outputs.py" not in verify_step:
    fail("workflow: verify does not fail when an expected model leg is missing")
else:
    ok("workflow: verify fails when an expected model leg posted nothing")

if 'sed \'s/^/  /\' "$REDACTED"' not in post_step:
    fail("workflow: raw model output is echoed into the log as workflow-command input")
elif 'ANTHROPIC_SECRET' not in post_step or 'review-redacted-$SLUG.md' not in post_step:
    fail("workflow: the posted review body is not redacted before echo/posting")
else:
    ok("workflow: review output is redacted, then indented for echo/posting")

if "Relocate execution log" in workflow_text or "Relocate execution log" in action_text:
    fail("workflow/action: dead execution-log relocation step still present")
elif "Upload execution log" in action_text or "Upload review artifact" in action_text:
    fail("action.yml: still uploads execution logs or reviews as artifacts")
else:
    ok("action.yml/workflow: no artifact upload or dead relocation steps")

# The shipped issue_comment examples must carry the author_association guard.
repo_root = os.path.dirname(action)
for example in ("reusable-workflow-usage.yml", "composite-action-usage.yml"):
    text = "\n".join(read(os.path.join(repo_root, "examples", example)))
    if "author_association" not in text or "contains(fromJSON(" not in text:
        fail(f"examples/{example}: the issue_comment trigger is not guarded by author_association")
    else:
        ok(f"examples/{example}: the issue_comment trigger is guarded by author_association")

# --- engine normalization must not drift between the two copies -------------
# action.yml resolves the engine in bash, the reusable workflow in JavaScript;
# both must accept exactly the same values (see the NOTE in each file).
m = re.search(r'case "\$ENGINE" in\s*\n\s*([A-Za-z0-9_|.-]+)\)', action_text)
action_values = set(m.group(1).split("|")) if m else None
m = re.search(r"\[([^\]]*)\]\.includes\(engine\)", workflow_text)
workflow_values = set(re.findall(r"'([^']+)'", m.group(1))) if m else None
if not action_values or not workflow_values:
    fail("engine allow-list could not be located in one of the two files")
elif action_values != workflow_values:
    fail(f"engine allow-lists drifted: action.yml={sorted(action_values)} "
         f"workflow={sorted(workflow_values)}")
else:
    ok(f"engine allow-lists match in both files: {sorted(action_values)}")

if "tr '[:upper:]' '[:lower:]'" not in action_text or ".toLowerCase()" not in workflow_text:
    fail("engine normalization no longer lowercases in both copies")
else:
    ok("engine normalization lowercases in both copies")
if "tr -d '[:space:]'" not in action_text or "replace(/\\s+/g, '')" not in workflow_text:
    fail("engine normalization no longer strips whitespace in both copies")
else:
    ok("engine normalization strips whitespace in both copies")

sys.exit(1 if failures else 0)
PY
if [ $? -ne 0 ]; then
  failures=$((failures + 1))
fi

# ==========================================================================
if [ "$failures" -ne 0 ]; then
  echo "$failures test(s) failed"
  exit 1
fi
echo "all dsh engine tests passed"
