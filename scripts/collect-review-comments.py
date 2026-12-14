#!/usr/bin/env python3
"""Reassemble multi-model review comments into claude-reviews/<slug>.md.

Reads `gh api --jq '.[] | {body}'` output from stdin: one compact JSON object
per line (the collector relies on that compact, newline-delimited contract).

Long reviews are posted as several marker-tagged parts. A re-run increments
`github.run_attempt` and reposts markers at the new attempt, so parts are
coalesced per slug by taking the highest attempt seen for that slug, then the
parts of that attempt are stitched in order. A missing part fails (non-zero) so
a partial post cannot be silently summarized.

Marker: <!-- gatellm-code-review:multi:<run_id>:<attempt>:<slug>[:<part>/<total>] -->
The total is enforced when present, so a post interrupted between parts cannot
look complete just because the remaining parts were never observed.
"""
import json
import os
import pathlib
import re
import sys

MARKER = re.compile(
    r"<!-- gatellm-code-review:multi:[^:]+:(\d+):"
    r"([A-Za-z0-9][A-Za-z0-9._-]*)(?::(\d+)(?:/(\d+))?)? -->"
)
STRIP = re.compile(r"^<!-- gatellm-code-review:multi:[^\n]*-->\n?")
MAX_PARTS = 1000


def planned_slugs():
    """Slugs the setup job planned, from EXPECTED_MATRIX (None = accept all)."""
    raw = os.environ.get("EXPECTED_MATRIX")
    if not raw:
        return None
    try:
        return {entry["slug"] for entry in json.loads(raw)}
    except (json.JSONDecodeError, KeyError, TypeError) as error:
        print(f"::error::invalid EXPECTED_MATRIX: {error}", file=sys.stderr)
        raise SystemExit(1)


def collect(lines, out_dir):
    out = pathlib.Path(out_dir)
    out.mkdir(parents=True, exist_ok=True)
    allowed = planned_slugs()
    current_attempt = os.environ.get("RUN_ATTEMPT")
    current_attempt = int(current_attempt) if current_attempt else None
    # slug -> attempt -> part -> (body, declared_total)
    collected = {}
    invalid = 0
    for line in lines:
        line = line.strip()
        if not line:
            continue
        try:
            body = json.loads(line)["body"]
        except (json.JSONDecodeError, KeyError, TypeError) as error:
            print(
                f"::error::cannot parse a review-comment line: {error}",
                file=sys.stderr,
            )
            invalid += 1
            continue
        if not isinstance(body, str):
            print(
                "::error::a review-comment line has a non-string body",
                file=sys.stderr,
            )
            invalid += 1
            continue
        m = MARKER.match(body)
        if not m:
            continue
        attempt, slug = int(m.group(1)), m.group(2)
        if slug in (".", ".."):
            continue
        if allowed is not None and slug not in allowed:
            print(
                f"::warning::ignoring review comment for unplanned model '{slug}'",
                file=sys.stderr,
            )
            continue
        if current_attempt is not None and attempt > current_attempt:
            print(
                f"::warning::ignoring review comment for future attempt {attempt}",
                file=sys.stderr,
            )
            continue
        part = int(m.group(3) or 1)
        total = int(m.group(4)) if m.group(4) else None
        # A marker is model-adjacent input: bound the numbers before they size
        # an allocation or a loop.
        if (
            part < 1
            or part > MAX_PARTS
            or (total is not None and (total < 1 or total > MAX_PARTS or part > total))
        ):
            print(
                f"::error::invalid review part marker for {slug}: "
                f"part={part} total={total}",
                file=sys.stderr,
            )
            invalid += 1
            continue
        collected.setdefault(slug, {}).setdefault(attempt, {})[part] = (
            STRIP.sub("", body),
            total,
        )

    missing = []
    for slug, attempts in collected.items():
        chosen = None
        gaps = []
        # Prefer the newest complete attempt; fall back to an older complete
        # one when a partial re-run left the newest attempt with a gap.
        for attempt in sorted(attempts, reverse=True):
            entries = attempts[attempt]
            declared = {t for _, t in entries.values() if t is not None}
            parts = {p: body for p, (body, _) in entries.items()}
            # A declared total is authoritative; without one, assume the
            # observed max. Either way the result must be contiguous from 1.
            expected = set(range(1, max(declared | {max(parts)}) + 1))
            absent = sorted(expected - set(parts))
            if absent:
                gaps.append((attempt, absent))
                continue
            chosen = (attempt, parts)
            break
        if chosen is None:
            missing.append((slug, gaps[0][0], gaps[0][1]))
            continue
        attempt, parts = chosen
        if gaps:
            skipped = ", ".join(str(g[0]) for g in gaps)
            print(
                f"::warning::newer attempt(s) {skipped} for {slug} are "
                f"incomplete; using complete attempt {attempt}",
                file=sys.stderr,
            )
        text = "".join(parts[i] for i in sorted(parts))
        with (out / f"{slug}.md").open("w", encoding="utf-8", newline="\n") as fh:
            fh.write(text)

    for slug, attempt, absent in missing:
        print(
            f"::error::missing review part(s) for {slug} at attempt "
            f"{attempt}: {','.join(map(str, absent))}",
            file=sys.stderr,
        )
    print(
        f"collected {len(collected) - len(missing)} review file(s) from "
        f"{sum(len(p) for a in collected.values() for p in a.values())} comment(s)"
    )
    return 1 if missing or invalid else 0


if __name__ == "__main__":
    out_dir = sys.argv[1] if len(sys.argv) > 1 else "claude-reviews"
    sys.exit(collect(sys.stdin, out_dir))
