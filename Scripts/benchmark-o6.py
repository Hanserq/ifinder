#!/usr/bin/env python3
"""Repeatable O6 benchmark harness for iFinder (stdlib Python only).

Measures cold launch, settled memory footprint, RSS, CPU, idle wakeups,
process counts, bundle/executable sizes, optional Settings open/close cycles,
and optional dSYM UUID + atos symbolication verification.

Never modifies Vault, Keychain, clipboard, chats, or user app state.
"""
import argparse
import json
import os
import plistlib
import re
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

APP_PATH = Path("/Applications/iFinder.app")
OUT_PATH = Path("build/o6-report.json")

# Binary MiB conversion (1 MiB = 1,048,576 bytes). macOS `footprint` reports binary units.
UNIT_TO_MIB = {
    "B": 1.0 / (1024.0 * 1024.0),
    "KB": 1.0 / 1024.0,
    "KIB": 1.0 / 1024.0,
    "MB": 1.0,
    "MIB": 1.0,
    "GB": 1024.0,
    "GIB": 1024.0,
}

UUID_RE = re.compile(r"UUID:\s+([0-9A-Fa-f-]+)\s+\(([^)]+)\)")
FOOTPRINT_RE = re.compile(r"^\s*Footprint:\s*([0-9.]+)\s*([KMG]?i?B)\b", re.MULTILINE)
PEAK_FOOTPRINT_RE = re.compile(
    r"^\s*Peak(?:\s+Footprint)?:\s*([0-9.]+)\s*([KMG]?i?B)\b",
    re.MULTILINE | re.IGNORECASE,
)
PHYS_FOOTPRINT_RE = re.compile(r"^\s*phys_footprint:\s*([0-9.]+)\s*([KMG]?i?B)\b", re.MULTILINE)
PHYS_PEAK_RE = re.compile(r"^\s*phys_footprint_peak:\s*([0-9.]+)\s*([KMG]?i?B)\b", re.MULTILINE)
TOP_COUNT_RE = re.compile(r"^([0-9]+(?:\.[0-9]+)?)([KMB]?)[+-]?$", re.IGNORECASE)


def run_cmd(cmd: list[str], timeout: float = 15.0) -> subprocess.CompletedProcess[str]:
    return subprocess.run(cmd, text=True, capture_output=True, timeout=timeout, check=False)


def match_to_mib(match: re.Match[str] | None) -> float | None:
    if not match:
        return None
    value = float(match.group(1))
    unit = match.group(2).upper()
    return round(value * UNIT_TO_MIB.get(unit, 1.0), 2)


def compact_reason(proc: subprocess.CompletedProcess[str] | None, fallback: str) -> str:
    if proc is None:
        return fallback
    text = (proc.stderr or proc.stdout or "").strip()
    if not text:
        return fallback
    first_line = text.splitlines()[0].strip()
    return first_line[:240]


def executable_targets(app_exe: Path) -> tuple[str, ...]:
    targets = [str(app_exe)]
    if app_exe.exists():
        resolved = str(app_exe.resolve())
        if resolved not in targets:
            targets.append(resolved)
    return tuple(targets)


def match_executable_prefix(command: str, targets: tuple[str, ...]) -> str | None:
    for target in targets:
        if command == target or command.startswith(target + " ") or command.startswith(target + "\t"):
            return target
    return None


def command_role(command: str, app_exe: Path) -> str:
    prefix = match_executable_prefix(command, executable_targets(app_exe))
    if prefix is None:
        return "main"
    args = command[len(prefix) :].split()
    return "settings" if "--role=settings" in args else "main"


def find_pids(app_exe: Path) -> list[tuple[int, str]]:
    """Find processes whose executable path literally equals app_exe (no regex)."""
    targets = executable_targets(app_exe)
    try:
        proc = run_cmd(["ps", "-axo", "pid,ppid,command"], timeout=5.0)
    except (OSError, subprocess.TimeoutExpired):
        return []
    if proc.returncode != 0:
        return []
    rows: list[tuple[int, str]] = []
    for line in proc.stdout.splitlines()[1:]:
        parts = line.strip().split(None, 2)
        if len(parts) != 3 or not parts[0].isdigit():
            continue
        pid = int(parts[0])
        command = parts[2]
        if match_executable_prefix(command, targets) is not None:
            rows.append((pid, command))
    return rows


def parse_footprint(pid: int) -> dict:
    try:
        proc = run_cmd(["footprint", str(pid)], timeout=15.0)
    except OSError as exc:
        return {
            "footprint_mib": None,
            "peak_footprint_mib": None,
            "footprint_mb": None,
            "peak_footprint_mb": None,
            "footprint_reason": f"footprint unavailable ({exc.strerror or exc})",
        }
    except subprocess.TimeoutExpired:
        return {
            "footprint_mib": None,
            "peak_footprint_mib": None,
            "footprint_mb": None,
            "peak_footprint_mb": None,
            "footprint_reason": "footprint timed out",
        }

    raw = "\n".join(part for part in (proc.stdout, proc.stderr) if part)
    foot_mib = match_to_mib(FOOTPRINT_RE.search(raw))
    peak_mib = match_to_mib(PEAK_FOOTPRINT_RE.search(raw))
    phys_mib = match_to_mib(PHYS_FOOTPRINT_RE.search(raw))
    phys_peak_mib = match_to_mib(PHYS_PEAK_RE.search(raw))

    if (foot_mib is None or foot_mib == 0.0) and phys_mib is not None and phys_mib > 0.0:
        foot_mib = phys_mib
    if (peak_mib is None or peak_mib == 0.0) and phys_peak_mib is not None and phys_peak_mib > 0.0:
        peak_mib = phys_peak_mib

    reason = None
    if foot_mib is None:
        reason = compact_reason(proc, "footprint unavailable")
    elif foot_mib == 0.0 and "operation not permitted" in raw.lower():
        foot_mib = None
        if peak_mib == 0.0:
            peak_mib = None
        reason = "footprint blocked (Operation not permitted)"

    return {
        "footprint_mib": foot_mib,
        "peak_footprint_mib": peak_mib,
        # Deprecated binary-MiB aliases retained for existing readers.
        "footprint_mb": foot_mib,
        "peak_footprint_mb": peak_mib,
        "footprint_reason": reason,
    }


def sample_ps(pid: int) -> dict:
    try:
        proc = run_cmd(["ps", "-o", "pid,ppid,rss,pcpu,etime", "-p", str(pid)], timeout=5.0)
    except (OSError, subprocess.TimeoutExpired):
        return {}
    if proc.returncode != 0:
        return {}
    lines = proc.stdout.strip().splitlines()
    if len(lines) < 2:
        return {}
    fields = lines[1].split()
    if len(fields) < 5:
        return {}
    pid_s, ppid_s, rss_kb, cpu, etime = fields[:5]
    return {
        "pid": int(pid_s),
        "ppid": int(ppid_s),
        "rss_mib": round(int(rss_kb) / 1024.0, 2),
        "cpu_pct": float(cpu),
        "elapsed": etime,
    }


def parse_top_count(token: str) -> int | float | None:
    match = TOP_COUNT_RE.match(token.strip())
    if not match:
        return None
    val = float(match.group(1))
    suffix = match.group(2).upper()
    mult = {"": 1, "K": 1_000, "M": 1_000_000, "B": 1_000_000_000}.get(suffix, 1)
    scaled = val * mult
    return int(round(scaled)) if suffix or scaled.is_integer() else round(scaled, 2)


def sample_idle_wakeups(pid: int) -> dict:
    """Read user-space idle wakeup counter from `top -l 2` (no powermetrics/root needed)."""
    try:
        proc = run_cmd(
            ["top", "-l", "2", "-s", "1", "-pid", str(pid), "-stats", "pid,cpu,idlew"],
            timeout=10.0,
        )
    except OSError as exc:
        return {
            "idle_wakeups": None,
            "idle_wakeups_source": None,
            "idle_wakeups_reason": f"top unavailable ({exc.strerror or exc})",
        }
    except subprocess.TimeoutExpired:
        return {
            "idle_wakeups": None,
            "idle_wakeups_source": None,
            "idle_wakeups_reason": "top timed out",
        }

    if proc.returncode != 0:
        return {
            "idle_wakeups": None,
            "idle_wakeups_source": None,
            "idle_wakeups_reason": compact_reason(proc, f"top exited with {proc.returncode}"),
        }

    lines = proc.stdout.splitlines()
    header_indices = [
        idx
        for idx, line in enumerate(lines)
        if "PID" in line.split() and "IDLEW" in line.split()
    ]
    if not header_indices:
        return {
            "idle_wakeups": None,
            "idle_wakeups_source": None,
            "idle_wakeups_reason": "IDLEW column unavailable in top output",
        }

    last_header_idx = header_indices[-1]
    headers = lines[last_header_idx].split()
    pid_col = headers.index("PID")
    idlew_col = headers.index("IDLEW")
    cpu_col = next((headers.index(name) for name in ("%CPU", "CPU") if name in headers), None)

    for line in lines[last_header_idx + 1 :]:
        cols = line.split()
        if len(cols) <= max(pid_col, idlew_col):
            continue
        if cols[pid_col] != str(pid):
            continue
        wakeups = parse_top_count(cols[idlew_col])
        result: dict = {
            "idle_wakeups": wakeups,
            "idle_wakeups_source": "top -l 2" if wakeups is not None else None,
            "idle_wakeups_reason": None if wakeups is not None else f"unparsed IDLEW value: {cols[idlew_col]}",
        }
        if cpu_col is not None and cpu_col < len(cols):
            try:
                result["top_cpu_pct"] = float(cols[cpu_col].rstrip("+-"))
            except ValueError:
                pass
        return result

    return {
        "idle_wakeups": None,
        "idle_wakeups_source": None,
        "idle_wakeups_reason": f"pid {pid} not present in final top sample",
    }


def sum_numeric(values: list[float | int | None]) -> float | None:
    nums = [v for v in values if isinstance(v, (int, float))]
    if not nums:
        return None
    return round(float(sum(nums)), 2)


def capture_snapshot(
    label: str,
    app_exe: Path,
    anchor_mono: float,
    target_elapsed_s: float | None = None,
    sleep_before_sample_s: float = 0.0,
) -> dict:
    sample_start = time.monotonic()
    pids = find_pids(app_exe)
    processes: list[dict] = []
    for pid, cmd in pids:
        role = command_role(cmd, app_exe)
        entry: dict = {"role": role, "command": cmd}
        entry.update(sample_ps(pid))
        if "pid" not in entry:
            continue
        entry.update(parse_footprint(pid))
        entry.update(sample_idle_wakeups(pid))
        processes.append(entry)

    sample_end = time.monotonic()
    main_procs = [p for p in processes if p["role"] == "main"]
    primary = main_procs[0] if main_procs else None
    main_footprint_mib = primary.get("footprint_mib") if primary else None
    main_peak_footprint_mib = primary.get("peak_footprint_mib") if primary else None
    total_footprint_mib = sum_numeric([p.get("footprint_mib") for p in processes])
    snap: dict = {
        "label": label,
        "captured_at": datetime.now(timezone.utc).isoformat(),
        "sample_started_since_start_s": round(sample_start - anchor_mono, 2),
        "elapsed_since_start_s": round(sample_end - anchor_mono, 2),
        "sample_duration_s": round(sample_end - sample_start, 2),
        "sleep_before_sample_s": round(sleep_before_sample_s, 2),
        "main_process_count": len(main_procs),
        "total_process_count": len(processes),
        "main_footprint_mib": main_footprint_mib,
        "main_peak_footprint_mib": main_peak_footprint_mib,
        "main_rss_mib": primary.get("rss_mib") if primary else None,
        "main_cpu_pct": primary.get("cpu_pct") if primary else None,
        "main_idle_wakeups": primary.get("idle_wakeups") if primary else None,
        "total_footprint_mib": total_footprint_mib,
        "total_rss_mib": sum_numeric([p.get("rss_mib") for p in processes]),
        # Deprecated binary-MiB aliases retained for existing readers.
        "main_footprint_mb": main_footprint_mib,
        "main_peak_footprint_mb": main_peak_footprint_mib,
        "total_footprint_mb": total_footprint_mib,
        "processes": processes,
    }
    if target_elapsed_s is not None:
        snap["target_elapsed_s"] = round(target_elapsed_s, 2)
    return snap


def compute_delta(snapshot: dict, baseline: dict) -> dict:
    fields = [
        "main_footprint_mib",
        "main_peak_footprint_mib",
        "main_footprint_mb",
        "main_peak_footprint_mb",
        "main_rss_mib",
        "main_cpu_pct",
        "main_idle_wakeups",
        "total_footprint_mib",
        "total_footprint_mb",
        "total_rss_mib",
        "main_process_count",
        "total_process_count",
    ]
    deltas: dict[str, float | int | None] = {}
    for field in fields:
        cur = snapshot.get(field)
        base = baseline.get(field)
        if isinstance(cur, (int, float)) and isinstance(base, (int, float)):
            diff = cur - base
            deltas[field] = int(diff) if isinstance(cur, int) and isinstance(base, int) else round(diff, 2)
        else:
            deltas[field] = None
    return {
        "snapshot_label": snapshot.get("label"),
        "baseline_label": baseline.get("label"),
        **deltas,
    }


def bundle_size_bytes(path: Path) -> int:
    total = 0
    for item in path.rglob("*"):
        if not item.is_symlink() and item.is_file():
            total += item.stat().st_size
    return total


def parse_uuids(path: Path) -> tuple[dict[str, str], str]:
    proc = run_cmd(["xcrun", "dwarfdump", "--uuid", str(path)], timeout=15.0)
    raw = "\n".join(part for part in (proc.stdout, proc.stderr) if part).strip()
    uuids = {arch: uuid.upper() for uuid, arch in UUID_RE.findall(raw)}
    return uuids, raw


def resolve_dwarf_binary(dsym_path: Path, exe_name: str) -> Path | None:
    if dsym_path.is_file():
        return dsym_path
    dwarf_dir = dsym_path / "Contents" / "Resources" / "DWARF"
    if not dwarf_dir.is_dir():
        return None
    candidate = dwarf_dir / exe_name
    if candidate.is_file():
        return candidate
    files = sorted(p for p in dwarf_dir.iterdir() if p.is_file())
    return files[0] if files else None


def find_text_load_address(exe_path: Path, arch: str) -> str:
    proc = run_cmd(["xcrun", "otool", "-arch", arch, "-l", str(exe_path)], timeout=15.0)
    if proc.returncode != 0:
        return "0x100000000"
    in_text = False
    for line in proc.stdout.splitlines():
        stripped = line.strip()
        if stripped == "segname __TEXT":
            in_text = True
        elif in_text and stripped.startswith("vmaddr "):
            parts = stripped.split()
            if len(parts) == 2:
                return parts[1]
        elif in_text and stripped.startswith("cmd "):
            in_text = False
    return "0x100000000"


def find_probe_symbol(exe_path: Path, arch: str) -> tuple[str | None, str | None]:
    proc = run_cmd(["xcrun", "nm", "-arch", arch, "-n", str(exe_path)], timeout=15.0)
    if proc.returncode != 0:
        return None, None
    for line in proc.stdout.splitlines():
        parts = line.split(maxsplit=2)
        if len(parts) != 3:
            continue
        addr_hex, sym_type, sym_name = parts
        if sym_type not in ("T", "t") or sym_name == "__mh_execute_header":
            continue
        if re.fullmatch(r"[0-9A-Fa-f]+", addr_hex):
            return f"0x{addr_hex}", sym_name
    return None, None


def check_dsym(app_exe: Path, dsym_path: Path, app_uuids: dict[str, str]) -> dict:
    result: dict = {
        "dsym_path": str(dsym_path),
        "dwarf_path": None,
        "arch": None,
        "app_uuids": app_uuids,
        "dsym_uuids": {},
        "uuid_match": False,
        "load_address": None,
        "probe_address": None,
        "probe_symbol": None,
        "atos_output": None,
        "symbolicated": False,
        "has_source_location": False,
        "error": None,
    }
    if not dsym_path.exists():
        result["error"] = f"dSYM not found: {dsym_path}"
        return result

    dwarf_bin = resolve_dwarf_binary(dsym_path, app_exe.name)
    if dwarf_bin is None:
        result["error"] = f"no DWARF binary under {dsym_path}"
        return result
    result["dwarf_path"] = str(dwarf_bin)

    dsym_uuids, dsym_raw = parse_uuids(dwarf_bin)
    result["dsym_uuids"] = dsym_uuids
    if not app_uuids or not dsym_uuids:
        result["error"] = dsym_raw or "failed to parse Mach-O UUIDs"
        return result

    common_arches = sorted(set(app_uuids) & set(dsym_uuids))
    matched_arches = [arch for arch in common_arches if app_uuids[arch] == dsym_uuids[arch]]
    result["uuid_match"] = bool(app_uuids == dsym_uuids)
    if not matched_arches:
        result["error"] = f"UUID mismatch: app={app_uuids} dsym={dsym_uuids}"
        return result

    arch = matched_arches[0]
    result["arch"] = arch
    load_addr = find_text_load_address(app_exe, arch)
    probe_addr, probe_sym = find_probe_symbol(app_exe, arch)
    result["load_address"] = load_addr
    result["probe_address"] = probe_addr
    result["probe_symbol"] = probe_sym
    if not probe_addr:
        result["error"] = f"no text symbol found in {app_exe} ({arch})"
        return result

    atos = run_cmd(
        ["xcrun", "atos", "-arch", arch, "-o", str(dwarf_bin), "-l", load_addr, probe_addr],
        timeout=15.0,
    )
    atos_out = (atos.stdout or "").strip()
    result["atos_output"] = atos_out or None
    if atos.returncode != 0:
        result["error"] = compact_reason(atos, f"atos exited with {atos.returncode}")
        return result

    looks_raw_hex = bool(re.fullmatch(r"0x[0-9A-Fa-f]+", atos_out))
    result["symbolicated"] = bool(atos_out) and not looks_raw_hex
    result["has_source_location"] = bool(re.search(r"\([^()]+:\d+\)", atos_out))
    if not result["symbolicated"]:
        result["error"] = f"atos did not symbolicate {probe_addr}: {atos_out}"
    elif not result["uuid_match"]:
        result["error"] = f"partial arch UUID mismatch: app={app_uuids} dsym={dsym_uuids}"
    return result


def wait_for_settings(app_exe: Path, expect_present: bool, timeout_s: float = 4.0) -> list[int]:
    deadline = time.monotonic() + timeout_s
    while True:
        settings_pids = [pid for pid, cmd in find_pids(app_exe) if command_role(cmd, app_exe) == "settings"]
        if bool(settings_pids) == expect_present or time.monotonic() >= deadline:
            return settings_pids
        time.sleep(0.15)


def applescript_string(value: str) -> str:
    return value.replace("\\", "\\\\").replace('"', '\\"')


def run_osascript(script: str, timeout: float = 6.0) -> tuple[bool, str | None]:
    try:
        proc = run_cmd(["osascript", "-e", script], timeout=timeout)
    except OSError as exc:
        return False, f"osascript unavailable ({exc.strerror or exc})"
    except subprocess.TimeoutExpired:
        return False, "osascript timed out"
    if proc.returncode != 0:
        return False, compact_reason(proc, f"osascript exited with {proc.returncode}")
    return True, None


def open_settings_best_effort(app_name: str, app_exe: Path) -> tuple[bool, str | None]:
    escaped_name = applescript_string(app_name)
    main_pids = [pid for pid, cmd in find_pids(app_exe) if command_role(cmd, app_exe) == "main"]
    if main_pids:
        verify_frontmost = f"""
        set frontPid to unix id of first application process whose frontmost is true
        if frontPid is not {main_pids[0]} then error "could not activate {escaped_name}"
        """
    else:
        verify_frontmost = f"""
        set frontName to name of first application process whose frontmost is true
        if frontName is not "{escaped_name}" then error "could not activate {escaped_name}"
        """

    # Prefer locale-independent Cmd+, after verifying the target process is frontmost.
    shortcut_script = f"""
    tell application "{escaped_name}" to activate
    delay 0.25
    tell application "System Events"
        {verify_frontmost}
        keystroke "," using command down
    end tell
    """
    ok, err = run_osascript(shortcut_script)
    if ok and wait_for_settings(app_exe, expect_present=True, timeout_s=4.0):
        return True, None

    # Fallback: click the app menu's Settings item via AX shortcut, HIG position, or English title.
    proc_lookup = (
        f'set matches to (every application process whose unix id is {main_pids[0]})'
        if main_pids
        else f'set matches to (every application process whose name is "{escaped_name}")'
    )
    ax_script = f"""
    tell application "System Events"
        {proc_lookup}
        if (count of matches) is 0 then error "process not running"
        tell item 1 of matches
            if not (exists menu bar 1) then error "menu bar unavailable"
            tell menu 1 of menu bar item 1 of menu bar 1
                set menuItems to every menu item
                repeat with mi in menuItems
                    try
                        if (exists attribute "AXMenuItemCmdChar" of mi) then
                            set cmdChar to value of attribute "AXMenuItemCmdChar" of mi
                            set cmdMods to 0
                            if (exists attribute "AXMenuItemCmdModifiers" of mi) then
                                set cmdMods to value of attribute "AXMenuItemCmdModifiers" of mi
                            end if
                            if cmdChar is "," and cmdMods is 0 and (enabled of mi) then
                                click mi
                                return "ax-shortcut"
                            end if
                        end if
                    end try
                end repeat
                if (count of menuItems) >= 3 then
                    try
                        set sepName to name of item 2 of menuItems
                        set thirdItem to item 3 of menuItems
                        if (sepName is missing value) and (enabled of thirdItem) then
                            click thirdItem
                            return "ax-position"
                        end if
                    end try
                end if
                if exists menu item "Settings…" then
                    click menu item "Settings…"
                    return "menu-en"
                end if
            end tell
            error "settings menu item unavailable"
        end tell
    end tell
    """
    ok2, err2 = run_osascript(ax_script)
    if not ok2:
        return False, err2 or err or "failed to open Settings"
    if not wait_for_settings(app_exe, expect_present=True, timeout_s=4.0):
        return False, "Settings process (--role=settings) did not appear after open attempt"
    return True, None


def close_settings_best_effort(settings_pids: list[int]) -> tuple[bool, str | None]:
    if not settings_pids:
        return False, "no settings pid to close"
    pid = settings_pids[0]
    script = f"""
    tell application "System Events"
        set matches to (every application process whose unix id is {pid})
        if (count of matches) is 0 then error "settings process not visible to System Events"
        tell item 1 of matches
            if (count of windows) is 0 then error "no settings window"
            click (first button of front window whose subrole is "AXCloseButton")
        end tell
    end tell
    """
    ok, err = run_osascript(script)
    if ok:
        return True, None

    # Fallback: send Cmd+W only if the settings process itself is frontmost.
    fallback = f"""
    tell application "System Events"
        set matches to (every application process whose unix id is {pid})
        if (count of matches) is 0 then error "settings process not visible"
        set frontmost of item 1 of matches to true
        delay 0.15
        set frontPid to unix id of first application process whose frontmost is true
        if frontPid is not {pid} then error "settings process not frontmost"
        keystroke "w" using command down
    end tell
    """
    ok2, err2 = run_osascript(fallback)
    if not ok2:
        return False, err2 or err or "failed to close Settings"
    return True, None


def wait_until(target_mono: float) -> float:
    remaining = target_mono - time.monotonic()
    if remaining > 0:
        time.sleep(remaining)
        return remaining
    return 0.0


def run_settings_cycles(
    count: int,
    app_name: str,
    app_exe: Path,
    start_mono: float,
    cycle_num: int,
) -> tuple[list[dict], dict]:
    records: list[dict] = []
    completed = 0
    skipped_reason: str | None = None

    for idx in range(1, count + 1):
        opened, open_err = open_settings_best_effort(app_name, app_exe)
        if not opened:
            skipped_reason = open_err or "Settings open skipped"
            records.append({"iteration": idx, "status": "skipped", "stage": "open", "reason": skipped_reason})
            break

        time.sleep(0.5)
        open_snap = capture_snapshot(f"cycle_{cycle_num}_settings_{idx}_open", app_exe, start_mono)
        settings_pids = [p["pid"] for p in open_snap["processes"] if p["role"] == "settings"]

        closed, close_err = close_settings_best_effort(settings_pids)
        if not closed:
            skipped_reason = close_err or "Settings close skipped"
            records.append(
                {
                    "iteration": idx,
                    "status": "skipped",
                    "stage": "close",
                    "reason": skipped_reason,
                    "open_snapshot": open_snap,
                }
            )
            break

        remaining = wait_for_settings(app_exe, expect_present=False, timeout_s=4.0)
        time.sleep(0.5)
        closed_snap = capture_snapshot(f"cycle_{cycle_num}_settings_{idx}_closed", app_exe, start_mono)
        completed += 1
        records.append(
            {
                "iteration": idx,
                "status": "ok",
                "settings_exited": len(remaining) == 0,
                "open_snapshot": open_snap,
                "closed_snapshot": closed_snap,
            }
        )

    summary = {
        "requested": count,
        "completed": completed,
        "skipped": count - completed,
        "reason": skipped_reason,
    }
    return records, summary


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Repeatable O6 benchmark harness for iFinder.")
    parser.add_argument("--app", type=Path, default=APP_PATH, help="Path to iFinder.app bundle.")
    parser.add_argument("--out", type=Path, default=OUT_PATH, help="Output JSON report path.")
    parser.add_argument(
        "--wait-seconds",
        type=float,
        default=6.0,
        help="Initial settle wait after cold launch (default: 6.0s).",
    )
    parser.add_argument("--cycles", type=int, default=1, help="Number of benchmark cycles (default: 1).")
    parser.add_argument("--wait-10s", action="store_true", help="Capture a snapshot at t+10s.")
    parser.add_argument("--wait-30s", action="store_true", help="Capture a snapshot at t+30s.")
    parser.add_argument(
        "--settings-cycles",
        type=int,
        default=0,
        help="Optional best-effort Settings open/close iterations via AppleScript.",
    )
    parser.add_argument(
        "--check-dsym",
        type=Path,
        default=None,
        help="Verify Mach-O UUID match and run an atos symbolication check against this dSYM.",
    )
    parser.add_argument(
        "--no-launch",
        action="store_true",
        help="Do not launch the app if it is not already running.",
    )
    return parser


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()

    if args.cycles < 1:
        parser.error("--cycles must be >= 1")
    if args.settings_cycles < 0:
        parser.error("--settings-cycles must be >= 0")

    exe_name = args.app.stem or "iFinder"
    info_path = args.app / "Contents/Info.plist"
    info = plistlib.loads(info_path.read_bytes()) if info_path.is_file() else {}
    exe_name = info.get("CFBundleExecutable", exe_name)
    app_name = info.get("CFBundleName", args.app.stem or "iFinder")
    exe = args.app / "Contents/MacOS" / exe_name

    app_uuids, uuid_raw = parse_uuids(exe)
    report: dict = {
        "timestamp": datetime.now(timezone.utc).isoformat(),
        "app_path": str(args.app),
        "version": info.get("CFBundleShortVersionString"),
        "build": info.get("CFBundleVersion"),
        "bundle_logical_bytes": bundle_size_bytes(args.app) if args.app.exists() else None,
        "executable_bytes": exe.stat().st_size if exe.is_file() else None,
        "uuid": uuid_raw,
        "uuids": app_uuids,
        "units": {
            "footprint": "binary MiB (1 MiB = 1,048,576 bytes)",
            "rss": "binary MiB (1 MiB = 1,048,576 bytes)",
            "legacy_mb_aliases": "deprecated aliases equal to binary MiB values",
        },
        "options": {
            "cycles": args.cycles,
            "wait_seconds": args.wait_seconds,
            "wait_10s": args.wait_10s,
            "wait_30s": args.wait_30s,
            "settings_cycles": args.settings_cycles,
            "no_launch": args.no_launch,
            "check_dsym": str(args.check_dsym) if args.check_dsym else None,
        },
        "timing_anchor": None,
        "processes": [],
        "main_process_count": 0,
        "total_process_count": 0,
        "post_close_baseline": None,
        "cycles": [],
        "deltas_vs_post_close_baseline": {},
    }

    start_mono = time.monotonic()
    spawn_mono = start_mono
    report["timing_anchor"] = "script_start"
    pids = find_pids(exe)
    launched = False
    if not pids and not args.no_launch:
        launch_start = time.monotonic()
        subprocess.run(["open", "-a", str(args.app)], check=True)
        launched = True
        for _ in range(50):
            pids = find_pids(exe)
            if pids:
                break
            time.sleep(0.1)
        spawn_mono = time.monotonic()
        report["cold_launch_spawn_ms"] = round((spawn_mono - launch_start) * 1000, 1)
        report["timing_anchor"] = "process_spawn"
        start_mono = spawn_mono

    post_close_baseline: dict | None = None
    all_snapshots: list[dict] = []
    settings_totals = {"requested": 0, "completed": 0, "skipped": 0, "reasons": []}

    for cycle_num in range(1, args.cycles + 1):
        anchor_mono = spawn_mono if cycle_num == 1 else time.monotonic()
        cycle_snaps: list[dict] = []

        # Subtract elapsed time (including prior sampling time) via wait_until(anchor_mono + target).
        initial_slept = 0.0
        initial_target: float | None = None
        if cycle_num == 1 and launched and args.wait_seconds > 0:
            initial_target = args.wait_seconds
            initial_slept = wait_until(anchor_mono + initial_target)
        initial = capture_snapshot(
            f"cycle_{cycle_num}_initial",
            exe,
            start_mono,
            target_elapsed_s=initial_target,
            sleep_before_sample_s=initial_slept,
        )
        cycle_snaps.append(initial)

        if args.wait_10s:
            slept_10 = wait_until(anchor_mono + 10.0)
            cycle_snaps.append(
                capture_snapshot(
                    f"cycle_{cycle_num}_wait_10s",
                    exe,
                    start_mono,
                    target_elapsed_s=10.0,
                    sleep_before_sample_s=slept_10,
                )
            )

        if args.wait_30s:
            slept_30 = wait_until(anchor_mono + 30.0)
            cycle_snaps.append(
                capture_snapshot(
                    f"cycle_{cycle_num}_wait_30s",
                    exe,
                    start_mono,
                    target_elapsed_s=30.0,
                    sleep_before_sample_s=slept_30,
                )
            )

        settings_records: list[dict] = []
        settings_summary: dict | None = None
        if args.settings_cycles > 0 and cycle_snaps[-1]["total_process_count"] > 0:
            settings_records, settings_summary = run_settings_cycles(
                args.settings_cycles, app_name, exe, start_mono, cycle_num
            )
            settings_totals["requested"] += settings_summary["requested"]
            settings_totals["completed"] += settings_summary["completed"]
            settings_totals["skipped"] += settings_summary["skipped"]
            if settings_summary["reason"]:
                settings_totals["reasons"].append(settings_summary["reason"])
            for rec in settings_records:
                if "open_snapshot" in rec:
                    cycle_snaps.append(rec["open_snapshot"])
                if "closed_snapshot" in rec:
                    cycle_snaps.append(rec["closed_snapshot"])

        if post_close_baseline is None and args.settings_cycles > 0:
            closed_snaps = [
                rec["closed_snapshot"]
                for rec in settings_records
                if rec.get("status") == "ok" and "closed_snapshot" in rec
            ]
            if closed_snaps:
                post_close_baseline = closed_snaps[0]

        all_snapshots.extend(cycle_snaps)
        cycle_entry: dict = {
            "cycle": cycle_num,
            "snapshots": cycle_snaps,
            "delta_vs_post_close_baseline": (
                compute_delta(cycle_snaps[-1], post_close_baseline)
                if post_close_baseline is not None
                else None
            ),
        }
        if settings_summary is not None:
            cycle_entry["settings_cycles"] = settings_summary
            cycle_entry["settings_cycle_records"] = settings_records
        report["cycles"].append(cycle_entry)

    if post_close_baseline is not None:
        report["post_close_baseline"] = post_close_baseline
        report["deltas_vs_post_close_baseline"] = {
            snap["label"]: compute_delta(snap, post_close_baseline) for snap in all_snapshots
        }

    if args.settings_cycles > 0:
        report["settings_cycles_summary"] = settings_totals

    if all_snapshots:
        final_snap = all_snapshots[-1]
        report["main_process_count"] = final_snap["main_process_count"]
        report["total_process_count"] = final_snap["total_process_count"]
        report["processes"] = final_snap["processes"]

    exit_code = 0
    if args.check_dsym is not None:
        dsym_result = check_dsym(exe, args.check_dsym, app_uuids)
        report["dsym_check"] = dsym_result
        if not dsym_result["uuid_match"] or not dsym_result["symbolicated"]:
            exit_code = 1

    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(report, indent=2))
    return exit_code


if __name__ == "__main__":
    sys.exit(main())
