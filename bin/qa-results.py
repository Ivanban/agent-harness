#!/usr/bin/env python3
"""Extracts active-round Results rows from a QA markdown file.

Output format (tab-separated, one row per use case):
    <number>\t<result_lower>\t<has_comment: 0 or 1>

Handles both the standard layout (reviewer appends rows to the last "## Results"
table) and split layouts where a reviewer or planner added a separate Results
table under another heading (for example "## Added by review 1").
Pure Python stdlib.
"""

from __future__ import annotations

import re
import sys
from dataclasses import dataclass
from pathlib import Path

FENCE_RE = re.compile(r"^\s*(```|~~~)")
HEADING_RE = re.compile(r"^(#{2,3})\s+(.*?)\s*$")
MAIN_RESULTS_RE = re.compile(r"^results\b", re.IGNORECASE)
ROUND_RE = re.compile(r"\bround\s+(\d+)\b", re.IGNORECASE)
ADDED_BY_REVIEW_RE = re.compile(r"^added\s+by\s+review\b", re.IGNORECASE)
QA_TAG_RE = re.compile(r"\bqa(\d+)-", re.IGNORECASE)
RESULTS_COL3_RE = re.compile(r"\b(pass|fail|result|status)\b", re.IGNORECASE)
SEP_CELL_RE = re.compile(r":?-{1,}:?")
USE_CASE_NUM_RE = re.compile(r"^\d+$")


@dataclass
class ResultsTable:
    heading: str
    heading_line: int
    line: int
    rows: list[tuple[str, str, int]]
    is_main: bool
    round_num: int | None


def split_table_row(line: str) -> list[str]:
    s = line.strip()
    if s.startswith("|"):
        s = s[1:]
    if s.endswith("|"):
        s = s[:-1]
    cells: list[str] = []
    buf: list[str] = []
    escaped = False
    for ch in s:
        if escaped:
            buf.append(ch)
            escaped = False
        elif ch == "\\":
            escaped = True
        elif ch == "|":
            cells.append("".join(buf).strip())
            buf = []
        else:
            buf.append(ch)
    if escaped:
        buf.append("\\")
    cells.append("".join(buf).strip())
    return cells


def is_separator_row(line: str) -> bool:
    s = line.strip()
    if "|" not in s:
        return False
    cells = split_table_row(s)
    return bool(cells) and all(SEP_CELL_RE.fullmatch(c) for c in cells)


def is_results_header(cells: list[str]) -> bool:
    return (
        len(cells) >= 3
        and cells[0] == "#"
        and bool(RESULTS_COL3_RE.search(cells[2]))
    )


def parse_results_tables(text: str) -> list[ResultsTable]:
    lines = text.splitlines()
    tables: list[ResultsTable] = []
    in_fence = False
    fence_marker = ""
    heading = ""
    heading_line = 0
    i = 0
    n = len(lines)

    while i < n:
        line = lines[i]
        fm = FENCE_RE.match(line)
        if fm:
            marker = fm.group(1)
            if not in_fence:
                in_fence = True
                fence_marker = marker
            elif marker == fence_marker:
                in_fence = False
                fence_marker = ""
            i += 1
            continue
        if in_fence:
            i += 1
            continue

        hm = HEADING_RE.match(line)
        if hm:
            level = len(hm.group(1))
            title = hm.group(2).strip()
            if level == 2 or MAIN_RESULTS_RE.match(title) or ADDED_BY_REVIEW_RE.match(title):
                heading = title
                heading_line = i + 1
            i += 1
            continue

        if (
            line.lstrip().startswith("|")
            and i + 1 < n
            and is_separator_row(lines[i + 1])
        ):
            header_cells = split_table_row(line)
            if is_results_header(header_cells):
                table_line = i + 1
                rows: list[tuple[str, str, int]] = []
                i += 2
                while i < n and lines[i].lstrip().startswith("|"):
                    cells = split_table_row(lines[i])
                    if cells and USE_CASE_NUM_RE.fullmatch(cells[0]):
                        num = cells[0]
                        result = cells[2].lower() if len(cells) >= 3 else ""
                        comment = " ".join(c for c in cells[3:] if c).strip()
                        rows.append((num, result, 1 if comment else 0))
                    i += 1

                is_main = bool(MAIN_RESULTS_RE.match(heading))
                if is_main:
                    rm = ROUND_RE.search(heading)
                    round_num: int | None = int(rm.group(1)) if rm else 1
                else:
                    qm = QA_TAG_RE.search(heading)
                    # Review tag "qa<M>-..." runs after QA round M, i.e. during round M + 1.
                    round_num = int(qm.group(1)) + 1 if qm else None

                tables.append(
                    ResultsTable(
                        heading=heading,
                        heading_line=heading_line or table_line,
                        line=table_line,
                        rows=rows,
                        is_main=is_main,
                        round_num=round_num,
                    )
                )
                continue

        i += 1

    return tables


def active_qa_results(text: str) -> list[tuple[str, str, int]]:
    tables = parse_results_tables(text)
    if not tables:
        return []

    main_tables = [t for t in tables if t.is_main]
    supplemental_tables = [t for t in tables if not t.is_main]

    if main_tables:
        active_round = max(t.round_num or 1 for t in main_tables)
        active_main = [t for t in main_tables if (t.round_num or 1) == active_round]
        earlier_main = [t for t in main_tables if (t.round_num or 1) < active_round]
        active_main_min_line = min(t.heading_line for t in active_main)
    else:
        active_round = 1
        active_main = []
        earlier_main = []
        active_main_min_line = 0

    rows_out: list[tuple[str, str, int]] = []
    emitted: set[tuple[str, str, int]] = set()
    active_main_nums: set[str] = set()
    earlier_main_nums: set[str] = {
        num for t in earlier_main for num, _, _ in t.rows
    }

    for t in active_main:
        for row in t.rows:
            active_main_nums.add(row[0])
            rows_out.append(row)
            emitted.add(row)

    for t in supplemental_tables:
        if active_round == 1:
            for row in t.rows:
                if row not in emitted:
                    rows_out.append(row)
                    emitted.add(row)
            continue

        if t.round_num is not None:
            if t.round_num < active_round:
                continue
            for row in t.rows:
                if row[0] not in active_main_nums and row not in emitted:
                    rows_out.append(row)
                    emitted.add(row)
            continue

        if t.line < active_main_min_line:
            continue

        table_nums = {num for num, _, _ in t.rows}
        if table_nums & (active_main_nums | earlier_main_nums):
            # Earlier-round supplemental table whose rows were already carried into
            # a "## Results" table; only surface brand-new unfilled rows if any exist.
            for row in t.rows:
                if (
                    row[0] not in active_main_nums
                    and row[0] not in earlier_main_nums
                    and row[1] == ""
                    and row not in emitted
                ):
                    rows_out.append(row)
                    emitted.add(row)
        else:
            for row in t.rows:
                if row not in emitted:
                    rows_out.append(row)
                    emitted.add(row)

    return rows_out


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print("Usage: qa-results.py <qa-file>", file=sys.stderr)
        return 2
    path = Path(argv[1])
    if not path.is_file():
        print(f"error: QA file not found: {path}", file=sys.stderr)
        return 1
    text = path.read_text(encoding="utf-8")
    for num, result, has_comment in active_qa_results(text):
        print(f"{num}\t{result}\t{has_comment}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
