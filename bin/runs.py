#!/usr/bin/env python3
"""Manages parallel plan runs using a reusable Git worktree slot pool and atomic stage locks.

Pure Python stdlib, strictly stack-agnostic. Used by core/scripts/run-plan.sh.

Subcommands:
    validate-slug <slug>
    ensure-run <slug> [--base <ref>] [--max-slots N] [--worktree-dir <dir>]
    lookup-run <slug>
    detect-current [--cwd <dir>]
    update-state <slug> [--stage <stage>] [--task <task>] [--attempt <n>] [--pid <pid>]
    lock-acquire <stage> --pid <pid> [--run <slug>] [--timeout <sec>]
    lock-release <stage> [--pid <pid>]
    list-runs
    status
    merge <slug> [--no-checks] [--allow-unreviewed] [--delete-worktree]
    clean <slug> [--delete-worktree] [--force]
"""

from __future__ import annotations

import argparse
import datetime
import errno
import importlib.util
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

# Prevent sibling-module imports (arbiter.py) from writing __pycache__ inside vendored .harness/bin/.
sys.dont_write_bytecode = True


SLUG_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,31}$")
DEFAULT_MAX_SLOTS = 3


def load_sibling_module(name: str, filename: str) -> Any:
    mod_path = Path(__file__).resolve().parent / filename
    spec = importlib.util.spec_from_file_location(name, mod_path)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod  # dataclasses resolve string annotations through sys.modules
    spec.loader.exec_module(mod)
    return mod


def git(cwd: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
    res = subprocess.run(
        ["git", *args],
        cwd=cwd,
        capture_output=True,
        text=True,
    )
    if check and res.returncode != 0:
        msg = (res.stderr or res.stdout).strip()
        raise RuntimeError(f"git {' '.join(args)} failed: {msg}")
    return res


def now_iso() -> str:
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_iso(ts: str) -> datetime.datetime | None:
    if not ts:
        return None
    try:
        return datetime.datetime.strptime(ts, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc)
    except ValueError:
        return None


def human_age(ts: str) -> str:
    dt = parse_iso(ts)
    if not dt:
        return "-"
    delta = max(0, int((datetime.datetime.now(datetime.timezone.utc) - dt).total_seconds()))
    if delta < 60:
        return f"{delta}s ago"
    if delta < 3600:
        return f"{delta // 60}m ago"
    if delta < 86400:
        return f"{delta // 3600}h ago"
    return f"{delta // 86400}d ago"


def pid_alive(pid: int | None) -> bool:
    if not pid or pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False


def get_repo_topology(start_dir: Path | None = None) -> tuple[Path, Path]:
    """Returns (main_repo_root, git_common_dir) as resolved absolute Paths."""
    cwd = (start_dir or Path.cwd()).resolve()
    common_raw = git(cwd, "rev-parse", "--git-common-dir").stdout.strip()
    common_dir = Path(common_raw)
    if not common_dir.is_absolute():
        common_dir = (cwd / common_dir).resolve()
    else:
        common_dir = common_dir.resolve()

    wt_out = git(cwd, "worktree", "list", "--porcelain").stdout
    main_root: Path | None = None
    for line in wt_out.splitlines():
        if line.startswith("worktree "):
            main_root = Path(line[len("worktree ") :].strip()).resolve()
            break
    if main_root is None:
        top = git(cwd, "rev-parse", "--show-toplevel").stdout.strip()
        main_root = Path(top).resolve()
    return main_root, common_dir


def list_registered_worktrees(repo_dir: Path) -> set[Path]:
    out = git(repo_dir, "worktree", "list", "--porcelain").stdout
    paths: set[Path] = set()
    for line in out.splitlines():
        if line.startswith("worktree "):
            paths.add(Path(line[len("worktree ") :].strip()).resolve())
    return paths


def default_base_branch(main_root: Path) -> str:
    cur = git(main_root, "rev-parse", "--abbrev-ref", "HEAD", check=False).stdout.strip()
    if cur and cur != "HEAD" and not cur.startswith("auto/"):
        return cur
    for candidate in ("main", "master"):
        if git(main_root, "show-ref", "--verify", "--quiet", f"refs/heads/{candidate}", check=False).returncode == 0:
            return candidate
    return "HEAD"


def branch_exists(repo_dir: Path, branch: str) -> bool:
    return git(repo_dir, "show-ref", "--verify", "--quiet", f"refs/heads/{branch}", check=False).returncode == 0


def is_tree_dirty(repo_dir: Path) -> bool:
    """Returns True if repo_dir has uncommitted changes outside transient planning/run/."""
    out = git(repo_dir, "status", "--porcelain", "-uall").stdout
    for line in out.splitlines():
        if len(line) < 4:
            continue
        path = line[3:]
        if " -> " in path:
            path = path.split(" -> ", 1)[1]
        path = path.strip('"')
        if path == "planning/run" or path.startswith("planning/run/"):
            continue
        return True
    return False


def state_dir(common_dir: Path) -> Path:
    d = common_dir / "harness-runs"
    d.mkdir(parents=True, exist_ok=True)
    return d


def locks_dir(common_dir: Path) -> Path:
    d = common_dir / "harness-locks"
    d.mkdir(parents=True, exist_ok=True)
    return d


def atomic_write_json(path: Path, data: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + f".{os.getpid()}.tmp")
    tmp.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.replace(tmp, path)


def load_json_or_default(path: Path, default: dict[str, Any]) -> dict[str, Any]:
    if not path.is_file():
        return dict(default)
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else dict(default)
    except (OSError, json.JSONDecodeError):
        return dict(default)


def acquire_lock(common_dir: Path, stage: str, owner_pid: int, run_id: str = "", timeout: float = 0.0) -> bool:
    """Acquires an atomic directory lock with stale-PID recovery."""
    lock_path = locks_dir(common_dir) / f"{stage}.lock"
    owner_file = lock_path / "owner.json"
    start = time.monotonic()
    announced_wait = False

    while True:
        try:
            os.mkdir(lock_path)
            atomic_write_json(
                owner_file,
                {
                    "pid": owner_pid,
                    "run": run_id,
                    "stage": stage,
                    "started": now_iso(),
                },
            )
            return True
        except FileExistsError:
            info = load_json_or_default(owner_file, {})
            holder_pid = info.get("pid")
            holder_run = info.get("run") or "unknown"
            # Give a tiny grace window if owner.json is being written right after mkdir.
            if not info:
                try:
                    age = time.time() - lock_path.stat().st_mtime
                except FileNotFoundError:
                    continue
                if age < 1.0:
                    time.sleep(0.1)
                    continue
                holder_pid = None

            if isinstance(holder_pid, int) and holder_pid == owner_pid:
                return True

            if not (isinstance(holder_pid, int) and pid_alive(holder_pid)):
                # Stale lock from a crashed process — recover cleanly.
                shutil.rmtree(lock_path, ignore_errors=True)
                continue

            if timeout > 0 and (time.monotonic() - start) >= timeout:
                return False

            if not announced_wait:
                print(
                    f"Waiting for '{stage}' lock (held by run '{holder_run}', pid {holder_pid})...",
                    file=sys.stderr,
                    flush=True,
                )
                announced_wait = True
            time.sleep(0.5)
        except OSError as exc:
            if exc.errno == errno.EEXIST:
                time.sleep(0.2)
                continue
            raise


def release_lock(common_dir: Path, stage: str, owner_pid: int | None = None) -> None:
    lock_path = locks_dir(common_dir) / f"{stage}.lock"
    if not lock_path.exists():
        return
    if owner_pid is not None:
        info = load_json_or_default(lock_path / "owner.json", {})
        holder_pid = info.get("pid")
        if isinstance(holder_pid, int) and holder_pid != owner_pid and pid_alive(holder_pid):
            return
    shutil.rmtree(lock_path, ignore_errors=True)


def slots_path(common_dir: Path) -> Path:
    return state_dir(common_dir) / "slots.json"


def run_meta_path(common_dir: Path, slug: str) -> Path:
    return state_dir(common_dir) / "runs" / f"{slug}.json"


def load_slots(common_dir: Path) -> dict[str, Any]:
    return load_json_or_default(slots_path(common_dir), {"slots": {}})


def save_slots(common_dir: Path, data: dict[str, Any]) -> None:
    atomic_write_json(slots_path(common_dir), data)


def validate_slug(slug: str) -> None:
    if not SLUG_RE.match(slug):
        raise ValueError(
            f"Invalid run slug '{slug}'. Use 1–32 lowercase letters, digits, or hyphens (starting with a letter or digit)."
        )


def resolve_worktree_base(main_root: Path, override: str | None) -> Path:
    raw = (override or os.environ.get("HARNESS_WORKTREE_DIR") or "").strip()
    if raw:
        p = Path(raw).expanduser()
        return p.resolve() if p.is_absolute() else (main_root / p).resolve()
    return (main_root.parent / f"{main_root.name}-wt").resolve()


def emit_shell_env(
    slug: str,
    slot: int,
    active_slots: int,
    worktree: Path,
    branch: str,
    main_root: Path,
    common_dir: Path,
) -> None:
    kv = {
        "HARNESS_RUN_ID": slug,
        "HARNESS_SLOT": str(slot),
        "HARNESS_SLOTS": str(max(1, active_slots)),
        "HARNESS_WORKTREE": str(worktree),
        "HARNESS_BRANCH": branch,
        "HARNESS_MAIN_ROOT": str(main_root),
        "HARNESS_COMMON_DIR": str(common_dir),
    }
    for k, v in kv.items():
        print(f"export {k}={shlex.quote(v)}")


def count_active_slots(slots_doc: dict[str, Any]) -> int:
    return sum(1 for entry in (slots_doc.get("slots") or {}).values() if entry.get("run"))


def copy_local_settings(main_root: Path, worktree: Path) -> None:
    src = main_root / ".claude" / "settings.local.json"
    dst = worktree / ".claude" / "settings.local.json"
    if src.is_file() and not dst.exists():
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src, dst)


def reconcile_slots(main_root: Path, common_dir: Path, slots_doc: dict[str, Any]) -> dict[str, Any]:
    """Drops slot entries whose worktree directory no longer exists in git."""
    registered = list_registered_worktrees(main_root)
    slots = slots_doc.setdefault("slots", {})
    changed = False
    for slot_key, entry in list(slots.items()):
        wt_str = entry.get("path")
        if not wt_str:
            continue
        wt = Path(wt_str).resolve()
        if not wt.is_dir() or wt not in registered:
            if entry.get("run"):
                run_meta_path(common_dir, entry["run"]).unlink(missing_ok=True)
            del slots[slot_key]
            changed = True
    if changed:
        save_slots(common_dir, slots_doc)
    return slots_doc


def cmd_ensure_run(args: argparse.Namespace) -> int:
    validate_slug(args.slug)
    slug = args.slug
    branch = f"auto/{slug}"
    main_root, common_dir = get_repo_topology()
    max_slots = max(1, int(args.max_slots or os.environ.get("HARNESS_MAX_SLOTS") or DEFAULT_MAX_SLOTS))
    wt_base = resolve_worktree_base(main_root, args.worktree_dir)

    if not acquire_lock(common_dir, "meta", os.getpid(), run_id=slug, timeout=30.0):
        print("error: timed out waiting for slot metadata lock", file=sys.stderr)
        return 1

    try:
        slots_doc = reconcile_slots(main_root, common_dir, load_slots(common_dir))
        slots = slots_doc.setdefault("slots", {})
        registered = list_registered_worktrees(main_root)

        # 1. Reuse existing assignment for this slug if still present.
        for slot_key, entry in sorted(slots.items(), key=lambda kv: int(kv[0])):
            if entry.get("run") == slug:
                wt = Path(entry["path"]).resolve()
                cur_branch = git(wt, "rev-parse", "--abbrev-ref", "HEAD", check=False).stdout.strip()
                if cur_branch != branch:
                    if is_tree_dirty(wt):
                        print(f"error: slot {slot_key} ({wt}) has uncommitted changes on {cur_branch}", file=sys.stderr)
                        return 1
                    git(wt, "checkout", "-q", branch)
                entry["updated"] = now_iso()
                save_slots(common_dir, slots_doc)
                emit_shell_env(slug, int(slot_key), count_active_slots(slots_doc), wt, branch, main_root, common_dir)
                return 0

        # 2. Pick the lowest available slot index 1..max_slots.
        chosen_slot: int | None = None
        for idx in range(1, max_slots + 1):
            entry = slots.get(str(idx))
            if entry is None or not entry.get("run"):
                chosen_slot = idx
                break

        if chosen_slot is None:
            active = ", ".join(
                f"{e['run']} (slot {k})"
                for k, e in sorted(slots.items(), key=lambda kv: int(kv[0]))
                if e.get("run")
            )
            print(
                f"error: all {max_slots} worktree slot(s) are in use ({active}). "
                f"Finish and merge one (`scripts/run-plan.sh merge <slug>`), clean one (`scripts/run-plan.sh clean <slug>`), "
                f"or raise HARNESS_MAX_SLOTS.",
                file=sys.stderr,
            )
            return 1

        slot_key = str(chosen_slot)
        existing_entry = slots.get(slot_key)
        wt = Path(existing_entry["path"]).resolve() if existing_entry and existing_entry.get("path") else (wt_base / f"slot-{chosen_slot}").resolve()
        base_ref = args.base or default_base_branch(main_root)

        if wt.is_dir() and wt in registered:
            # Recycle existing warm slot worktree.
            if is_tree_dirty(wt):
                print(
                    f"error: free slot {chosen_slot} ({wt}) has uncommitted changes. Inspect or run git status there.",
                    file=sys.stderr,
                )
                return 1
            if branch_exists(main_root, branch):
                git(wt, "checkout", "-q", branch)
            else:
                git(wt, "checkout", "-q", "-b", branch, base_ref)
        else:
            if wt.exists():
                print(f"error: directory {wt} already exists but is not a registered git worktree.", file=sys.stderr)
                return 1
            wt_base.mkdir(parents=True, exist_ok=True)
            if branch_exists(main_root, branch):
                git(main_root, "worktree", "add", "-q", str(wt), branch)
            else:
                git(main_root, "worktree", "add", "-q", "-b", branch, str(wt), base_ref)

        copy_local_settings(main_root, wt)

        # Initialize transient run directory state.
        run_dir = wt / "planning" / "run"
        (run_dir / "logs").mkdir(parents=True, exist_ok=True)
        (run_dir / "arbiter").mkdir(parents=True, exist_ok=True)
        base_file = run_dir / f"base-{branch.replace('/', '-')}"
        if not base_file.is_file():
            base_sha = git(wt, "rev-parse", "HEAD").stdout.strip()
            base_file.write_text(base_sha + "\n", encoding="utf-8")
        if not (run_dir / "review-round").is_file():
            (run_dir / "review-round").write_text("0\n", encoding="utf-8")
        if not (run_dir / "qa-round").is_file():
            (run_dir / "qa-round").write_text("0\n", encoding="utf-8")

        slots[slot_key] = {
            "path": str(wt),
            "run": slug,
            "branch": branch,
            "updated": now_iso(),
        }
        save_slots(common_dir, slots_doc)

        meta = load_json_or_default(run_meta_path(common_dir, slug), {})
        meta.update(
            {
                "slug": slug,
                "slot": chosen_slot,
                "worktree": str(wt),
                "branch": branch,
                "stage": meta.get("stage") or "idle",
                "task": meta.get("task") or "",
                "attempt": meta.get("attempt") or 0,
                "updated": now_iso(),
            }
        )
        atomic_write_json(run_meta_path(common_dir, slug), meta)

        emit_shell_env(slug, chosen_slot, count_active_slots(slots_doc), wt, branch, main_root, common_dir)
        return 0
    finally:
        release_lock(common_dir, "meta", owner_pid=os.getpid())


def cmd_lookup_run(args: argparse.Namespace) -> int:
    validate_slug(args.slug)
    main_root, common_dir = get_repo_topology()
    slots_doc = reconcile_slots(main_root, common_dir, load_slots(common_dir))
    for slot_key, entry in sorted((slots_doc.get("slots") or {}).items(), key=lambda kv: int(kv[0])):
        if entry.get("run") == args.slug:
            wt = Path(entry["path"]).resolve()
            emit_shell_env(
                args.slug,
                int(slot_key),
                count_active_slots(slots_doc),
                wt,
                entry.get("branch") or f"auto/{args.slug}",
                main_root,
                common_dir,
            )
            return 0
    print(f"error: no active run named '{args.slug}'. Run `scripts/run-plan.sh status` to see active runs.", file=sys.stderr)
    return 1


def cmd_detect_current(args: argparse.Namespace) -> int:
    cwd = Path(args.cwd).resolve() if args.cwd else Path.cwd().resolve()
    try:
        main_root, common_dir = get_repo_topology(cwd)
    except RuntimeError:
        return 1
    slots_doc = reconcile_slots(main_root, common_dir, load_slots(common_dir))
    for slot_key, entry in sorted((slots_doc.get("slots") or {}).items(), key=lambda kv: int(kv[0])):
        slug = entry.get("run")
        wt_str = entry.get("path")
        if not slug or not wt_str:
            continue
        wt = Path(wt_str).resolve()
        if cwd == wt or wt in cwd.parents:
            emit_shell_env(
                slug,
                int(slot_key),
                count_active_slots(slots_doc),
                wt,
                entry.get("branch") or f"auto/{slug}",
                main_root,
                common_dir,
            )
            return 0
    return 1


def cmd_update_state(args: argparse.Namespace) -> int:
    validate_slug(args.slug)
    _, common_dir = get_repo_topology()
    path = run_meta_path(common_dir, args.slug)
    meta = load_json_or_default(path, {"slug": args.slug})
    if args.stage is not None:
        meta["stage"] = args.stage
    if args.task is not None:
        meta["task"] = args.task
    if args.attempt is not None:
        meta["attempt"] = int(args.attempt)
    if args.pid is not None:
        meta["pid"] = int(args.pid)
    meta["updated"] = now_iso()
    atomic_write_json(path, meta)
    return 0


def cmd_lock_acquire(args: argparse.Namespace) -> int:
    _, common_dir = get_repo_topology()
    ok = acquire_lock(common_dir, args.stage, owner_pid=int(args.pid), run_id=args.run or "", timeout=float(args.timeout or 0.0))
    return 0 if ok else 1


def cmd_lock_release(args: argparse.Namespace) -> int:
    _, common_dir = get_repo_topology()
    release_lock(common_dir, args.stage, owner_pid=int(args.pid) if args.pid is not None else None)
    return 0


def read_status_tsv(wt: Path) -> tuple[int, int]:
    """Returns (blocked_count, failed_count) from latest status per task in planning/run/status.tsv."""
    p = wt / "planning" / "run" / "status.tsv"
    if not p.is_file():
        return 0, 0
    latest: dict[str, str] = {}
    for line in p.read_text(encoding="utf-8", errors="replace").splitlines():
        parts = line.split("\t")
        if len(parts) >= 2 and parts[0]:
            latest[parts[0]] = parts[1]
    blocked = sum(1 for v in latest.values() if v == "blocked")
    failed = sum(1 for v in latest.values() if v == "failed")
    return blocked, failed


def count_pending_tasks(wt: Path, slug: str) -> int:
    pending_dir = wt / "planning" / "tasks" / "pending"
    if not pending_dir.is_dir():
        return 0
    return sum(1 for p in pending_dir.glob(f"{slug}-*.md") if p.is_file())


def count_questions(wt: Path, slug: str, arbiter: Any) -> tuple[int, int]:
    q_path = wt / "planning" / "questions" / f"{slug}.md"
    if not q_path.is_file():
        q_path = wt / "planning" / "QUESTIONS.md"
    if not q_path.is_file():
        return 0, 0
    sections = arbiter.parse_questions(q_path.read_text(encoding="utf-8", errors="replace"))
    blocking = sum(1 for s in sections if s.severity == "blocking")
    wording = sum(1 for s in sections if s.severity == "wording")
    return blocking, wording


def latest_review_verdict(wt: Path, branch: str) -> tuple[str, str]:
    base_file = wt / "planning" / "run" / f"base-{branch.replace('/', '-')}.review-file"
    rev_path: Path | None = None
    if base_file.is_file():
        rel = base_file.read_text(encoding="utf-8", errors="replace").strip()
        if rel and (wt / rel).is_file():
            rev_path = wt / rel
    if rev_path is None:
        return "", ""
    first_line = rev_path.read_text(encoding="utf-8", errors="replace").splitlines()[:1]
    verdict = ""
    if first_line:
        m = re.match(r"^VERDICT:\s*(\S+)", first_line[0].strip())
        if m:
            verdict = m.group(1)
    return str(rev_path.relative_to(wt)), verdict


def cmd_list_runs(_args: argparse.Namespace) -> int:
    main_root, common_dir = get_repo_topology()
    slots_doc = reconcile_slots(main_root, common_dir, load_slots(common_dir))
    for slot_key, entry in sorted((slots_doc.get("slots") or {}).items(), key=lambda kv: int(kv[0])):
        slug = entry.get("run")
        if not slug:
            continue
        meta = load_json_or_default(run_meta_path(common_dir, slug), {})
        print(
            "\t".join(
                [
                    slug,
                    slot_key,
                    entry.get("branch") or f"auto/{slug}",
                    entry.get("path") or "",
                    meta.get("stage") or "idle",
                ]
            )
        )
    return 0


def cmd_status(_args: argparse.Namespace) -> int:
    main_root, common_dir = get_repo_topology()
    slots_doc = reconcile_slots(main_root, common_dir, load_slots(common_dir))
    arbiter = load_sibling_module("arbiter", "arbiter.py")

    rows: list[list[str]] = []
    free_slots: list[str] = []
    for slot_key, entry in sorted((slots_doc.get("slots") or {}).items(), key=lambda kv: int(kv[0])):
        slug = entry.get("run")
        if not slug:
            free_slots.append(slot_key)
            continue
        wt = Path(entry["path"]).resolve()
        branch = entry.get("branch") or f"auto/{slug}"
        meta = load_json_or_default(run_meta_path(common_dir, slug), {})
        stage = meta.get("stage") or "idle"
        task = meta.get("task") or ""
        attempt = meta.get("attempt") or 0
        pid = meta.get("pid")
        alive = isinstance(pid, int) and pid_alive(pid)
        stage_display = stage
        if task and stage in ("executing", "running"):
            stage_display = f"{stage} ({task}" + (f" #{attempt}" if attempt else "") + ")"
        if alive:
            stage_display += " *"

        pending = count_pending_tasks(wt, slug)
        blocked, failed = read_status_tsv(wt)
        b_q, w_q = count_questions(wt, slug, arbiter)
        _, verdict = latest_review_verdict(wt, branch)
        rev_col = verdict or "-"
        rows.append(
            [
                slug,
                slot_key,
                branch,
                stage_display,
                str(pending),
                f"{blocked}/{failed}",
                f"{b_q}b {w_q}w",
                rev_col,
                human_age(meta.get("updated") or entry.get("updated") or ""),
            ]
        )

    if not rows:
        print("No active parallel runs.")
        if free_slots:
            print(f"Warm free slot(s): {', '.join(free_slots)}")
        return 0

    headers = ["RUN", "SLOT", "BRANCH", "STAGE", "PENDING", "BLK/FAIL", "QUESTIONS", "REVIEW", "UPDATED"]
    widths = [len(h) for h in headers]
    for r in rows:
        for i, cell in enumerate(r):
            widths[i] = max(widths[i], len(cell))

    def fmt(cols: list[str]) -> str:
        return "  ".join(cols[i].ljust(widths[i]) for i in range(len(cols))).rstrip()

    print(fmt(headers))
    print(fmt(["-" * w for w in widths]))
    for r in rows:
        print(fmt(r))
    if free_slots:
        print(f"\nWarm free slot(s): {', '.join(free_slots)}  (* = process running)")
    else:
        print("\n(* = process running)")
    return 0


def archive_and_clear_run_dir(main_root: Path, wt: Path, slug: str) -> Path | None:
    src_run = wt / "planning" / "run"
    if not src_run.is_dir():
        return None
    archived_path: Path | None = None
    run_log = src_run / "run.log"
    if run_log.is_file():
        stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M")
        arch_dir = main_root / "planning" / "run" / "archive" / f"{stamp}-{slug}"
        arch_dir.mkdir(parents=True, exist_ok=True)
        shutil.move(str(run_log), str(arch_dir / "run.log"))
        archived_path = arch_dir
    for sub in ("logs", "verdicts", "arbiter"):
        shutil.rmtree(src_run / sub, ignore_errors=True)
    for item in list(src_run.glob("*")):
        if item.name == "archive":
            continue
        if item.is_file() or item.is_symlink():
            item.unlink(missing_ok=True)
    return archived_path


def release_slot(
    main_root: Path,
    common_dir: Path,
    slots_doc: dict[str, Any],
    slot_key: str,
    slug: str,
    branch: str,
    wt: Path,
    base_branch: str,
    delete_worktree: bool,
    force_branch_delete: bool,
) -> None:
    if delete_worktree:
        git(main_root, "worktree", "remove", *(["--force"] if force_branch_delete else []), str(wt))
        slots_doc["slots"].pop(slot_key, None)
    else:
        # Detach HEAD at base_branch so the slot stays warm on disk while auto/<slug> can be deleted.
        git(wt, "checkout", "-q", "--detach", base_branch)
        slots_doc["slots"][slot_key] = {
            "path": str(wt),
            "run": None,
            "branch": None,
            "updated": now_iso(),
        }
    if branch_exists(main_root, branch):
        flag = "-D" if force_branch_delete else "-d"
        git(main_root, "branch", flag, branch)
    run_meta_path(common_dir, slug).unlink(missing_ok=True)
    save_slots(common_dir, slots_doc)


def find_run_slot(slots_doc: dict[str, Any], slug: str) -> tuple[str, dict[str, Any]] | None:
    for k, e in (slots_doc.get("slots") or {}).items():
        if e.get("run") == slug:
            return k, e
    return None


def cmd_merge(args: argparse.Namespace) -> int:
    """Serializes merges with their own lock. The slot metadata lock is held only while merging and while
    releasing the slot, never during the post-merge checks, so other runs can start meanwhile."""
    validate_slug(args.slug)
    main_root, common_dir = get_repo_topology()
    acquire_lock(common_dir, "merge", os.getpid(), run_id=args.slug)
    try:
        return merge_run(args, main_root, common_dir)
    finally:
        release_lock(common_dir, "merge", owner_pid=os.getpid())


def merge_run(args: argparse.Namespace, main_root: Path, common_dir: Path) -> int:
    slug = args.slug
    arbiter = load_sibling_module("arbiter", "arbiter.py")

    if not acquire_lock(common_dir, "meta", os.getpid(), run_id=slug, timeout=30.0):
        print("error: timed out waiting for slot metadata lock", file=sys.stderr)
        return 1

    try:
        slots_doc = reconcile_slots(main_root, common_dir, load_slots(common_dir))
        found = find_run_slot(slots_doc, slug)
        if found is None:
            print(f"error: no active run named '{slug}'.", file=sys.stderr)
            return 1
        slot_key, entry = found

        wt = Path(entry["path"]).resolve()
        branch = entry.get("branch") or f"auto/{slug}"
        base_branch = default_base_branch(main_root)

        # 1. Verify main repo is on base branch and clean.
        main_branch = git(main_root, "rev-parse", "--abbrev-ref", "HEAD").stdout.strip()
        if main_branch != base_branch:
            print(
                f"error: main checkout ({main_root}) is on '{main_branch}', expected '{base_branch}'. Switch to {base_branch} first.",
                file=sys.stderr,
            )
            return 1
        if is_tree_dirty(main_root):
            print(f"error: main checkout ({main_root}) has uncommitted changes. Commit or stash first.", file=sys.stderr)
            return 1

        # 2. Verify run worktree is clean, has no pending tasks, no blocking questions, and passed review.
        if is_tree_dirty(wt):
            print(f"error: run '{slug}' worktree ({wt}) has uncommitted changes.", file=sys.stderr)
            return 1

        pending = count_pending_tasks(wt, slug)
        if pending > 0:
            print(
                f"error: run '{slug}' still has {pending} pending task(s). Finish them before merging.",
                file=sys.stderr,
            )
            return 1

        b_q, w_q = count_questions(wt, slug, arbiter)
        if b_q > 0:
            print(
                f"error: run '{slug}' has {b_q} open blocking question(s). Run: scripts/run-plan.sh --run {slug} answer",
                file=sys.stderr,
            )
            return 1

        rev_file, verdict = latest_review_verdict(wt, branch)
        if not args.allow_unreviewed and verdict != "pass":
            detail = f"{rev_file} (VERDICT: {verdict})" if rev_file else "no review found"
            print(
                f"error: run '{slug}' has not passed review ({detail}). "
                f"Run `scripts/run-plan.sh --run {slug} review` or pass --allow-unreviewed.",
                file=sys.stderr,
            )
            return 1

        if w_q > 0:
            print(f"note: {w_q} wording-only spec note(s) remain in run '{slug}' (proceeding with merge).")

        # 3. Merge auto/<slug> into main.
        merge_res = git(
            main_root,
            "merge",
            "--no-ff",
            "-m",
            f"Merge run {slug} ({branch})",
            branch,
            check=False,
        )
        if merge_res.returncode != 0:
            git(main_root, "merge", "--abort", check=False)
            print(
                f"error: merge conflict merging {branch} into {base_branch}.\n"
                f"Resolve in the worktree first:\n"
                f"  cd {wt} && git merge {base_branch}\n"
                f"Then re-run: scripts/run-plan.sh merge {slug}",
                file=sys.stderr,
            )
            return 1

        print(f"Merged {branch} into {base_branch}.")
    finally:
        release_lock(common_dir, "meta", owner_pid=os.getpid())

    # 4. Run post-merge scripted checks on main (no redundant LLM review).
    if not args.no_checks:
        check_sh = main_root / "scripts" / "check.sh"
        if check_sh.is_file() and os.access(check_sh, os.X_OK):
            print("Running post-merge scripts/check.sh on main...")
            chk = subprocess.run([str(check_sh)], cwd=main_root)
            if chk.returncode != 0:
                print(
                    "error: post-merge scripts/check.sh failed on main. Fix on main or revert the merge; "
                    f"slot {slot_key} ({branch}) was left intact.",
                    file=sys.stderr,
                )
                return 1
        ui_sh = main_root / "scripts" / "ui-test.sh"
        if ui_sh.is_file() and os.access(ui_sh, os.X_OK):
            ui_text = ui_sh.read_text(encoding="utf-8", errors="replace")
            if "--changed" in ui_text:
                print("Running post-merge scripts/ui-test.sh --changed HEAD~1 on main...")
                ui_res = subprocess.run([str(ui_sh), "--changed", "HEAD~1"], cwd=main_root)
                if ui_res.returncode != 0:
                    print(
                        "error: post-merge UI tests failed on main. Fix on main or revert the merge; "
                        f"slot {slot_key} ({branch}) was left intact.",
                        file=sys.stderr,
                    )
                    return 1

    if not acquire_lock(common_dir, "meta", os.getpid(), run_id=slug, timeout=30.0):
        print(f"error: merged, but the slot is still held. Release it: scripts/run-plan.sh clean {slug}", file=sys.stderr)
        return 1
    try:
        # 5. Archive run.log and release the slot (re-read: other runs may have changed the slots meanwhile).
        slots_doc = reconcile_slots(main_root, common_dir, load_slots(common_dir))
        found = find_run_slot(slots_doc, slug)
        if found is None:
            print(f"note: run '{slug}' was already released.")
            return 0
        slot_key, _ = found
        arch = archive_and_clear_run_dir(main_root, wt, slug)
        if arch:
            print(f"Archived run.log to {arch.relative_to(main_root)}")

        release_slot(
            main_root=main_root,
            common_dir=common_dir,
            slots_doc=slots_doc,
            slot_key=slot_key,
            slug=slug,
            branch=branch,
            wt=wt,
            base_branch=base_branch,
            delete_worktree=args.delete_worktree,
            force_branch_delete=False,
        )
        if args.delete_worktree:
            print(f"Removed worktree {wt} and deleted branch {branch}.")
        else:
            print(f"Released slot {slot_key} ({wt}) for reuse and deleted branch {branch}.")
        return 0
    finally:
        release_lock(common_dir, "meta", owner_pid=os.getpid())


def cmd_clean(args: argparse.Namespace) -> int:
    validate_slug(args.slug)
    slug = args.slug
    main_root, common_dir = get_repo_topology()

    if not acquire_lock(common_dir, "meta", os.getpid(), run_id=slug, timeout=30.0):
        print("error: timed out waiting for slot metadata lock", file=sys.stderr)
        return 1

    try:
        slots_doc = reconcile_slots(main_root, common_dir, load_slots(common_dir))
        slot_key: str | None = None
        entry: dict[str, Any] | None = None
        for k, e in (slots_doc.get("slots") or {}).items():
            if e.get("run") == slug:
                slot_key, entry = k, e
                break
        if slot_key is None or entry is None:
            print(f"error: no active run named '{slug}'.", file=sys.stderr)
            return 1

        wt = Path(entry["path"]).resolve()
        branch = entry.get("branch") or f"auto/{slug}"
        base_branch = default_base_branch(main_root)

        if not args.force and is_tree_dirty(wt):
            print(
                f"error: run '{slug}' ({wt}) has uncommitted changes. Commit/stash or pass --force.",
                file=sys.stderr,
            )
            return 1

        # Check if branch is merged into base_branch unless --force.
        if not args.force and branch_exists(main_root, branch):
            is_merged = (
                git(main_root, "merge-base", "--is-ancestor", branch, base_branch, check=False).returncode == 0
            )
            if not is_merged:
                print(
                    f"error: branch '{branch}' is not merged into '{base_branch}'. "
                    f"Merge it first (`scripts/run-plan.sh merge {slug}`) or pass --force to discard it.",
                    file=sys.stderr,
                )
                return 1

        if args.force and wt.is_dir():
            git(wt, "reset", "--hard", "-q", check=False)
            git(wt, "clean", "-fd", "-q", check=False)

        arch = archive_and_clear_run_dir(main_root, wt, slug)
        if arch:
            print(f"Archived run.log to {arch.relative_to(main_root)}")

        release_slot(
            main_root=main_root,
            common_dir=common_dir,
            slots_doc=slots_doc,
            slot_key=slot_key,
            slug=slug,
            branch=branch,
            wt=wt,
            base_branch=base_branch,
            delete_worktree=args.delete_worktree,
            force_branch_delete=args.force,
        )
        print(f"Cleaned run '{slug}' (slot {slot_key}).")
        return 0
    finally:
        release_lock(common_dir, "meta", owner_pid=os.getpid())


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="runs.py", description="Parallel run slot & lock manager")
    sub = p.add_subparsers(dest="cmd", required=True)

    p_val = sub.add_parser("validate-slug")
    p_val.add_argument("slug")

    p_ens = sub.add_parser("ensure-run")
    p_ens.add_argument("slug")
    p_ens.add_argument("--base", default="")
    p_ens.add_argument("--max-slots", type=int, default=0)
    p_ens.add_argument("--worktree-dir", default="")

    p_lkp = sub.add_parser("lookup-run")
    p_lkp.add_argument("slug")

    p_det = sub.add_parser("detect-current")
    p_det.add_argument("--cwd", default="")

    p_upd = sub.add_parser("update-state")
    p_upd.add_argument("slug")
    p_upd.add_argument("--stage", default=None)
    p_upd.add_argument("--task", default=None)
    p_upd.add_argument("--attempt", type=int, default=None)
    p_upd.add_argument("--pid", type=int, default=None)

    p_la = sub.add_parser("lock-acquire")
    p_la.add_argument("stage")
    p_la.add_argument("--pid", type=int, required=True)
    p_la.add_argument("--run", default="")
    p_la.add_argument("--timeout", type=float, default=0.0)

    p_lr = sub.add_parser("lock-release")
    p_lr.add_argument("stage")
    p_lr.add_argument("--pid", type=int, default=None)

    sub.add_parser("list-runs")
    sub.add_parser("status")

    p_mrg = sub.add_parser("merge")
    p_mrg.add_argument("slug")
    p_mrg.add_argument("--no-checks", action="store_true")
    p_mrg.add_argument("--allow-unreviewed", action="store_true")
    p_mrg.add_argument("--delete-worktree", action="store_true")

    p_cln = sub.add_parser("clean")
    p_cln.add_argument("slug")
    p_cln.add_argument("--delete-worktree", action="store_true")
    p_cln.add_argument("--force", action="store_true")

    return p


def main(argv: list[str]) -> int:
    args = build_parser().parse_args(argv[1:])
    try:
        if args.cmd == "validate-slug":
            validate_slug(args.slug)
            return 0
        if args.cmd == "ensure-run":
            return cmd_ensure_run(args)
        if args.cmd == "lookup-run":
            return cmd_lookup_run(args)
        if args.cmd == "detect-current":
            return cmd_detect_current(args)
        if args.cmd == "update-state":
            return cmd_update_state(args)
        if args.cmd == "lock-acquire":
            return cmd_lock_acquire(args)
        if args.cmd == "lock-release":
            return cmd_lock_release(args)
        if args.cmd == "list-runs":
            return cmd_list_runs(args)
        if args.cmd == "status":
            return cmd_status(args)
        if args.cmd == "merge":
            return cmd_merge(args)
        if args.cmd == "clean":
            return cmd_clean(args)
    except (ValueError, RuntimeError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
