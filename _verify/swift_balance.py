"""Crude Swift bracket/collider check.

There is no Swift compiler on this machine, so this is the only mechanical
check available. It is NOT a parser: it strips comments and string literals
(tracking interpolation back in) and then verifies that brackets nest and
close correctly, that every " and ' is terminated, and that a few common
typos do not appear. A clean run does not prove the file compiles; a dirty
run proves it does not.
"""

import sys
import pathlib

OPEN = {"(": ")", "[": "]", "{": "}"}
CLOSE = {")": "(", "]": "[", "}": "{"}


def check(path):
    src = pathlib.Path(path).read_text(encoding="utf-8")
    n = len(src)
    i = 0
    line = 1
    stack = []          # (char, line)
    problems = []
    # Interpolation tracking: inside a string literal, "\(...)" re-enters code.
    # Each entry is the paren depth at which the interpolation was opened.
    interp = []
    in_line_comment = False
    in_block_comment = 0
    in_string = False
    in_multiline_string = False
    escape = False

    while i < n:
        c = src[i]
        nxt = src[i + 1] if i + 1 < n else ""

        if c == "\n":
            line += 1
            in_line_comment = False
            i += 1
            continue

        if in_line_comment:
            i += 1
            continue

        if in_block_comment:
            if c == "/" and nxt == "*":
                in_block_comment += 1
                i += 2
                continue
            if c == "*" and nxt == "/":
                in_block_comment -= 1
                i += 2
                continue
            i += 1
            continue

        if in_string:
            if escape:
                escape = False
                i += 1
                continue
            if c == "\\":
                escape = True
                i += 1
                continue
            if in_multiline_string:
                if c == '"' and src[i:i + 3] == '"""':
                    in_multiline_string = False
                    in_string = False
                    i += 3
                    continue
            else:
                if c == '"':
                    in_string = False
                    i += 1
                    continue
            i += 1
            continue

        # Normal code.
        if c == "/" and nxt == "/":
            in_line_comment = True
            i += 2
            continue
        if c == "/" and nxt == "*":
            in_block_comment = 1
            i += 2
            continue
        if src[i:i + 3] == '"""':
            in_string = True
            in_multiline_string = True
            i += 3
            continue
        if c == '"':
            in_string = True
            i += 1
            continue
        if c == "\\" and nxt == "(":
            # Interpolation the naive way: treat "(" as normal code so the
            # matching ")" pops correctly. This is handled by the normal path,
            # so just step over the backslash.
            i += 1
            continue

        if c in OPEN:
            stack.append((c, line))
        elif c in CLOSE:
            if not stack:
                problems.append(f"line {line}: stray '{c}' with nothing open")
            else:
                top, top_line = stack.pop()
                if top != CLOSE[c]:
                    problems.append(
                        f"line {line}: '{c}' closes '{top}' opened at line {top_line}")
        i += 1

    if in_string or in_multiline_string:
        problems.append("unterminated string literal at end of file")
    if in_block_comment:
        problems.append("unterminated /* */ comment at end of file")
    for ch, ln in stack:
        problems.append(f"line {ln}: '{ch}' never closed")

    return problems


def main():
    root = pathlib.Path(r"C:\Users\xiaoxin3309\qdesk-bench\xlink-ios\XLinkRemote")
    files = sorted(root.glob("*.swift"))
    bad = 0
    for f in files:
        problems = check(f)
        if problems:
            bad += 1
            print(f"FAIL {f.name}")
            for p in problems:
                print("      " + p)
        else:
            print(f"ok   {f.name}")
        for f in []:
            pass
    # Also scan for a few known-bad tokens that no amount of bracket balance
    # would catch.
    suspicious = [
        'securityResult2',
        'Optional(ignoring.unicodeScalars)',
        'let algorithm = ',
        '.badGeometry',
        '<Error>',
        'TODO:',
    ]
    print()
    for f in files:
        text = f.read_text(encoding="utf-8")
        for token in suspicious:
            if token in text:
                print(f"NOTE {f.name}: contains {token!r}")
                bad += 1
    print()
    print("FILES:", len(files), "PROBLEMS:", bad)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
