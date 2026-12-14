#!/usr/bin/env bash
# Delete the multi-model leg comments after the merged summary has posted.
#
# Environment: REPO, PR_NUMBER, RUN_ID, RUN_ATTEMPT, RUNNER_TEMP, GH_TOKEN.
# Only this run's markers are touched; abandoned legs from failed runs are
# folded by the minimize step (documented as accepted).
set -euo pipefail

: "${REPO:?REPO is required}"
: "${PR_NUMBER:?PR_NUMBER is required}"
: "${RUN_ID:?RUN_ID is required}"
: "${RUN_ATTEMPT:?RUN_ATTEMPT is required}"

command -v gh >/dev/null || {
  echo "::error::the GitHub CLI (gh) is required to delete the leg comments"
  exit 1
}

# The summarize job records this file when it reports success: a deterministic
# signal that does not depend on the model emitting its marker correctly.
signal="${RUNNER_TEMP:-/tmp}/summary-posted-${RUN_ID}-${RUN_ATTEMPT}"
if [ -f "$signal" ]; then
  echo "Summary handoff confirmed by the summarize job"
else
  summary_marker="<!-- gatellm-code-review:summary:${RUN_ID}:${RUN_ATTEMPT} -->"
  # A transient API failure here must not fail the job after the summary
  # already posted: keep the leg comments and let the next run clean up.
  if ! summary_count=$(gh api --paginate "repos/${REPO}/issues/${PR_NUMBER}/comments?per_page=100" \
    --jq ".[] | select(.user.login == \"github-actions[bot]\" and ((.body | sub(\"^\\\\s+\"; \"\")) | startswith(\"${summary_marker}\"))) | .id" \
    | wc -l | tr -d ' '); then
    echo "::error::could not verify the summary marker; keeping per-leg review comments"
    exit 0
  fi
  if [ "$summary_count" -eq 0 ]; then
    echo "::error::no summary could be confirmed for run ${RUN_ID}; keeping per-leg review comments"
    if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
      echo "## Summary not confirmed" >> "$GITHUB_STEP_SUMMARY"
      echo "The per-leg review comments were kept because no summary handoff was recorded." >> "$GITHUB_STEP_SUMMARY"
    fi
    exit 0
  fi
fi

echo "Deleting leg comments for run ${RUN_ID} (summary posted)"
# All attempts of this run: a partial re-run posts some legs at a newer
# attempt, and they are all superseded by the summary. Only this run's
# markers: concurrent runs keep theirs until their own summary.
#
# Resolve the IDs first, then delete: paginating while deleting shifts
# positions and can skip comments across a page boundary.
ids_file="${RUNNER_TEMP:-/tmp}/leg-comment-ids-${RUN_ID}.txt"
if ! gh api --paginate "repos/${REPO}/issues/${PR_NUMBER}/comments?per_page=100" \
  --jq ".[] | select(.user.login == \"github-actions[bot]\" and (.body | startswith(\"<!-- gatellm-code-review:multi:${RUN_ID}:\"))) | .id" \
  > "$ids_file"; then
  echo "::warning::could not list leg comments; leaving them for the next run"
  exit 0
fi

delete_failed=0
while IFS= read -r id; do
  [ -n "$id" ] || continue
  if ! gh api -X DELETE "repos/${REPO}/issues/comments/$id"; then
    delete_failed=$((delete_failed + 1))
  fi
done < "$ids_file"
if [ "$delete_failed" -gt 0 ]; then
  echo "::warning::failed to delete ${delete_failed} leg comment(s); the summary is retained and the next run's minimize step will fold them"
fi
