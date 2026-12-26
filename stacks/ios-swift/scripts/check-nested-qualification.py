#!/usr/bin/env python3
"""Checks for redundant enclosing-type or Self prefixes on nested Swift types (SW7).

Run from .harness/stacks/ios-swift/scripts/swiftlint.sh; also runnable by hand:
    .harness/stacks/ios-swift/scripts/check-nested-qualification.py <path ...>

Enforces that code inside a type or `extension Owner` references nested types of
that enclosing scope without a redundant `Owner.` or `Self.` prefix:
  - Inside `struct TimelineCard` or `extension TimelineCard`, write `BarData` instead
    of `TimelineCard.BarData` or `Self.BarData`.
  - Enclosing static members called from nested types (`TimelineCard.chevronBars(...)`)
    and `Self.staticMember` are allowed.
  - Top-level extensions of nested types (`extension StepRow.Running`) do not bring
    `StepRow`'s sibling types into unqualified scope in Swift, so `StepRow.StatusTone`
    there is allowed.
  - Protocol associated types (such as `Self.Content` on `ViewModifier`) and shadowed
    nested type names are allowed.

Findings are printed in Xcode format (`path:line:col: error: message`). Exit code 1 on findings.
"""

import argparse
import os
import sys

TYPE_DECL_KEYWORDS = {"struct", "class", "enum", "actor", "extension"}
NON_DECL_PREV_TOKENS = {".", ":", "->", "import", "func", "var", "let", "case", "for", "in"}
CLASS_MODIFIER_FOLLOWERS = {"func", "var", "let", "subscript", "override", "final"}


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
        if ch in "{}()[],.:;=@<>":
            tokens.append(("punct", ch, i))
            i += 1
            continue
        start = i
        i += 1
        tokens.append(("other", text[start:i], start))
    return tokens


def _parse_type_or_extension_header(tokens, idx):
    """If tokens[idx] starts a nominal type or extension declaration, return (kind, name_parts, open_brace_idx).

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

    # Read qualified type name (`Foo` or `Foo.Bar`), skipping inline generic `<...>` on segments.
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

    # Scan header (conformances / `where` clause) to its opening `{`.
    paren = 0
    bracket = 0
    while j < n:
        val = tokens[j][1]
        if paren == 0 and bracket == 0:
            if val == "{":
                return kw, tuple(parts), j
            if val in ("}", ";"):
                return None
            # Reject single `=` (not `==`) in header, which indicates a statement/assignment rather than a type.
            if val == "=" and not (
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
        j += 1
    return None


def _parse_scopes(tokens):
    """Parse lexical type/extension scopes and collect direct nested type declarations.

    Returns (events, nested_types):
      - scope_by_token: dict mapping brace_open_idx -> scope tuple pushed at that `{`
      - nested_types: dict mapping owner_path tuple -> set of direct nested type names
      - decl_header_ranges: set of token indices belonging to type/extension headers before `{`
    """
    n = len(tokens)
    nested_types = {}
    # Stack entries: (brace_depth_before_open, path_tuple, is_type_scope)
    stack = []
    # Map token index of `{` to the full lexical scope stack active *inside* that brace.
    # Instead, we can run a single walk in pass 1 and pass 2 using the same scope logic.
    brace_depth = 0
    pending_open = {}  # open_brace_idx -> (kw, name_parts)
    header_tokens = set()

    i = 0
    while i < n:
        kind, val, _ = tokens[i]

        if kind == "ident" and val in TYPE_DECL_KEYWORDS:
            parsed = _parse_type_or_extension_header(tokens, i)
            if parsed is not None:
                kw, name_parts, open_idx = parsed
                # Only treat as a nominal declaration if we are not inside a function/closure body
                # (i.e. stack top, if any, is at the current brace_depth).
                parent_depth = stack[-1][0] + 1 if stack else 0
                if brace_depth == parent_depth:
                    pending_open[open_idx] = (kw, name_parts)
                    for h in range(i, open_idx):
                        header_tokens.add(h)
                    if kw != "extension" and stack and len(name_parts) == 1:
                        owner_path = stack[-1][1]
                        nested_types.setdefault(owner_path, set()).add(name_parts[0])

        elif kind == "ident" and val == "typealias":
            prev_val = tokens[i - 1][1] if i > 0 else None
            if prev_val not in NON_DECL_PREV_TOKENS and i + 1 < n and tokens[i + 1][0] == "ident":
                parent_depth = stack[-1][0] + 1 if stack else 0
                if stack and brace_depth == parent_depth:
                    owner_path = stack[-1][1]
                    nested_types.setdefault(owner_path, set()).add(tokens[i + 1][1])

        if val == "{":
            if i in pending_open:
                kw, name_parts = pending_open.pop(i)
                if kw == "extension":
                    # Top-level `extension A.B` pushes only `("A", "B")`, not `("A",)`.
                    path = name_parts
                elif stack:
                    path = stack[-1][1] + name_parts
                else:
                    path = name_parts
                stack.append((brace_depth, path))
            brace_depth += 1
        elif val == "}":
            brace_depth -= 1
            while stack and brace_depth <= stack[-1][0]:
                stack.pop()
        i += 1

    return nested_types, header_tokens


def _check_file(source, tokens, nested_types, header_tokens):
    """Find redundant enclosing-type and `Self.` prefixes on nested types in one file."""
    findings = []
    n = len(tokens)
    stack = []  # (brace_depth_before_open, path_tuple)
    pending_open = {}
    brace_depth = 0

    i = 0
    while i < n:
        kind, val, offset = tokens[i]

        if kind == "ident" and val in TYPE_DECL_KEYWORDS:
            parsed = _parse_type_or_extension_header(tokens, i)
            if parsed is not None:
                kw, name_parts, open_idx = parsed
                parent_depth = stack[-1][0] + 1 if stack else 0
                if brace_depth == parent_depth:
                    pending_open[open_idx] = (kw, name_parts)

        if val == "{":
            if i in pending_open:
                kw, name_parts = pending_open.pop(i)
                if kw == "extension":
                    path = name_parts
                elif stack:
                    path = stack[-1][1] + name_parts
                else:
                    path = name_parts
                stack.append((brace_depth, path))
            brace_depth += 1
            i += 1
            continue

        if val == "}":
            brace_depth -= 1
            while stack and brace_depth <= stack[-1][0]:
                stack.pop()
            i += 1
            continue

        if not stack or i in header_tokens or kind != "ident":
            i += 1
            continue

        prev_val = tokens[i - 1][1] if i > 0 else None
        if prev_val == ".":
            i += 1
            continue

        # Check `Self.<NestedType>` directly targeting a nested type of the innermost scope.
        if val == "Self" and i + 2 < n and tokens[i + 1][1] == "." and tokens[i + 2][0] == "ident":
            member = tokens[i + 2][1]
            inner_path = stack[-1][1]
            if member in nested_types.get(inner_path, ()):
                line, col = source.position(offset)
                findings.append(
                    f"{source.path}:{line}:{col}: error: "
                    f"Redundant 'Self.' prefix on nested type '{member}'; write '{member}' directly (SW7)."
                )
                i += 3
                continue

        # Check `<Owner>.<NestedType>` (or `<Outer>.<Inner>.<SubType>`) matching an active lexical scope.
        # Walk from innermost to outermost scope on the stack so the longest matching prefix wins.
        matched = False
        for scope_idx in range(len(stack) - 1, -1, -1):
            scope_path = stack[scope_idx][1]
            # Candidate prefixes that denote `scope_path`:
            # - full path segments: e.g. `("Outer", "Inner")` -> `Outer.Inner.`
            # - simple name if `scope_idx` is the innermost or uniquely named: `("Inner",)` -> `Inner.`
            candidates = [scope_path]
            if len(scope_path) > 1:
                candidates.append((scope_path[-1],))

            for prefix_parts in candidates:
                plen = len(prefix_parts)
                # Need tokens: p0 . p1 ... . p_{k-1} . Member
                end_member_idx = i + 2 * plen
                if end_member_idx >= n:
                    continue
                ok = True
                for k, part in enumerate(prefix_parts):
                    if tokens[i + 2 * k][0] != "ident" or tokens[i + 2 * k][1] != part:
                        ok = False
                        break
                    if tokens[i + 2 * k + 1][1] != ".":
                        ok = False
                        break
                if not ok or tokens[end_member_idx][0] != "ident":
                    continue

                member = tokens[end_member_idx][1]
                if member not in nested_types.get(scope_path, ()):
                    continue

                # Skip if a more deeply nested active scope shadows `member`.
                shadowed = any(
                    member in nested_types.get(stack[inner_idx][1], ())
                    for inner_idx in range(scope_idx + 1, len(stack))
                )
                if shadowed:
                    continue

                # Skip `typealias X = Owner.X` re-export pattern.
                if (
                    i >= 3
                    and tokens[i - 1][1] == "="
                    and tokens[i - 2][0] == "ident"
                    and tokens[i - 2][1] == member
                    and tokens[i - 3][1] == "typealias"
                ):
                    continue

                prefix_str = ".".join(prefix_parts)
                line, col = source.position(offset)
                findings.append(
                    f"{source.path}:{line}:{col}: error: "
                    f"Redundant '{prefix_str}.' prefix inside '{'.'.join(scope_path)}'; "
                    f"write '{member}' directly (SW7)."
                )
                i = end_member_idx + 1
                matched = True
                break
            if matched:
                break

        if not matched:
            i += 1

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
    parser = argparse.ArgumentParser(
        description="Check for redundant enclosing-type or Self prefixes on nested Swift types (SW7)."
    )
    parser.add_argument("paths", nargs="+", help="Swift files or directories to scan.")
    args = parser.parse_args()

    parsed_files = []
    nested_types = {}

    for path in iter_swift_files(args.paths):
        with open(path, encoding="utf-8") as f:
            text = f.read()
        source = Source(os.path.abspath(path), text)
        tokens = tokenize(text)
        file_nested, header_tokens = _parse_scopes(tokens)
        for owner, children in file_nested.items():
            nested_types.setdefault(owner, set()).update(children)
        parsed_files.append((source, tokens, header_tokens))

    all_findings = []
    for source, tokens, header_tokens in parsed_files:
        all_findings.extend(_check_file(source, tokens, nested_types, header_tokens))

    for finding in all_findings:
        print(finding)
    return 1 if all_findings else 0


if __name__ == "__main__":
    sys.exit(main())
