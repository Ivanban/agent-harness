#!/usr/bin/env python3
"""Checks SwiftUI View bodies for heavy let preambles and inline closure bindings (SW11).

Run from .harness/stacks/ios-swift/scripts/swiftlint.sh; also runnable by hand:
    .harness/stacks/ios-swift/scripts/check-view-body.py [--max-bindings N] <path ...>

Enforces two invariants on top-level statements of `var body: some View` and
`func body(content: Content) -> some View`:
  1. At most N top-level `let`/`var` bindings (default 3; excludes `@Bindable var` and
     conditional bindings such as `if let` / `guard let`).
  2. No top-level closure bindings (`let x = { ... }`, `let x: (...) -> ... = { ... }`,
     or immediately-invoked closures `= { ... }()`).

Findings are printed in Xcode format (`path:line:col: error: message`). Exit code 1 on findings.
"""

import argparse
import os
import sys

DEFAULT_MAX_BINDINGS = 3
NON_DECL_PREV_TOKENS = {"if", "guard", "while", "case", "for", ",", "."}
EXEMPT_WRAPPERS = {"Bindable"}


class Source:
    def __init__(self, path, text):
        self.path = path
        self.text = text
        self.line_starts = [0]
        idx = 0
        while True:
            nl = text.find("\n", idx)
            if nl == -1:
                break
            self.line_starts.append(nl + 1)
            idx = nl + 1

    def position(self, offset):
        lo, hi = 0, len(self.line_starts) - 1
        while lo < hi:
            mid = (lo + hi + 1) // 2
            if self.line_starts[mid] <= offset:
                lo = mid
            else:
                hi = mid - 1
        return lo + 1, offset - self.line_starts[lo] + 1


def skip_string(text, i, n):
    """Advance past a Swift string literal (regular, multiline, or raw `#\"...\"#`)."""
    hashes = 0
    while i < n and text[i] == "#":
        hashes += 1
        i += 1
    if i >= n or text[i] != '"':
        return i
    if text[i:i + 3] == '"""':
        delim = '"""' + "#" * hashes
        i += 3
        end = text.find(delim, i)
        return n if end == -1 else end + len(delim)
    i += 1
    closing = '"' + "#" * hashes
    escape_prefix = "\\" + "#" * hashes
    while i < n:
        if text.startswith(escape_prefix, i):
            after = i + len(escape_prefix)
            if after < n and text[after] == "(":
                # Balance string interpolation `\(...)`.
                i = after + 1
                depth = 1
                while i < n and depth > 0:
                    ch = text[i]
                    if ch == "(":
                        depth += 1
                        i += 1
                    elif ch == ")":
                        depth -= 1
                        i += 1
                    elif ch == '"' or (ch == "#" and _starts_raw_string(text, i, n)):
                        i = skip_string(text, i, n)
                    else:
                        i += 1
            else:
                i = after + 1
            continue
        if text.startswith(closing, i):
            return i + len(closing)
        if text[i] == "\n":
            return i + 1
        i += 1
    return n


def _starts_raw_string(text, i, n):
    j = i
    while j < n and text[j] == "#":
        j += 1
    return j > i and j < n and text[j] == '"'


def tokenize(text):
    """Tokenize Swift source into (kind, value, offset), stripping comments and strings."""
    tokens = []
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if ch.isspace():
            i += 1
            continue
        if ch == "/" and i + 1 < n:
            nxt = text[i + 1]
            if nxt == "/":
                nl = text.find("\n", i + 2)
                i = n if nl == -1 else nl + 1
                continue
            if nxt == "*":
                i += 2
                depth = 1
                while i < n and depth > 0:
                    if text[i:i + 2] == "/*":
                        depth += 1
                        i += 2
                    elif text[i:i + 2] == "*/":
                        depth -= 1
                        i += 2
                    else:
                        i += 1
                continue
        if ch == '"' or (ch == "#" and _starts_raw_string(text, i, n)):
            start = i
            i = skip_string(text, i, n)
            tokens.append(("string", '""', start))
            continue
        if ch == "`":
            start = i
            end = text.find("`", i + 1)
            if end == -1:
                i += 1
            else:
                tokens.append(("ident", text[start:end + 1], start))
                i = end + 1
            continue
        if ch.isalpha() or ch == "_":
            start = i
            i += 1
            while i < n and (text[i].isalnum() or text[i] == "_"):
                i += 1
            tokens.append(("ident", text[start:i], start))
            continue
        if ch == "-" and i + 1 < n and text[i + 1] == ">":
            tokens.append(("punct", "->", i))
            i += 2
            continue
        if ch in "{}()[],.:;=@":
            tokens.append(("punct", ch, i))
            i += 1
            continue
        # Other operators/numbers
        start = i
        i += 1
        tokens.append(("other", text[start:i], start))
    return tokens


def match_some_view(tokens, idx):
    """If tokens[idx:] starts with `some [SwiftUI.]View {`, return the index of `{`, else None."""
    n = len(tokens)
    if idx + 2 >= n or tokens[idx][1] != "some":
        return None
    j = idx + 1
    if j + 2 < n and tokens[j][1] == "SwiftUI" and tokens[j + 1][1] == ".":
        j += 2
    if j + 1 < n and tokens[j][1] == "View" and tokens[j + 1][1] == "{":
        return j + 1
    return None


def find_bodies(tokens):
    """Yield (header_offset, open_brace_index, close_brace_index) for each SwiftUI View body."""
    n = len(tokens)
    i = 0
    while i < n:
        tok = tokens[i][1]
        open_brace = None
        if tok == "var" and i + 2 < n and tokens[i + 1][1] == "body" and tokens[i + 2][1] == ":":
            open_brace = match_some_view(tokens, i + 3)
        elif tok == "func" and i + 2 < n and tokens[i + 1][1] == "body" and tokens[i + 2][1] == "(":
            # Skip parameter list `(...)`
            j = i + 3
            depth = 1
            while j < n and depth > 0:
                if tokens[j][1] == "(":
                    depth += 1
                elif tokens[j][1] == ")":
                    depth -= 1
                j += 1
            if j < n and tokens[j][1] == "->":
                open_brace = match_some_view(tokens, j + 1)

        if open_brace is not None:
            depth = 1
            j = open_brace + 1
            while j < n and depth > 0:
                if tokens[j][1] == "{":
                    depth += 1
                elif tokens[j][1] == "}":
                    depth -= 1
                j += 1
            if depth == 0:
                yield (tokens[i][2], open_brace, j - 1)
                i = open_brace + 1
                continue
        i += 1


def is_closure_rhs(tokens, eq_idx, end_idx):
    """Return True if the initializer right after `=` starts with a closure `{` (optionally `@Attr {`)."""
    j = eq_idx + 1
    while j < end_idx and tokens[j][1] == "@":
        j += 1
        if j < end_idx and tokens[j][0] == "ident":
            j += 1
        if j < end_idx and tokens[j][1] == "(":
            depth = 1
            j += 1
            while j < end_idx and depth > 0:
                if tokens[j][1] == "(":
                    depth += 1
                elif tokens[j][1] == ")":
                    depth -= 1
                j += 1
    return j < end_idx and tokens[j][1] == "{"


def check_body(source, tokens, header_offset, open_idx, close_idx, max_bindings):
    findings = []
    brace = 0
    paren = 0
    bracket = 0
    decl_offsets = []

    i = open_idx + 1
    while i < close_idx:
        kind, val, offset = tokens[i]
        if brace == 0 and paren == 0 and bracket == 0 and kind == "ident" and val in ("let", "var"):
            prev_val = tokens[i - 1][1] if i > open_idx + 1 else "{"
            prev2_val = tokens[i - 2][1] if i > open_idx + 2 else None
            is_exempt_wrapper = prev2_val == "@" and prev_val in EXEMPT_WRAPPERS
            if prev_val not in NON_DECL_PREV_TOKENS and not is_exempt_wrapper:
                decl_offsets.append(offset)
                # Look ahead at depth 0 for `=` to detect local closure bindings.
                j = i + 1
                sb, sp, sk = 0, 0, 0
                while j < close_idx:
                    t = tokens[j][1]
                    if sb == 0 and sp == 0 and sk == 0:
                        if t == "=":
                            if is_closure_rhs(tokens, j, close_idx):
                                line, col = source.position(offset)
                                findings.append(
                                    f"{source.path}:{line}:{col}: error: "
                                    "Do not define a local closure binding in View body; "
                                    "use a separate View struct, method, or value struct outside body (SW11)."
                                )
                            break
                        if t in (";", "let", "var", "if", "switch", "for", "return"):
                            break
                    if t == "{":
                        sb += 1
                    elif t == "}":
                        sb -= 1
                    elif t == "(":
                        sp += 1
                    elif t == ")":
                        sp -= 1
                    elif t == "[":
                        sk += 1
                    elif t == "]":
                        sk -= 1
                    j += 1

        if val == "{":
            brace += 1
        elif val == "}":
            brace -= 1
        elif val == "(":
            paren += 1
        elif val == ")":
            paren -= 1
        elif val == "[":
            bracket += 1
        elif val == "]":
            bracket -= 1
        i += 1

    if len(decl_offsets) > max_bindings:
        line, col = source.position(header_offset)
        findings.append(
            f"{source.path}:{line}:{col}: error: "
            f"View body has {len(decl_offsets)} top-level bindings (limit {max_bindings}); "
            "extract derived data into a value struct or helper outside body (SW11)."
        )
    return findings


def iter_swift_files(roots):
    for root in roots:
        if os.path.isfile(root):
            if root.endswith(".swift"):
                yield root
            continue
        if not os.path.isdir(root):
            continue
        for dirpath, dirnames, filenames in os.walk(root):
            dirnames[:] = sorted(d for d in dirnames if d not in (".build", "DerivedData", ".git"))
            for name in sorted(filenames):
                if name.endswith(".swift"):
                    yield os.path.join(dirpath, name)


def main():
    parser = argparse.ArgumentParser(description="Check SwiftUI View bodies for heavy let preambles (SW11).")
    parser.add_argument(
        "--max-bindings",
        type=int,
        default=int(os.environ.get("VIEW_BODY_MAX_BINDINGS", DEFAULT_MAX_BINDINGS)),
        help=f"Maximum top-level let/var bindings in View body (default: {DEFAULT_MAX_BINDINGS}).",
    )
    parser.add_argument("paths", nargs="+", help="Swift files or directories to scan.")
    args = parser.parse_args()

    all_findings = []
    for path in iter_swift_files(args.paths):
        with open(path, encoding="utf-8") as f:
            text = f.read()
        if "some View" not in text:
            continue
        source = Source(os.path.abspath(path), text)
        tokens = tokenize(text)
        for header_offset, open_idx, close_idx in find_bodies(tokens):
            all_findings.extend(check_body(source, tokens, header_offset, open_idx, close_idx, args.max_bindings))

    for finding in all_findings:
        print(finding)
    return 1 if all_findings else 0


if __name__ == "__main__":
    sys.exit(main())
