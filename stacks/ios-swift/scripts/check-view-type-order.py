#!/usr/bin/env python3
"""Checks SwiftUI View-first type ordering within types and extensions (SW12).

Run from .harness/stacks/ios-swift/scripts/swiftlint.sh; also runnable by hand:
    .harness/stacks/ios-swift/scripts/check-view-type-order.py <path ...>

Enforces two invariants on nested nominal type declarations (`struct`, `enum`,
`class`, `actor`) inside types and extensions:
  1. Inside a `View` type that declares `var body: some View`, nested types
     appear below `var body`.
  2. Within any type or `extension` scope that contains nested `View` types
     alongside non-`View` types (`struct`, `enum`, `class`, `actor`,
     `ViewModifier`, etc.), all `View` types appear before non-`View` types.

Top-level `#Preview` helpers at the bottom of a view file (SW6) are not checked.
Findings are printed in Xcode format (`path:line:col: error: message`). Exit code 1 on findings.
"""

import argparse
import os
import sys

TYPE_DECL_KEYWORDS = {"struct", "class", "enum", "actor", "extension"}
NON_DECL_PREV_TOKENS = {".", ":", "->", "import", "func", "var", "let", "case", "for", "in", "typealias"}
CLASS_MODIFIER_FOLLOWERS = {"func", "var", "let", "subscript", "override", "final"}

VIEW_CONFORMANCES = {
    ("View",),
    ("SwiftUI", ".", "View"),
    ("UIViewRepresentable",),
    ("SwiftUI", ".", "UIViewRepresentable"),
    ("UIViewControllerRepresentable",),
    ("SwiftUI", ".", "UIViewControllerRepresentable"),
    ("NSViewRepresentable",),
    ("SwiftUI", ".", "NSViewRepresentable"),
    ("NSViewControllerRepresentable",),
    ("SwiftUI", ".", "NSViewControllerRepresentable"),
}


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


def _starts_raw_string(text, i, n):
    j = i
    while j < n and text[j] == "#":
        j += 1
    return j > i and j < n and text[j] == '"'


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
        if ch in "{}()[],.:;=@<>&":
            tokens.append(("punct", ch, i))
            i += 1
            continue
        start = i
        i += 1
        tokens.append(("other", text[start:i], start))
    return tokens


def _strip_leading_attributes(seg):
    """Drop leading Swift attributes (e.g. `@unchecked`, `@MainActor`, `@available(...)`) from token values."""
    i = 0
    n = len(seg)
    while i < n and seg[i] == "@":
        i += 1
        if i < n:
            i += 1
        if i < n and seg[i] == "(":
            depth = 1
            i += 1
            while i < n and depth > 0:
                if seg[i] == "(":
                    depth += 1
                elif seg[i] == ")":
                    depth -= 1
                i += 1
    return tuple(seg[i:])


def _conforms_to_view(tokens, colon_idx, open_brace_idx):
    """Return True if an inheritance list between `:` and `{` (before `where`) conforms to View."""
    paren = 0
    bracket = 0
    angle = 0
    current = []

    def check_segment(seg):
        return _strip_leading_attributes(seg) in VIEW_CONFORMANCES

    k = colon_idx + 1
    while k < open_brace_idx:
        val = tokens[k][1]
        if paren == 0 and bracket == 0 and angle == 0:
            if val == "where":
                break
            if val in (",", "&"):
                if check_segment(current):
                    return True
                current = []
                k += 1
                continue
        if val == "(":
            paren += 1
        elif val == ")":
            paren -= 1
        elif val == "[":
            bracket += 1
        elif val == "]":
            bracket -= 1
        elif val == "<":
            angle += 1
        elif val == ">":
            angle -= 1
        current.append(val)
        k += 1

    return check_segment(current)


def _parse_type_or_extension_header(tokens, idx):
    """If tokens[idx] starts a nominal type or extension declaration, return (kind, name, is_view, open_brace_idx).

    Returns None when the keyword is not a declaration (e.g. `class func`, `protocol P: class`).
    """
    n = len(tokens)
    kw = tokens[idx][1]
    if kw not in TYPE_DECL_KEYWORDS:
        return None
    if idx > 0 and tokens[idx - 1][1] in NON_DECL_PREV_TOKENS:
        return None
    if idx + 1 >= n or tokens[idx + 1][0] != "ident":
        return None
    if kw == "class" and tokens[idx + 1][1] in CLASS_MODIFIER_FOLLOWERS:
        return None

    parts = [tokens[idx + 1][1]]
    j = idx + 2
    while j < n:
        if tokens[j][1] == "<":
            depth = 1
            j += 1
            while j < n and depth > 0:
                if tokens[j][1] == "<":
                    depth += 1
                elif tokens[j][1] == ">":
                    depth -= 1
                elif tokens[j][1] in ("{", "}", ";"):
                    return None
                j += 1
            continue
        if tokens[j][1] == "." and j + 1 < n and tokens[j + 1][0] == "ident":
            parts.append(tokens[j + 1][1])
            j += 2
            continue
        break

    colon_idx = None
    paren = 0
    bracket = 0
    angle = 0
    while j < n:
        val = tokens[j][1]
        if paren == 0 and bracket == 0 and angle == 0:
            if val == ":" and colon_idx is None:
                colon_idx = j
            elif val == "{":
                is_view = False
                if kw != "extension" and colon_idx is not None:
                    is_view = _conforms_to_view(tokens, colon_idx, j)
                return kw, ".".join(parts), is_view, j
            elif val in ("}", ";"):
                return None
            elif val == "=" and not (
                (j + 1 < n and tokens[j + 1][1] == "=") or (j > 0 and tokens[j - 1][1] == "=")
            ):
                return None
        if val == "(":
            paren += 1
        elif val == ")":
            paren -= 1
        elif val == "[":
            bracket += 1
        elif val == "]":
            bracket -= 1
        elif val == "<":
            angle += 1
        elif val == ">":
            angle -= 1
        j += 1
    return None


def _match_some_view(tokens, idx):
    """If tokens[idx:] starts with `some [SwiftUI.]View {`, return True."""
    n = len(tokens)
    if idx + 2 >= n or tokens[idx][1] != "some":
        return False
    j = idx + 1
    if j + 2 < n and tokens[j][1] == "SwiftUI" and tokens[j + 1][1] == ".":
        j += 2
    return j + 1 < n and tokens[j][1] == "View" and tokens[j + 1][1] == "{"


class _Scope:
    def __init__(self, brace_depth_before_open, kind, name, is_view):
        self.brace_depth_before_open = brace_depth_before_open
        self.kind = kind
        self.name = name
        self.is_view = is_view
        self.body_offset = None
        self.child_types = []  # list of (offset, name, is_view)

    @property
    def label(self):
        return f"extension {self.name}" if self.kind == "extension" else self.name


def _evaluate_scope(source, scope):
    findings = []

    # 1. Inside a View type that defines `var body: some View`, nested types belong below `var body`.
    if scope.is_view and scope.body_offset is not None:
        for offset, name, _ in scope.child_types:
            if offset < scope.body_offset:
                line, col = source.position(offset)
                findings.append(
                    (
                        line,
                        col,
                        f"{source.path}:{line}:{col}: error: "
                        f"Declare nested type '{name}' below 'var body' in '{scope.label}' (SW12).",
                    )
                )

    # 2. Within any type or extension scope, declare View types before non-View types.
    first_non_view = None
    for offset, name, child_is_view in scope.child_types:
        if not child_is_view:
            if first_non_view is None:
                first_non_view = name
        elif first_non_view is not None:
            line, col = source.position(offset)
            findings.append(
                (
                    line,
                    col,
                    f"{source.path}:{line}:{col}: error: "
                    f"Declare View type '{name}' before non-View type '{first_non_view}' "
                    f"in '{scope.label}' (SW12).",
                )
            )

    return findings


def check_file(source, tokens):
    findings = []
    n = len(tokens)
    stack = []
    pending_open = {}
    brace_depth = 0

    i = 0
    while i < n:
        kind, val, offset = tokens[i]
        parent_depth = stack[-1].brace_depth_before_open + 1 if stack else 0

        if brace_depth == parent_depth and kind == "ident":
            if val in TYPE_DECL_KEYWORDS:
                parsed = _parse_type_or_extension_header(tokens, i)
                if parsed is not None:
                    decl_kind, name, is_view, open_idx = parsed
                    pending_open[open_idx] = (decl_kind, name, is_view)
                    if decl_kind != "extension" and stack:
                        stack[-1].child_types.append((offset, name, is_view))
            elif (
                val == "var"
                and stack
                and stack[-1].is_view
                and stack[-1].body_offset is None
                and (i == 0 or tokens[i - 1][1] != ".")
                and i + 2 < n
                and tokens[i + 1][1] == "body"
                and tokens[i + 2][1] == ":"
                and _match_some_view(tokens, i + 3)
            ):
                stack[-1].body_offset = offset

        if val == "{":
            if i in pending_open:
                decl_kind, name, is_view = pending_open.pop(i)
                full_name = name
                if decl_kind != "extension" and stack:
                    full_name = f"{stack[-1].name}.{name}"
                stack.append(_Scope(brace_depth, decl_kind, full_name, is_view))
            brace_depth += 1
        elif val == "}":
            brace_depth -= 1
            while stack and brace_depth <= stack[-1].brace_depth_before_open:
                closed = stack.pop()
                findings.extend(_evaluate_scope(source, closed))
        i += 1

    findings.sort(key=lambda item: (item[0], item[1]))
    return [msg for _, _, msg in findings]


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
    parser = argparse.ArgumentParser(
        description="Check SwiftUI View-first type ordering within types and extensions (SW12)."
    )
    parser.add_argument("paths", nargs="+", help="Swift files or directories to scan.")
    args = parser.parse_args()

    all_findings = []
    for path in iter_swift_files(args.paths):
        with open(path, encoding="utf-8") as f:
            text = f.read()
        if "View" not in text:
            continue
        source = Source(os.path.abspath(path), text)
        tokens = tokenize(text)
        all_findings.extend(check_file(source, tokens))

    for finding in all_findings:
        print(finding)
    return 1 if all_findings else 0


if __name__ == "__main__":
    sys.exit(main())
