#!/usr/bin/env python3
"""Split one review into marker-tagged PR-comment parts.

Usage: chunk-review-comment.py <src> <slug> <run_id> <attempt> <base>

Writes <base>-<i>.md (i from 1) and prints their paths, one per line. Each
body stays under 60000 UTF-8 bytes: GitHub counts "characters", and for UTF-8
bytes >= characters, so the byte bound is strictly safe under the 65536 limit.
The marker also carries the total, so an interrupted post cannot look complete.
"""
import pathlib
import sys

LIMIT = 60000


def split_parts(text, limit=LIMIT):
    parts, current, used = [], [], 0
    for ch in text:
        width = len(ch.encode("utf-8"))
        if used + width > limit:
            parts.append("".join(current))
            current, used = [], 0
        current.append(ch)
        used += width
    parts.append("".join(current))
    return parts


def main(argv):
    if len(argv) != 6:
        print(
            "usage: chunk-review-comment.py <src> <slug> <run_id> <attempt> <base>",
            file=sys.stderr,
        )
        return 2
    src, slug, run_id, attempt, base = argv[1:]
    text = pathlib.Path(src).read_text(encoding="utf-8")
    parts = split_parts(text) or [""]
    total = len(parts)
    paths = []
    for i, part in enumerate(parts, 1):
        p = pathlib.Path(f"{base}-{i}.md")
        p.write_text(
            f"<!-- gatellm-code-review:multi:{run_id}:{attempt}:{slug}:{i}/{total} -->\n{part}",
            encoding="utf-8",
        )
        paths.append(str(p))
    print("\n".join(paths))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
