#!/usr/bin/env python3
"""Reassemble multi-model review comments into claude-reviews/<slug>.md.

Reads the JSON-per-line output of `gh api ... --jq '.[] | {body}'` from stdin.
Long reviews are posted as several marker-tagged parts; this stitches them in
order and fails (non-zero) if a part is missing so a partial post cannot be
silently summarized.
"""
import json
import pathlib
import re
import sys

MARKER = re.compile(
    r"<!-- gatellm-code-review:multi:[^:]+:\d+:"
    r"([A-Za-z0-9][A-Za-z0-9._-]*)(?::(\d+))? -->"
)
STRIP = re.compile(r"^<!-- gatellm-code-review:multi:[^\n]*-->\n?")


def collect(lines, out_dir):
    out = pathlib.Path(out_dir)
    out.mkdir(parents=True, exist_ok=True)
    collected = {}
    for line in lines:
        line = line.strip()
        if not line:
            continue
        body = json.loads(line)["body"]
        m = MARKER.match(body)
        if not m:
            continue
        slug = m.group(1)
        if slug in (".", ".."):
            continue
        part = int(m.group(2) or 1)
        collected.setdefault(slug, {})[part] = STRIP.sub("", body)

    missing = []
    for slug, parts in collected.items():
        expected = set(range(1, max(parts) + 1))
        absent = sorted(expected - set(parts))
        if absent:
            missing.append((slug, absent))
            continue
        text = "".join(parts[i] for i in sorted(parts))
        (out / f"{slug}.md").write_text(text, encoding="utf-8")

    for slug, absent in missing:
        print(
            f"::warning::missing review part(s) for {slug}: "
            f"{','.join(map(str, absent))}",
            file=sys.stderr,
        )
    print(
        f"collected {len(collected) - len(missing)} review file(s) from "
        f"{sum(len(p) for p in collected.values())} comment(s)"
    )
    return 1 if missing else 0


if __name__ == "__main__":
    out_dir = sys.argv[1] if len(sys.argv) > 1 else "claude-reviews"
    sys.exit(collect(sys.stdin, out_dir))
