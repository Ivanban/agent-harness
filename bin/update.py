#!/usr/bin/env python3
"""Vendors, updates, verifies, and exports .harness/ in a consuming project.

Vendors only bin/, core/, LICENSE, README.md, and the active stacks declared in
harness.json (omitting .git, tests/, caches, and unused stacks). Records
provenance and SHA-256 checksums in .harness/.vendored.json.

Usage:
    scripts/update-harness.sh                           Update from harness.json repo/ref
    scripts/update-harness.sh --ref <branch|tag|sha>    Update to a specific ref (--pin saves to harness.json)
    scripts/update-harness.sh --from <local-dir>        Vendor from a local harness checkout
    scripts/update-harness.sh --local                   Shorthand for --from "$HARNESS_LOCAL_REPO"
    scripts/update-harness.sh --export [local-dir]      Copy local .harness/ edits back to a harness checkout
    scripts/update-harness.sh --status                  Show vendored version and check upstream status
    scripts/update-harness.sh --check                   Offline integrity check against .vendored.json
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any


DEFAULT_REPO = "https://github.com/Ivanban/agent-harness.git"
DEFAULT_REF = "main"
VENDORED_META = ".vendored.json"
TOP_LEVEL_FILES = ("LICENSE", "README.md")
ALWAYS_DIRS = ("bin", "core")
IGNORED_NAMES = {".git", ".DS_Store", "__pycache__", VENDORED_META}


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def should_skip_part(name: str) -> bool:
    return name in IGNORED_NAMES or name.endswith(".pyc")


def resolve_project_root(explicit: str | None) -> Path:
    if explicit:
        return Path(explicit).resolve()
    env_root = os.environ.get("HARNESS_PROJECT_ROOT")
    if env_root:
        return Path(env_root).resolve()
    script_parent = Path(__file__).resolve().parent.parent
    if script_parent.name == ".harness":
        return script_parent.parent.resolve()
    return Path.cwd().resolve()


def load_harness_json(project_root: Path) -> dict[str, Any]:
    manifest = project_root / "harness.json"
    if not manifest.is_file():
        raise FileNotFoundError(f"Missing {manifest}")
    with manifest.open(encoding="utf-8") as fh:
        data = json.load(fh)
    if not isinstance(data, dict):
        raise ValueError(f"{manifest} must contain a JSON object")
    return data


def save_harness_json(project_root: Path, data: dict[str, Any]) -> None:
    manifest = project_root / "harness.json"
    manifest.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")


def load_vendored_meta(harness_dir: Path) -> dict[str, Any] | None:
    meta_path = harness_dir / VENDORED_META
    if not meta_path.is_file():
        return None
    with meta_path.open(encoding="utf-8") as fh:
        data = json.load(fh)
    return data if isinstance(data, dict) else None


def collect_disk_hashes(harness_dir: Path) -> dict[str, str]:
    hashes: dict[str, str] = {}
    if not harness_dir.is_dir():
        return hashes
    for root, dirs, files in os.walk(harness_dir):
        dirs[:] = sorted(d for d in dirs if not should_skip_part(d))
        root_path = Path(root)
        for fname in sorted(files):
            if should_skip_part(fname):
                continue
            fpath = root_path / fname
            if fpath.is_symlink():
                continue
            rel = fpath.relative_to(harness_dir).as_posix()
            hashes[rel] = sha256_file(fpath)
    return hashes


def diff_vendored(harness_dir: Path, meta: dict[str, Any]) -> tuple[list[str], list[str], list[str]]:
    expected: dict[str, str] = dict(meta.get("files") or {})
    actual = collect_disk_hashes(harness_dir)
    modified = sorted(p for p, h in actual.items() if p in expected and expected[p] != h)
    added = sorted(p for p in actual if p not in expected)
    removed = sorted(p for p in expected if p not in actual)
    return modified, added, removed


def git_output(args: list[str], cwd: Path | None = None) -> tuple[int, str, str]:
    res = subprocess.run(
        ["git", *args],
        cwd=cwd,
        capture_output=True,
        text=True,
    )
    return res.returncode, res.stdout.strip(), res.stderr.strip()


def read_git_info(src_dir: Path) -> tuple[str, bool, str]:
    """Returns (commit_sha, is_dirty, origin_url_or_empty)."""
    rc, commit, _ = git_output(["rev-parse", "HEAD"], cwd=src_dir)
    if rc != 0:
        return "unknown", True, ""
    rc_st, st_out, _ = git_output(["status", "--porcelain"], cwd=src_dir)
    dirty = (rc_st != 0) or bool(st_out)
    rc_url, url, _ = git_output(["remote", "get-url", "origin"], cwd=src_dir)
    return commit, dirty, (url if rc_url == 0 else "")


def fetch_remote_repo(repo: str, ref: str, dest: Path) -> str:
    """Clones repo at ref (branch, tag, or commit SHA) into dest and returns resolved commit SHA."""
    rc, _, err = git_output(
        ["clone", "--quiet", "--depth", "1", "--branch", ref, "--single-branch", repo, str(dest)]
    )
    if rc != 0:
        if dest.exists():
            shutil.rmtree(dest)
        dest.mkdir(parents=True, exist_ok=True)
        rc_init, _, err_init = git_output(["init", "-q"], cwd=dest)
        if rc_init != 0:
            raise RuntimeError(f"git init failed: {err_init}")
        rc_rem, _, err_rem = git_output(["remote", "add", "origin", repo], cwd=dest)
        if rc_rem != 0:
            raise RuntimeError(f"git remote add failed: {err_rem}")
        rc_fetch, _, err_fetch = git_output(["fetch", "--quiet", "--depth", "1", "origin", ref], cwd=dest)
        if rc_fetch != 0:
            raise RuntimeError(
                f"Failed to fetch ref '{ref}' from {repo}.\n"
                f"clone error: {err}\nfetch error: {err_fetch}"
            )
        rc_co, _, err_co = git_output(["checkout", "-q", "FETCH_HEAD"], cwd=dest)
        if rc_co != 0:
            raise RuntimeError(f"git checkout FETCH_HEAD failed: {err_co}")

    rc_head, commit, err_head = git_output(["rev-parse", "HEAD"], cwd=dest)
    if rc_head != 0:
        raise RuntimeError(f"Could not resolve commit SHA after fetch: {err_head}")
    return commit


def iter_source_files(src_root: Path, stacks: list[str]) -> list[Path]:
    """Lists relative paths to vendor from src_root for the active stacks."""
    selected: list[Path] = []

    for fname in TOP_LEVEL_FILES:
        fpath = src_root / fname
        if fpath.is_file():
            selected.append(Path(fname))

    for dname in ALWAYS_DIRS:
        base = src_root / dname
        if not base.is_dir():
            raise FileNotFoundError(f"Harness source is missing required directory: {base}")
        for root, dirs, files in os.walk(base):
            dirs[:] = sorted(d for d in dirs if not should_skip_part(d))
            root_path = Path(root)
            for fname in sorted(files):
                if should_skip_part(fname):
                    continue
                fpath = root_path / fname
                if fpath.is_symlink():
                    continue
                selected.append(fpath.relative_to(src_root))

    for stack_name in stacks:
        stack_dir = src_root / "stacks" / stack_name
        if not (stack_dir / "stack.json").is_file():
            raise FileNotFoundError(f"Stack '{stack_name}' not found in harness source at {stack_dir}")
        for root, dirs, files in os.walk(stack_dir):
            dirs[:] = sorted(d for d in dirs if not should_skip_part(d))
            root_path = Path(root)
            for fname in sorted(files):
                if should_skip_part(fname):
                    continue
                fpath = root_path / fname
                if fpath.is_symlink():
                    continue
                selected.append(fpath.relative_to(src_root))

    return sorted(set(selected))


def copy_file_preserving_exec(src: Path, dst: Path) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(src, dst)
    src_mode = src.stat().st_mode
    if src_mode & stat.S_IXUSR:
        dst.chmod(dst.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def vendor_tree(
    src_root: Path,
    project_root: Path,
    stacks: list[str],
    repo: str,
    ref: str,
    commit: str,
    is_local: bool,
    dirty_source: bool,
) -> dict[str, Any]:
    rel_files = iter_source_files(src_root, stacks)
    target_dir = project_root / ".harness"
    stage_dir = project_root / f".harness.stage-{os.getpid()}"
    backup_dir = project_root / f".harness.old-{os.getpid()}"

    if stage_dir.exists():
        shutil.rmtree(stage_dir)
    stage_dir.mkdir(parents=True, exist_ok=True)

    file_hashes: dict[str, str] = {}
    try:
        for rel in rel_files:
            src_file = src_root / rel
            dst_file = stage_dir / rel
            copy_file_preserving_exec(src_file, dst_file)
            file_hashes[rel.as_posix()] = sha256_file(dst_file)

        meta: dict[str, Any] = {
            "schemaVersion": 1,
            "repo": repo,
            "ref": ref,
            "commit": commit,
            "local": is_local,
            "dirtySource": dirty_source,
            "stacks": list(stacks),
            "files": file_hashes,
        }
        (stage_dir / VENDORED_META).write_text(
            json.dumps(meta, indent=2) + "\n",
            encoding="utf-8",
        )

        if backup_dir.exists():
            shutil.rmtree(backup_dir)
        had_existing = target_dir.exists() or target_dir.is_symlink()
        if had_existing:
            target_dir.rename(backup_dir)
        try:
            stage_dir.rename(target_dir)
        except Exception:
            if had_existing and backup_dir.exists() and not target_dir.exists():
                backup_dir.rename(target_dir)
            raise
        if backup_dir.exists():
            if backup_dir.is_symlink():
                backup_dir.unlink()
            else:
                shutil.rmtree(backup_dir)
        return meta
    finally:
        if stage_dir.exists():
            shutil.rmtree(stage_dir)


def cmd_check(project_root: Path) -> int:
    harness_dir = project_root / ".harness"
    if not harness_dir.exists():
        print("warning: .harness directory is missing", file=sys.stderr)
        return 1
    if harness_dir.is_symlink():
        print("ok: .harness is a symlink (skipping vendored integrity check)")
        return 0
    if (harness_dir / ".git").exists():
        print("warning: .harness is still a Git submodule (not vendored)")
        return 1

    meta = load_vendored_meta(harness_dir)
    if meta is None:
        print("warning: .harness/.vendored.json is missing; run scripts/update-harness.sh to record provenance")
        return 1

    modified, added, removed = diff_vendored(harness_dir, meta)
    warnings: list[str] = []

    if modified or added or removed:
        warnings.append(".harness has local edits not matching .vendored.json:")
        for p in modified:
            warnings.append(f"  modified: .harness/{p}")
        for p in added:
            warnings.append(f"  added:    .harness/{p}")
        for p in removed:
            warnings.append(f"  removed:  .harness/{p}")
        warnings.append("Export edits with scripts/update-harness.sh --export <harness-repo>, or refresh with --force.")

    if meta.get("local"):
        suffix = " (from dirty working tree)" if meta.get("dirtySource") else ""
        warnings.append(
            f".harness was vendored from a local checkout{suffix} at {str(meta.get('commit', 'unknown'))[:12]}. "
            "Push your harness changes and run scripts/update-harness.sh to lock to upstream."
        )

    if warnings:
        for line in warnings:
            print(f"warning: {line}")
        return 1

    short_sha = str(meta.get("commit", "unknown"))[:12]
    ref = meta.get("ref", "unknown")
    print(f"ok: .harness matches .vendored.json ({ref} @ {short_sha})")
    return 0


def cmd_status(project_root: Path, offline: bool) -> int:
    harness_dir = project_root / ".harness"
    meta = load_vendored_meta(harness_dir)
    if meta is None:
        if (harness_dir / ".git").exists():
            print("Harness mode: Git submodule (not yet migrated to vendored)")
        elif harness_dir.is_symlink():
            print(f"Harness mode: symlink -> {os.readlink(harness_dir)}")
        else:
            print("Harness mode: unknown (.harness/.vendored.json not found)")
        return 1

    repo = str(meta.get("repo") or DEFAULT_REPO)
    ref = str(meta.get("ref") or DEFAULT_REF)
    commit = str(meta.get("commit") or "unknown")
    stacks = meta.get("stacks") or []
    mode = "vendored (local checkout)" if meta.get("local") else "vendored"
    if meta.get("dirtySource"):
        mode += " [dirty source]"

    print(f"Harness mode:   {mode}")
    print(f"Repository:     {repo}")
    print(f"Ref:            {ref}")
    print(f"Commit:         {commit}")
    print(f"Active stacks:  {', '.join(stacks) if stacks else 'none'}")

    modified, added, removed = diff_vendored(harness_dir, meta)
    if modified or added or removed:
        print("Local changes:")
        for p in modified:
            print(f"  modified: .harness/{p}")
        for p in added:
            print(f"  added:    .harness/{p}")
        for p in removed:
            print(f"  removed:  .harness/{p}")
    else:
        print("Local changes:  none")

    local_env = os.environ.get("HARNESS_LOCAL_REPO")
    if local_env and Path(local_env).is_dir():
        l_commit, l_dirty, _ = read_git_info(Path(local_env))
        dirty_tag = " (dirty)" if l_dirty else ""
        state = "up to date" if l_commit == commit and not l_dirty else f"local HEAD is {l_commit[:12]}{dirty_tag}"
        print(f"Local repo:     {local_env} — {state}")

    if not offline and repo:
        rc, out, _ = git_output(["ls-remote", repo, ref])
        if rc == 0 and out:
            remote_sha = out.splitlines()[0].split()[0]
            if remote_sha == commit:
                print(f"Upstream:       up to date ({remote_sha[:12]})")
            else:
                print(f"Upstream:       update available ({commit[:12]} -> {remote_sha[:12]})")
        else:
            print("Upstream:       unreachable (or ref is a commit SHA)")
    return 0


def cmd_export(project_root: Path, dest_arg: str | None) -> int:
    dest_str = dest_arg or os.environ.get("HARNESS_LOCAL_REPO")
    if not dest_str:
        print(
            "error: specify a target harness checkout path (--export <dir>) or set HARNESS_LOCAL_REPO.",
            file=sys.stderr,
        )
        return 2

    dest_root = Path(dest_str).resolve()
    if not (dest_root / "bin" / "sync.py").is_file() or not (dest_root / "core").is_dir():
        print(f"error: {dest_root} does not look like an agent-harness checkout", file=sys.stderr)
        return 1

    harness_dir = project_root / ".harness"
    if not harness_dir.is_dir():
        print(f"error: missing {harness_dir}", file=sys.stderr)
        return 1

    meta = load_vendored_meta(harness_dir)
    if meta is not None:
        modified, added, removed = diff_vendored(harness_dir, meta)
        to_copy = modified + added
        if not to_copy and not removed:
            print("No local edits in .harness/ to export.")
            return 0
    else:
        to_copy = sorted(collect_disk_hashes(harness_dir).keys())
        removed = []

    for rel in to_copy:
        src = harness_dir / rel
        dst = dest_root / rel
        copy_file_preserving_exec(src, dst)
        print(f"exported: {rel} -> {dst}")

    for rel in removed:
        print(f"note: .harness/{rel} was removed locally; delete {dest_root / rel} manually if intended")

    print("\nNext steps in your harness repo:")
    print(f"  cd {dest_root}")
    print("  git diff")
    print("  python3 tests/check-harness.py")
    print("  # commit & push, then run scripts/update-harness.sh in this project")
    return 0


def cmd_update(args: argparse.Namespace, project_root: Path) -> int:
    harness_dir = project_root / ".harness"

    if harness_dir.exists() and not harness_dir.is_symlink() and (harness_dir / ".git").exists():
        print(
            "error: .harness is currently a Git submodule. Remove the submodule first:\n"
            "  git submodule deinit -f .harness && git rm -f .harness && rm -rf .git/modules/.harness",
            file=sys.stderr,
        )
        return 1

    if harness_dir.is_dir() and not harness_dir.is_symlink() and not args.force:
        existing_meta = load_vendored_meta(harness_dir)
        if existing_meta is not None:
            modified, added, removed = diff_vendored(harness_dir, existing_meta)
            if modified or added or removed:
                print("error: .harness has unexported local edits:", file=sys.stderr)
                for p in modified:
                    print(f"  modified: .harness/{p}", file=sys.stderr)
                for p in added:
                    print(f"  added:    .harness/{p}", file=sys.stderr)
                for p in removed:
                    print(f"  removed:  .harness/{p}", file=sys.stderr)
                print(
                    "Export them first (scripts/update-harness.sh --export <harness-repo>) "
                    "or re-run with --force to discard them.",
                    file=sys.stderr,
                )
                return 1

    manifest = load_harness_json(project_root)
    harness_cfg = manifest.get("harness") or {}
    repo = args.repo or str(harness_cfg.get("repo") or DEFAULT_REPO)
    ref = args.ref or str(harness_cfg.get("ref") or DEFAULT_REF)

    if args.stacks is not None:
        stacks = [s.strip() for s in args.stacks.split(",") if s.strip()]
    else:
        stacks = list(manifest.get("stacks", []))

    local_src: Path | None = None
    if args.from_dir:
        local_src = Path(args.from_dir).resolve()
    elif args.local:
        env_local = os.environ.get("HARNESS_LOCAL_REPO")
        if not env_local:
            print("error: --local requires HARNESS_LOCAL_REPO to be set", file=sys.stderr)
            return 2
        local_src = Path(env_local).resolve()

    if local_src is not None:
        if not local_src.is_dir():
            print(f"error: local harness directory not found: {local_src}", file=sys.stderr)
            return 1
        commit, dirty, origin_url = read_git_info(local_src)
        effective_repo = args.repo or str(harness_cfg.get("repo") or origin_url or DEFAULT_REPO)
        meta = vendor_tree(
            src_root=local_src,
            project_root=project_root,
            stacks=stacks,
            repo=effective_repo,
            ref=ref,
            commit=commit,
            is_local=True,
            dirty_source=dirty,
        )
        source_desc = f"local {local_src} @ {commit[:12]}" + (" (dirty)" if dirty else "")
    else:
        with tempfile.TemporaryDirectory(prefix="agent-harness-fetch-") as td:
            clone_dir = Path(td) / "src"
            commit = fetch_remote_repo(repo, ref, clone_dir)
            meta = vendor_tree(
                src_root=clone_dir,
                project_root=project_root,
                stacks=stacks,
                repo=repo,
                ref=ref,
                commit=commit,
                is_local=False,
                dirty_source=False,
            )
        source_desc = f"{repo} ({ref} @ {commit[:12]})"

    if args.pin:
        updated_cfg = dict(harness_cfg)
        updated_cfg["repo"] = meta["repo"]
        updated_cfg["ref"] = ref
        manifest["harness"] = updated_cfg
        save_harness_json(project_root, manifest)
        print(f"pinned: harness.json -> {meta['repo']} @ {ref}")

    print(
        f"vendored: .harness ({len(meta['files'])} files, stacks: "
        f"{', '.join(stacks) if stacks else 'none'}) from {source_desc}"
    )

    env = dict(os.environ, HARNESS_PROJECT_ROOT=str(project_root))
    if not args.no_sync:
        res = subprocess.run(
            [sys.executable, "-I", str(project_root / ".harness" / "bin" / "sync.py")],
            cwd=project_root,
            env=env,
        )
        if res.returncode != 0:
            return res.returncode

    if not args.no_doctor:
        subprocess.run(
            [sys.executable, "-I", str(project_root / ".harness" / "bin" / "doctor.py")],
            cwd=project_root,
            env=env,
        )

    return 0


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Vendor, update, verify, or export .harness/ for a project.",
    )
    parser.add_argument("--project", help="Project root directory (defaults to HARNESS_PROJECT_ROOT or repo root)")
    parser.add_argument("--repo", help="Override harness repository URL")
    parser.add_argument("--ref", help="Git branch, tag, or commit SHA to fetch")
    parser.add_argument("--pin", action="store_true", help="Write --ref (and --repo) into harness.json")
    parser.add_argument("--from", dest="from_dir", help="Vendor from a local harness checkout instead of remote")
    parser.add_argument("--local", action="store_true", help="Shorthand for --from \"$HARNESS_LOCAL_REPO\"")
    parser.add_argument(
        "--export",
        nargs="?",
        const="",
        default=None,
        metavar="DIR",
        help="Copy local .harness/ edits back into DIR (or $HARNESS_LOCAL_REPO)",
    )
    parser.add_argument("--status", action="store_true", help="Show vendored version and upstream status")
    parser.add_argument("--offline", action="store_true", help="Skip remote git ls-remote check in --status")
    parser.add_argument("--check", action="store_true", help="Offline integrity check against .vendored.json")
    parser.add_argument("--force", action="store_true", help="Overwrite unexported local edits in .harness/")
    parser.add_argument("--stacks", help="Comma-separated stack list override (defaults to harness.json)")
    parser.add_argument("--no-sync", action="store_true", help="Skip running sync.py after updating")
    parser.add_argument("--no-doctor", action="store_true", help="Skip running doctor.py after updating")
    return parser.parse_args(argv)


def main(argv: list[str]) -> int:
    args = parse_args(argv)
    project_root = resolve_project_root(args.project)

    try:
        if args.check:
            return cmd_check(project_root)
        if args.status:
            return cmd_status(project_root, offline=args.offline)
        if args.export is not None:
            return cmd_export(project_root, args.export or None)
        return cmd_update(args, project_root)
    except (FileNotFoundError, ValueError, RuntimeError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
