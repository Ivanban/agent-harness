#!/usr/bin/env python3
"""Helper for Spec Arbiter verdicts, QUESTIONS.md parsing, and tree-boundary checks.

Pure Python stdlib. Used by core/scripts/run-plan.sh.
"""

from __future__ import annotations

import hashlib
import importlib.util
import json
import re
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Any


FENCE_RE = re.compile(r"^\s*(```|~~~)")
H2_RE = re.compile(r"^##\s+(.*?)\s*$")
SEVERITY_WORDING_RE = re.compile(r"severity:[*\s]*wording\b", re.IGNORECASE)
QID_RE = re.compile(r"^(Q[A-Za-z0-9_-]+)\b")
VERDICT_RE = re.compile(r"^VERDICT:\s*(resolved|needs-human)\s*$", re.IGNORECASE)
OPTION_RE = re.compile(r"^Option\s+(\d+)\b(?:\s*[:—-]\s*(.*))?$", re.IGNORECASE)


def load_config_module():
    mod_path = Path(__file__).resolve().parent / "harness-config.py"
    spec = importlib.util.spec_from_file_location("harness_config", mod_path)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


@dataclass
class QuestionSection:
    qid: str
    heading: str
    severity: str  # "blocking" | "wording"
    start_line: int  # 0-based inclusive
    end_line: int  # 0-based exclusive
    body: str


@dataclass
class ArbiterOption:
    number: int
    title: str
    body: str


def parse_questions(text: str) -> list[QuestionSection]:
    lines = text.splitlines(keepends=True)
    sections: list[tuple[str, int]] = []
    in_fence = False
    fence_marker = ""

    for idx, line in enumerate(lines):
        fm = FENCE_RE.match(line)
        if fm:
            marker = fm.group(1)
            if not in_fence:
                in_fence = True
                fence_marker = marker
            elif marker == fence_marker:
                in_fence = False
                fence_marker = ""
            continue
        if in_fence:
            continue
        hm = H2_RE.match(line.rstrip("\r\n"))
        if hm:
            sections.append((hm.group(1).strip(), idx))

    out: list[QuestionSection] = []
    for i, (heading, start) in enumerate(sections):
        end = sections[i + 1][1] if i + 1 < len(sections) else len(lines)
        body = "".join(lines[start:end])
        # Inspect lines outside fences inside this section for Severity: wording.
        sev = "blocking"
        in_f = False
        fm_cur = ""
        for ln in lines[start + 1 : end]:
            fm = FENCE_RE.match(ln)
            if fm:
                marker = fm.group(1)
                if not in_f:
                    in_f = True
                    fm_cur = marker
                elif marker == fm_cur:
                    in_f = False
                    fm_cur = ""
                continue
            if not in_f and SEVERITY_WORDING_RE.search(ln):
                sev = "wording"
                break
        m = QID_RE.match(heading)
        qid = m.group(1) if m else f"Q{i + 1}"
        out.append(
            QuestionSection(
                qid=qid,
                heading=heading,
                severity=sev,
                start_line=start,
                end_line=end,
                body=body,
            )
        )
    return out


def parse_markdown_h2(text: str) -> list[tuple[str, str]]:
    """Returns (heading, content_without_heading_line) pairs outside fenced code blocks."""
    lines = text.splitlines()
    blocks: list[tuple[str, int]] = []
    in_fence = False
    fence_marker = ""
    for idx, line in enumerate(lines):
        fm = FENCE_RE.match(line)
        if fm:
            marker = fm.group(1)
            if not in_fence:
                in_fence = True
                fence_marker = marker
            elif marker == fence_marker:
                in_fence = False
                fence_marker = ""
            continue
        if in_fence:
            continue
        hm = H2_RE.match(line)
        if hm:
            blocks.append((hm.group(1).strip(), idx))

    out: list[tuple[str, str]] = []
    for i, (heading, start) in enumerate(blocks):
        end = blocks[i + 1][1] if i + 1 < len(blocks) else len(lines)
        body = "\n".join(lines[start + 1 : end]).strip()
        out.append((heading, body))
    return out


def parse_arbiter_report(text: str) -> tuple[str, list[tuple[str, str]], list[ArbiterOption]]:
    raw_verdict = "needs-human"
    for line in text.splitlines():
        s = line.strip()
        if not s:
            continue
        m = VERDICT_RE.match(s)
        if m:
            raw_verdict = m.group(1).lower()
        break

    sections = parse_markdown_h2(text)
    options: list[ArbiterOption] = []
    for heading, body in sections:
        om = OPTION_RE.match(heading)
        if om:
            options.append(
                ArbiterOption(
                    number=int(om.group(1)),
                    title=(om.group(2) or "").strip() or heading,
                    body=body,
                )
            )
    options.sort(key=lambda o: o.number)

    # Fail-safe: VERDICT: resolved requires a non-empty Answer or Citation section.
    if raw_verdict == "resolved":
        has_evidence = any(
            h.lower() in ("answer", "citation", "citations", "rule", "rules") and bool(b.strip())
            for h, b in sections
        )
        if not has_evidence:
            raw_verdict = "needs-human"

    return raw_verdict, sections, options


def cmd_extract_result(log_path: Path, out_path: Path) -> int:
    if not log_path.is_file():
        print(f"error: log file not found: {log_path}", file=sys.stderr)
        return 1

    raw_text = log_path.read_text(encoding="utf-8", errors="replace")
    result_text = ""
    last_assistant_parts: list[str] = []
    saw_json = False

    for raw in raw_text.splitlines():
        line = raw.strip()
        if not line or not line.startswith("{"):
            continue
        try:
            obj = json.loads(line)
        except json.JSONDecodeError:
            continue
        if not isinstance(obj, dict):
            continue
        saw_json = True
        t = obj.get("type")
        if t == "result":
            for key in ("result", "response", "text", "content"):
                val = obj.get(key)
                if isinstance(val, str) and val.strip():
                    result_text = val.strip()
                    break
        elif t == "assistant":
            msg = obj.get("message") or {}
            content = msg.get("content") or []
            parts: list[str] = []
            if isinstance(content, str) and content.strip():
                parts.append(content)
            elif isinstance(content, list):
                for item in content:
                    if isinstance(item, dict) and item.get("type") == "text":
                        txt = item.get("text", "")
                        if txt.strip():
                            parts.append(txt)
            if parts:
                last_assistant_parts = parts
        elif t == "message" and obj.get("role") == "assistant":
            content = obj.get("content")
            if isinstance(content, str) and content.strip():
                last_assistant_parts.append(content)
        elif isinstance(obj.get("response"), str) and obj["response"].strip():
            result_text = obj["response"].strip()

    final_text = result_text or "\n\n".join(last_assistant_parts).strip()

    # Plain-text / non-JSONL runner output fallback (e.g., opencode, codex, custom CLIs).
    if not final_text and (not saw_json or VERDICT_RE.search(raw_text)):
        lines = raw_text.splitlines()
        verdict_idx = None
        for idx, ln in enumerate(lines):
            if VERDICT_RE.match(ln.strip()):
                verdict_idx = idx
        if verdict_idx is not None:
            final_text = "\n".join(lines[verdict_idx:]).strip()
        elif not saw_json:
            final_text = raw_text.strip()

    if not final_text:
        final_text = "VERDICT: needs-human\n\n## Summary\nArbiter produced no parseable output.\n"

    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(final_text + "\n", encoding="utf-8")
    return 0


def cmd_extract_section(md_path: Path, heading_name: str) -> int:
    if not md_path.is_file():
        return 1
    target = heading_name.strip().lower()
    for heading, body in parse_markdown_h2(md_path.read_text(encoding="utf-8", errors="replace")):
        if heading.strip().lower() == target:
            print(body)
            return 0
    return 1


def cmd_list_questions(q_path: Path, mode: str) -> int:
    if not q_path.is_file():
        return 0
    sections = parse_questions(q_path.read_text(encoding="utf-8"))
    for sec in sections:
        if mode == "--blocking" and sec.severity != "blocking":
            continue
        if mode == "--wording" and sec.severity != "wording":
            continue
        print(f"{sec.qid}\t{sec.severity}\t{sec.heading}")
    return 0


def cmd_snapshot_questions(q_path: Path) -> int:
    if not q_path.is_file():
        return 0
    for sec in parse_questions(q_path.read_text(encoding="utf-8")):
        if sec.severity == "blocking":
            print(sec.heading)
    return 0


def cmd_diff_questions(before_path: Path, q_path: Path) -> int:
    before: set[str] = set()
    if before_path.is_file():
        before = {
            line.strip()
            for line in before_path.read_text(encoding="utf-8").splitlines()
            if line.strip()
        }
    if not q_path.is_file():
        return 0
    for sec in parse_questions(q_path.read_text(encoding="utf-8")):
        if sec.severity == "blocking" and sec.heading not in before:
            print(f"{sec.qid}\t{sec.heading}")
    return 0


def cmd_remove_question(q_path: Path, target: str) -> int:
    if not q_path.is_file():
        return 1
    text = q_path.read_text(encoding="utf-8")
    lines = text.splitlines(keepends=True)
    sections = parse_questions(text)

    target_norm = target.strip()
    match: QuestionSection | None = next((s for s in sections if s.heading == target_norm), None)
    if match is None:
        match = next((s for s in sections if s.qid == target_norm), None)
    if match is None:
        return 1

    new_lines = lines[: match.start_line] + lines[match.end_line :]
    new_text = "".join(new_lines)
    # Collapse 3+ consecutive newlines caused by removal, keep trailing newline.
    new_text = re.sub(r"\n{3,}", "\n\n", new_text).rstrip() + "\n"
    q_path.write_text(new_text, encoding="utf-8")
    return 0


def cmd_has_question(q_path: Path, target: str) -> int:
    if not q_path.is_file():
        return 1
    sections = parse_questions(q_path.read_text(encoding="utf-8"))
    target_norm = target.strip()
    found = any(s.heading == target_norm or s.qid == target_norm for s in sections)
    return 0 if found else 1


def cmd_print_summary(arbiter_path: Path) -> int:
    text = arbiter_path.read_text(encoding="utf-8")
    verdict, sections, options = parse_arbiter_report(text)
    print(f"Arbiter verdict: {verdict}")
    print("-" * 60)
    for heading, body in sections:
        if OPTION_RE.match(heading):
            continue
        print(f"## {heading}")
        print(body)
        print()
    for opt in options:
        print(f"[{opt.number}] {opt.title}")
        for ln in opt.body.splitlines():
            print(f"    {ln}")
        print()
    return 0


def cmd_extract_option(arbiter_path: Path, opt_num: int) -> int:
    text = arbiter_path.read_text(encoding="utf-8")
    _, sections, options = parse_arbiter_report(text)
    chosen = next((o for o in options if o.number == opt_num), None)
    if chosen is None:
        print(f"error: Option {opt_num} not found in {arbiter_path}", file=sys.stderr)
        return 1
    for heading, body in sections:
        if not OPTION_RE.match(heading):
            print(f"## {heading}\n{body}\n")
    print(f"## Chosen Option {chosen.number}: {chosen.title}\n{chosen.body}")
    return 0


def cmd_print_wording(q_path: Path) -> int:
    if not q_path.is_file():
        return 0
    sections = [s for s in parse_questions(q_path.read_text(encoding="utf-8")) if s.severity == "wording"]
    for i, sec in enumerate(sections, 1):
        print(f"{i}. {sec.heading}")
        for ln in sec.body.splitlines()[1:]:
            if ln.strip():
                print(f"   {ln}")
        print()
    return 0


def cmd_build_chat_brief(
    q_path: Path,
    arbiter_path: Path | None,
    base_commit: str,
    include_wording: bool = False,
) -> int:
    parts: list[str] = []
    if include_wording:
        parts.append("Please apply these wording-only spec notes from the automated run.")
    else:
        parts.append("I need a design decision for an open question from the automated run.")
    parts.append("")

    if base_commit:
        res = subprocess.run(
            ["git", "log", "--oneline", f"{base_commit}..HEAD", "--", "docs/spec"],
            capture_output=True,
            text=True,
        )
        commits = res.stdout.strip()
        if commits:
            parts.append("### Spec sync notice")
            parts.append(
                "`docs/spec/` was updated on this branch since planning started. "
                "Please re-read the affected files before answering:"
            )
            parts.append("```text")
            parts.append(commits)
            parts.append("```")
            parts.append("")

    if arbiter_path and arbiter_path.is_file():
        parts.append("### Spec Arbiter analysis")
        parts.append(arbiter_path.read_text(encoding="utf-8").strip())
        parts.append("")

    if q_path.is_file():
        target_sev = "wording" if include_wording else "blocking"
        matched = [
            s for s in parse_questions(q_path.read_text(encoding="utf-8")) if s.severity == target_sev
        ]
        if matched:
            label = "wording" if include_wording else "blocking"
            parts.append(f"### Open {label} question(s) in planning/QUESTIONS.md")
            for sec in matched:
                parts.append(sec.body.strip())
                parts.append("")

    parts.append("### What to do")
    if include_wording:
        parts.append("1. Apply each wording fix to the relevant file(s) in `docs/spec/`.")
        parts.append("2. Remove the applied wording entries from `planning/QUESTIONS.md`.")
    else:
        parts.append(
            "1. Update the relevant file(s) in `docs/spec/` (and `docs/spec/DECISIONS.md` "
            "only if this is a permanent architectural/product ruling)."
        )
        parts.append("2. Remove the answered entry (or entries) from `planning/QUESTIONS.md`.")
    print("\n".join(parts))
    return 0


def git_changed_paths() -> list[str]:
    res = subprocess.run(
        ["git", "status", "--porcelain", "-uall"],
        capture_output=True,
        text=True,
        check=True,
    )
    paths: list[str] = []
    for raw in res.stdout.splitlines():
        if len(raw) < 4:
            continue
        p = raw[3:]
        if " -> " in p:
            p = p.split(" -> ", 1)[1]
        p = p.strip('"')
        paths.append(p)
    return paths


def hash_path(rel_path: str) -> str:
    p = Path(rel_path)
    if not p.exists():
        return "DELETED"
    if p.is_symlink():
        return "SYMLINK:" + str(p.readlink())
    if p.is_dir():
        return "DIR"
    h = hashlib.sha256()
    with p.open("rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def collect_disallowed_state(allow_globs: list[str]) -> dict[str, str]:
    hc = load_config_module()
    effective_allow = list(allow_globs) + ["planning/run/**"]
    state: dict[str, str] = {}
    for raw in git_changed_paths():
        norm = hc.normalize_rel_path(raw)
        if not norm:
            continue
        if any(hc.match_glob(norm, pat) for pat in effective_allow):
            continue
        state[norm] = hash_path(norm)
    return state


def parse_allow_args(args: list[str]) -> list[str]:
    globs: list[str] = []
    i = 0
    while i < len(args):
        if args[i] == "--allow" and i + 1 < len(args):
            globs.append(args[i + 1])
            i += 2
        else:
            i += 1
    return globs


def cmd_snapshot_tree(out_json: Path, allow_globs: list[str]) -> int:
    state = collect_disallowed_state(allow_globs)
    out_json.parent.mkdir(parents=True, exist_ok=True)
    out_json.write_text(json.dumps(state, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return 0


def cmd_changed_since(snapshot_json: Path, allow_globs: list[str]) -> int:
    before: dict[str, str] = json.loads(snapshot_json.read_text(encoding="utf-8"))
    after = collect_disallowed_state(allow_globs)
    for k in sorted(set(before.keys()) | set(after.keys())):
        if before.get(k) != after.get(k):
            print(k)
    return 0


def cmd_verify_tree(snapshot_json: Path, allow_globs: list[str]) -> int:
    before: dict[str, str] = json.loads(snapshot_json.read_text(encoding="utf-8"))
    after = collect_disallowed_state(allow_globs)
    bad: list[str] = []
    for k in sorted(set(before.keys()) | set(after.keys())):
        if before.get(k) != after.get(k):
            bad.append(k)
    if bad:
        print("error: modified forbidden path(s) outside allowed boundary:", file=sys.stderr)
        for p in bad:
            print(f"  {p}", file=sys.stderr)
        return 1
    return 0


def main(argv: list[str]) -> int:
    if len(argv) < 2:
        print("Usage: arbiter.py <command> ...", file=sys.stderr)
        return 2

    cmd = argv[1]
    if cmd == "extract-result" and len(argv) == 4:
        return cmd_extract_result(Path(argv[2]), Path(argv[3]))
    if cmd == "extract-section" and len(argv) == 4:
        return cmd_extract_section(Path(argv[2]), argv[3])
    if cmd == "list-questions" and len(argv) in (3, 4):
        mode = argv[3] if len(argv) == 4 else "--all"
        return cmd_list_questions(Path(argv[2]), mode)
    if cmd == "snapshot-questions" and len(argv) == 3:
        return cmd_snapshot_questions(Path(argv[2]))
    if cmd == "diff-questions" and len(argv) == 4:
        return cmd_diff_questions(Path(argv[2]), Path(argv[3]))
    if cmd == "remove-question" and len(argv) == 4:
        return cmd_remove_question(Path(argv[2]), argv[3])
    if cmd == "has-question" and len(argv) == 4:
        return cmd_has_question(Path(argv[2]), argv[3])
    if cmd == "verdict" and len(argv) == 3:
        v, _, _ = parse_arbiter_report(Path(argv[2]).read_text(encoding="utf-8"))
        print(v)
        return 0
    if cmd == "option-count" and len(argv) == 3:
        _, _, opts = parse_arbiter_report(Path(argv[2]).read_text(encoding="utf-8"))
        print(len(opts))
        return 0
    if cmd == "print-summary" and len(argv) == 3:
        return cmd_print_summary(Path(argv[2]))
    if cmd == "extract-option" and len(argv) == 4:
        return cmd_extract_option(Path(argv[2]), int(argv[3]))
    if cmd == "print-wording" and len(argv) == 3:
        return cmd_print_wording(Path(argv[2]))
    if cmd == "build-chat-brief" and len(argv) >= 4:
        include_wording = "--wording" in argv[4:]
        pos = [a for a in argv[2:] if a != "--wording"]
        q_p = Path(pos[0])
        arb = Path(pos[1]) if len(pos) >= 2 and pos[1] else None
        base = pos[2] if len(pos) >= 3 else ""
        return cmd_build_chat_brief(q_p, arb, base, include_wording=include_wording)
    if cmd == "snapshot-tree" and len(argv) >= 3:
        return cmd_snapshot_tree(Path(argv[2]), parse_allow_args(argv[3:]))
    if cmd == "changed-since" and len(argv) >= 3:
        return cmd_changed_since(Path(argv[2]), parse_allow_args(argv[3:]))
    if cmd == "verify-tree" and len(argv) >= 3:
        return cmd_verify_tree(Path(argv[2]), parse_allow_args(argv[3:]))

    print(f"Unknown command or invalid arguments: {' '.join(argv[1:])}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
