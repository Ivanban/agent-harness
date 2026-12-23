#!/bin/sh
# Assigns an isolated iOS Simulator (and capped UI_TEST_WORKERS) per parallel harness slot.
# Invoked by core/scripts/run-plan.sh when HARNESS_SLOT is set; prints `export ...` lines for eval.
# Override defaults with IOS_VERSION (default 27), SIMULATOR_BASE (default "iPhone 18 Pro"),
# or SIMULATOR_UDID / UI_TEST_WORKERS. Safe to call again: a worker cap set by this hook
# (HARNESS_AUTO_UI_WORKERS=1) is recomputed for the current HARNESS_SLOTS, a developer's own value is kept.
set -eu

[ -n "${HARNESS_SLOT:-}" ] || exit 0

exec python3 -I - <<'PY'
import json
import os
import re
import shlex
import subprocess
import sys

slot = os.environ.get("HARNESS_SLOT", "").strip()
if not slot:
    sys.exit(0)

slots = max(1, int(os.environ.get("HARNESS_SLOTS", "1") or "1"))
project = re.sub(r"[^A-Za-z0-9._-]+", "-", os.environ.get("HARNESS_PROJECT_NAME", "Harness").strip() or "Harness")
want_ios = tuple(int(p) for p in re.findall(r"\d+", os.environ.get("IOS_VERSION", "27")))
sim_name = f"{project}-Slot-{slot}"

base_pref = os.environ.get("SIMULATOR_BASE", "").strip()
base_candidates = [p for p in [base_pref, "iPhone 18 Pro", "iPhone 17 Pro", "iPhone 17"] if p]


def simctl_json(*args: str) -> dict:
    res = subprocess.run(
        ["xcrun", "simctl", *args, "-j"],
        capture_output=True,
        text=True,
        check=True,
    )
    return json.loads(res.stdout)


def parse_ios_version(runtime_id: str) -> tuple[int, ...] | None:
    m = re.search(r"iOS[- ](\d+(?:[-.]\d+)*)$", runtime_id)
    if not m:
        return None
    return tuple(int(p) for p in re.split(r"[-.]", m.group(1)))


def choose_runtime(runtimes_list: list[dict]) -> tuple[str, str] | None:
    candidates = []
    for rt in runtimes_list:
        if not rt.get("isAvailable", True):
            continue
        rt_id = rt.get("identifier", "")
        ver = parse_ios_version(rt_id)
        if ver is None:
            continue
        if want_ios and ver[: len(want_ios)] != want_ios:
            continue
        candidates.append((ver, rt_id, ".".join(map(str, ver))))
    if not candidates:
        return None
    candidates.sort(key=lambda item: item[0], reverse=True)
    return candidates[0][1], candidates[0][2]


def find_existing_slot_device(devices_by_rt: dict, runtime_id: str) -> str | None:
    for d in devices_by_rt.get(runtime_id, []):
        if d.get("isAvailable", True) and d.get("name") == sim_name:
            return d.get("udid")
    return None


def pick_device_type(devicetypes: list[dict]) -> str | None:
    iphones = [dt for dt in devicetypes if dt.get("name", "").startswith("iPhone")]
    for pref in base_candidates:
        for dt in iphones:
            if dt.get("name") == pref:
                return dt["identifier"]
    return iphones[0]["identifier"] if iphones else None


auto_workers = os.environ.get("HARNESS_AUTO_UI_WORKERS", "") == "1"


def compute_ui_workers() -> int | None:
    if os.environ.get("UI_TEST_WORKERS", "").strip() and not auto_workers:
        return None
    if slots <= 1:
        return None
    try:
        ncpu = int(subprocess.check_output(["sysctl", "-n", "hw.ncpu"], text=True).strip())
        mem_bytes = int(subprocess.check_output(["sysctl", "-n", "hw.memsize"], text=True).strip())
        ram_gb = max(1, mem_bytes // (1024 ** 3))
        total = min(max(1, ncpu // 3), max(1, ram_gb // 8), 6)
    except Exception:
        total = 2
    return max(1, total // slots)


def print_ui_workers() -> None:
    w = compute_ui_workers()
    if w is not None:
        print(f"export UI_TEST_WORKERS={shlex.quote(str(w))}")
        print("export HARNESS_AUTO_UI_WORKERS=1")
    elif auto_workers:
        print("unset UI_TEST_WORKERS HARNESS_AUTO_UI_WORKERS")


# If the caller already pinned SIMULATOR_UDID, preserve it and only cap UI_TEST_WORKERS if needed.
pinned_udid = os.environ.get("SIMULATOR_UDID", "").strip()
if pinned_udid:
    print_ui_workers()
    sys.exit(0)

try:
    rt_data = simctl_json("list", "runtimes", "available")
    dev_data = simctl_json("list", "devices", "available")
except (FileNotFoundError, subprocess.CalledProcessError) as exc:
    print(f"error: failed to inspect iOS Simulators via xcrun simctl: {exc}", file=sys.stderr)
    sys.exit(1)

chosen_rt = choose_runtime(rt_data.get("runtimes", []))
if not chosen_rt:
    want_str = ".".join(map(str, want_ios)) if want_ios else "any"
    print(f"error: no available iOS {want_str} simulator runtime found", file=sys.stderr)
    sys.exit(1)

runtime_id, _ = chosen_rt
udid = find_existing_slot_device(dev_data.get("devices", {}), runtime_id)

if not udid:
    dt_data = simctl_json("list", "devicetypes")
    dt_id = pick_device_type(dt_data.get("devicetypes", []))
    if not dt_id:
        print("error: no iPhone simulator device type found", file=sys.stderr)
        sys.exit(1)
    created = subprocess.run(
        ["xcrun", "simctl", "create", sim_name, dt_id, runtime_id],
        capture_output=True,
        text=True,
        check=True,
    )
    udid = created.stdout.strip()

print(f"export SIMULATOR={shlex.quote(sim_name)}")
print(f"export SIMULATOR_UDID={shlex.quote(udid)}")
print_ui_workers()
PY
