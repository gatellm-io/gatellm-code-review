#!/usr/bin/env python3
"""Verify that every planned model leg produced a collected review file.

Usage: EXPECTED_MATRIX='[{"slug": "m0-..."}]' verify-review-outputs.py <dir>

The summarize job runs this after collection. A leg that never posted a
comment would otherwise be omitted from the summary without a trace.
"""
import json
import os
import pathlib
import sys


def main(argv):
    out = pathlib.Path(argv[1] if len(argv) > 1 else "claude-reviews")
    try:
        matrix = json.loads(os.environ.get("EXPECTED_MATRIX") or "[]")
        if not isinstance(matrix, list):
            raise ValueError("EXPECTED_MATRIX must be a JSON array")
        slugs = []
        for entry in matrix:
            slug = entry["slug"] if isinstance(entry, dict) else None
            if not isinstance(slug, str) or not slug:
                raise ValueError(f"matrix entry without a slug: {entry!r}")
            slugs.append(slug)
    except (json.JSONDecodeError, KeyError, TypeError, ValueError) as error:
        print(f"::error::invalid EXPECTED_MATRIX: {error}", file=sys.stderr)
        return 1
    missing = [slug for slug in slugs if not (out / f"{slug}.md").is_file()]
    if missing:
        print(
            "::error::no review output collected for expected model leg(s): "
            + ",".join(missing),
            file=sys.stderr,
        )
        return 1
    if slugs:
        expected = set(slugs)
        extra = sorted(
            path.stem for path in out.glob("*.md") if path.stem not in expected
        )
        if extra:
            print(
                "::error::unexpected review file(s) for unplanned model leg(s): "
                + ",".join(extra),
                file=sys.stderr,
            )
            return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
