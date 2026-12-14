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
    """Split on UTF-8 byte limits, preferring the last newline before the cut."""
    parts = []
    remaining = text
    while True:
        used = 0
        cut = 0
        for ch in remaining:
            width = len(ch.encode("utf-8"))
            if used + width > limit:
                break
            used += width
            cut += 1
        if cut >= len(remaining):
            parts.append(remaining)
            break
        head = remaining[:cut]
        # Keep fenced blocks, tables and lines intact where possible; only an
        # overlong single line falls back to a hard byte split.
        newline = head.rfind("\n")
        if newline > 0:
            parts.append(remaining[: newline + 1])
            remaining = remaining[newline + 1 :]
        else:
            parts.append(head)
            remaining = remaining[cut:]
        if not remaining:
            break
    return parts or [""]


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
        with p.open("w", encoding="utf-8", newline="\n") as fh:
            fh.write(
                f"<!-- gatellm-code-review:multi:{run_id}:{attempt}:{slug}:{i}/{total} -->\n{part}"
            )
        paths.append(str(p))
    print("\n".join(paths))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
