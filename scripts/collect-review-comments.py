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
import pathlib
import re
import sys

MARKER = re.compile(
    r"<!-- gatellm-code-review:multi:[^:]+:(\d+):"
    r"([A-Za-z0-9][A-Za-z0-9._-]*)(?::(\d+)(?:/(\d+))?)? -->"
)
STRIP = re.compile(r"^<!-- gatellm-code-review:multi:[^\n]*-->\n?")


def collect(lines, out_dir):
    out = pathlib.Path(out_dir)
    out.mkdir(parents=True, exist_ok=True)
    # slug -> attempt -> part -> (body, declared_total)
    collected = {}
    for line in lines:
        line = line.strip()
        if not line:
            continue
        body = json.loads(line)["body"]
        m = MARKER.match(body)
        if not m:
            continue
        attempt, slug = int(m.group(1)), m.group(2)
        if slug in (".", ".."):
            continue
        part = int(m.group(3) or 1)
        total = int(m.group(4)) if m.group(4) else None
        collected.setdefault(slug, {}).setdefault(attempt, {})[part] = (
            STRIP.sub("", body),
            total,
        )

    missing = []
    for slug, attempts in collected.items():
        attempt = max(attempts)
        entries = attempts[attempt]
        declared = {t for _, t in entries.values() if t is not None}
        parts = {p: body for p, (body, _) in entries.items()}
        # A declared total is authoritative; without one, assume the observed
        # max. Either way the result must be contiguous from 1.
        expected = set(range(1, max(declared | {max(parts)}) + 1))
        absent = sorted(expected - set(parts))
        if absent:
            missing.append((slug, attempt, absent))
            continue
        text = "".join(parts[i] for i in sorted(parts))
        (out / f"{slug}.md").write_text(text, encoding="utf-8")

    for slug, attempt, absent in missing:
        print(
            f"::warning::missing review part(s) for {slug} at attempt "
            f"{attempt}: {','.join(map(str, absent))}",
            file=sys.stderr,
        )
    print(
        f"collected {len(collected) - len(missing)} review file(s) from "
        f"{sum(len(p) for a in collected.values() for p in a.values())} comment(s)"
    )
    return 1 if missing else 0


if __name__ == "__main__":
    out_dir = sys.argv[1] if len(sys.argv) > 1 else "claude-reviews"
    sys.exit(collect(sys.stdin, out_dir))
