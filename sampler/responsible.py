#!/usr/bin/env python3
"""responsible.py -- every process on this Mac, grouped by the app macOS holds responsible.

The sampler behind reaper-af. The app draws its JSON; every number and every grouping
decision is made here. Standard library and ctypes only, so it runs under /usr/bin/python3
from the Xcode Command Line Tools.

Rules:
- Group by RESPONSIBLE process (responsibility_get_pid_responsible_for_pid), not by parent.
  A parent that exits hands its children to launchd; their responsible app does not change.
- Memory is phys_footprint, which includes compressed and swapped pages. Never ps rss.
- A value that cannot be read is absent (null), never 0.
- CPU and disk figures are rates over one sampling window, not lifetime totals.
- kill verifies each pid's start time before signalling, so a recycled pid is not hit.

Usage:
  responsible.py table  [--interval 1.0]       human table (the default)
  responsible.py sample [--interval 1.0]       the same as JSON
  responsible.py who PID [...]                 JSON: who owns each pid (group, session, responsible app, parents)
                                               exit 0 all found, 3 at least one not running
  responsible.py who --path DIR                JSON: your processes with a cwd, binary or open file inside DIR
                                               exit 0 none, 1 some, 3 UNKNOWN (a process could not be read)
  responsible.py kill PID:START [...] [--signal TERM|KILL]
  responsible.py bench                         compare memory readings against top
  responsible.py selftest
"""
from __future__ import annotations

import contextlib
import ctypes
import functools
import io
import json
import os
import pwd
import re
import signal
import subprocess
import sys
import time
from collections import Counter, defaultdict
from typing import Callable, Dict, List, Optional, Tuple

# ---------------------------------------------------------------- CFG
CFG = {
    "INTERVAL_S": 1.0,          # sampling window for CPU and disk rates
    "TOP_TIMEOUT_S": 20,
    "PROTECTED_NAMES": {"launchd", "kernel_task", "WindowServer", "loginwindow"},
    "SYSTEM_PREFIXES": ("/System/", "/usr/libexec/", "/usr/sbin/", "/sbin/", "/usr/bin/",
                        "/Library/Apple/", "/bin/"),
    "INTERPRETERS": re.compile(r"^(python[\d.]*|Python|node|bun|deno|ruby|perl|bash|zsh|sh|uv)$"),
    "TERMINALS": {"Warp", "Terminal", "iTerm", "iTerm2", "Ghostty", "Alacritty", "kitty", "WezTerm"},
    "AGENT_BINARIES": {"codex": "Codex", "cursor-agent": "Cursor agent"},
    "MAX_ANCESTRY": 12,
    # An argument that says "the next thing is program text", by interpreter.
    "INLINE_CODE": ((re.compile(r"python[\d.]*|Python"), re.compile(r"-[bBdEhiIOPqRsStuvx]*c"), "-c"),
                    (re.compile(r"bash|zsh|sh"), re.compile(r"-[A-Za-z]*c"), "-c"),
                    (re.compile(r"ruby|perl"), re.compile(r"-[A-Za-z0-9]*[eE]"), "-e"),
                    (re.compile(r"node|bun|deno"), re.compile(r"(-e|-p|-pe|--eval|--print)(=|$)"), "-e")),
    "INTERPRETER_APPS": {"Python", "Python3"},
    # Set this variable on anything you launch and reaper-af files it under that name.
    "OWNER_ENV": "REAPER_AF_OWNER",
    "SESSION_KEYS": ("CLAUDE_CODE_SESSION_NAME", "CLAUDE_CODE_SESSION_ID", "CODEX_SESSION_ID"),
    "ENV_KEYS": ("REAPER_AF_OWNER", "XPC_SERVICE_NAME", "__CFBundleIdentifier",
                 "CLAUDE_CODE_SESSION_ID", "CLAUDE_CODE_SESSION_NAME",
                 "CODEX_SESSION_ID", "TERM_PROGRAM", "PWD"),
}

def _output(cmd: List[str], **kw) -> str:
    """stdout of a system tool, by absolute path so PATH cannot swap it, in the C locale
    so dates and numbers parse whatever language the user has set."""
    return subprocess.run(cmd, capture_output=True, text=True, errors="replace",
                          env={**os.environ, "LC_ALL": "C"}, **kw).stdout


# ---------------------------------------------------------------- libproc via ctypes
_lp = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
_libc = ctypes.CDLL(None, use_errno=True)
_resp = getattr(_libc, "responsibility_get_pid_responsible_for_pid", None)
if _resp is not None:
    _resp.restype = ctypes.c_int
    _resp.argtypes = [ctypes.c_int]

PROC_PIDTBSDINFO = 3
RUSAGE_INFO_V4 = 4
# rusage_info_v4 offsets: uuid[16], user, system, pkg_idle, interrupt, pageins, wired,
# resident, phys_footprint(72), ..., diskio_bytesread(144), diskio_byteswritten(152)
_OFF_USER, _OFF_SYS, _OFF_FOOTPRINT = 16, 24, 72
_OFF_DISK_R, _OFF_DISK_W = 144, 152


class _BsdInfo(ctypes.Structure):
    _fields_ = [("flags", ctypes.c_uint32), ("status", ctypes.c_uint32), ("xstatus", ctypes.c_uint32),
                ("pid", ctypes.c_uint32), ("ppid", ctypes.c_uint32), ("uid", ctypes.c_uint32),
                ("gid", ctypes.c_uint32), ("ruid", ctypes.c_uint32), ("rgid", ctypes.c_uint32),
                ("svuid", ctypes.c_uint32), ("svgid", ctypes.c_uint32), ("rfu_1", ctypes.c_uint32),
                ("comm", ctypes.c_char * 16), ("name", ctypes.c_char * 32), ("nfiles", ctypes.c_uint32),
                ("pgid", ctypes.c_uint32), ("pjobc", ctypes.c_uint32), ("e_tdev", ctypes.c_uint32),
                ("e_tpgid", ctypes.c_uint32), ("nice", ctypes.c_int32), ("start_tvsec", ctypes.c_uint64),
                ("start_tvusec", ctypes.c_uint64)]


class _Timebase(ctypes.Structure):
    _fields_ = [("numer", ctypes.c_uint32), ("denom", ctypes.c_uint32)]


def _ns_per_tick() -> float:
    tb = _Timebase()
    _libc.mach_timebase_info(ctypes.byref(tb))
    return tb.numer / tb.denom


NS_PER_TICK = _ns_per_tick()


def all_pids() -> List[int]:
    n = _lp.proc_listallpids(None, 0)
    buf = (ctypes.c_int * (n + 64))()
    n = _lp.proc_listallpids(buf, ctypes.sizeof(buf))
    return [p for p in buf[:n] if p > 0]


def bsd_info(pid: int) -> Optional[_BsdInfo]:
    info = _BsdInfo()
    got = _lp.proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, ctypes.byref(info), ctypes.sizeof(info))
    return info if got == ctypes.sizeof(info) else None


def pid_path(pid: int) -> str:
    buf = ctypes.create_string_buffer(4096)
    return buf.value.decode(errors="replace") if _lp.proc_pidpath(pid, buf, 4096) > 0 else ""


def pid_cwd(pid: int) -> str:
    """Working directory, via PROC_PIDVNODEPATHINFO. Own-user processes only; "" otherwise."""
    buf = ctypes.create_string_buffer(2352)        # sizeof(struct proc_vnodepathinfo)
    if _lp.proc_pidinfo(pid, 9, 0, buf, 2352) != 2352:
        return ""
    return buf.raw[152:152 + 1024].split(b"\0", 1)[0].decode(errors="replace")


def rusage(pid: int) -> Optional[Tuple[int, int, int, int]]:
    """(footprint bytes, cpu ns, disk read bytes, disk write bytes), or None if not permitted."""
    buf = ctypes.create_string_buffer(512)
    if _lp.proc_pid_rusage(pid, RUSAGE_INFO_V4, buf) != 0:
        return None
    raw = buf.raw

    def u(off: int) -> int:
        return int.from_bytes(raw[off:off + 8], "little")
    return (u(_OFF_FOOTPRINT), int((u(_OFF_USER) + u(_OFF_SYS)) * NS_PER_TICK),
            u(_OFF_DISK_R), u(_OFF_DISK_W))


def responsible(pid: int) -> int:
    return _resp(pid) if _resp is not None else -1


def procargs(pid: int) -> Tuple[List[str], Dict[str, str]]:
    """argv plus the env keys we attribute by, via KERN_PROCARGS2. Own-user processes only."""
    mib = (ctypes.c_int * 3)(1, 49, pid)  # CTL_KERN, KERN_PROCARGS2
    size = ctypes.c_size_t(1 << 18)
    buf = ctypes.create_string_buffer(size.value)
    if _libc.sysctl(mib, 3, buf, ctypes.byref(size), None, 0) != 0:
        return [], {}
    raw = buf.raw[:size.value]
    argc = int.from_bytes(raw[:4], "little")
    # exec path, NUL padding, then argc arguments, then the environment. Empty arguments
    # are kept: dropping one would move an environment entry into argv.
    parts = raw[4:].partition(b"\0")[2].lstrip(b"\0").split(b"\0")
    argv = [p.decode(errors="replace") for p in parts[:argc]]
    env: Dict[str, str] = {}
    for p in parts[argc:]:
        k, _, v = p.decode(errors="replace").partition("=")
        if k in CFG["ENV_KEYS"]:
            env[k] = v
    return argv, env


# ---------------------------------------------------------------- top (fills the root-owned gap)
def parse_top_mem(text: str) -> int:
    """`top` MEM cell ("975M", "12K", "1.2G", "43M+") -> bytes; -1 if unparseable, never 0,
    because an invented 0 hides a hog at the bottom of every ranking."""
    m = re.fullmatch(r"([\d.]+)([BKMG])[+-]?", text.strip())
    if not m:
        return -1
    return int(float(m.group(1)) * {"B": 1, "K": 1 << 10, "M": 1 << 20, "G": 1 << 30}[m.group(2)])


def parse_top_int(text: str) -> Optional[int]:
    m = re.match(r"(\d+)", text.strip())
    return int(m.group(1)) if m else None


def read_top(samples: int, interval: float) -> Dict[int, dict]:
    """pid -> mem, cmprs, cpu, threads, ports, from the LAST sample. top reads root-owned
    processes as an ordinary user, and its MEM is Activity Monitor's Memory column."""
    cmd = ["/usr/bin/top", "-l", str(samples), "-s", str(max(1, int(round(interval)))),
           "-stats", "pid,mem,cmprs,cpu,th,ports"]
    out = _output(cmd, timeout=CFG["TOP_TIMEOUT_S"])
    blocks = out.split("\nPID ")
    rows: Dict[int, dict] = {}
    for line in (blocks[-1].splitlines()[1:] if len(blocks) > 1 else []):
        f = line.split()
        if len(f) < 6 or not f[0].isdigit():
            continue
        cpu = re.match(r"[\d.]+", f[3])
        rows[int(f[0])] = {"mem": parse_top_mem(f[1]), "cmprs": parse_top_mem(f[2]),
                           "cpu": float(cpu.group(0)) if cpu else None,
                           "threads": parse_top_int(f[4]), "ports": parse_top_int(f[5])}
    return rows


# ---------------------------------------------------------------- system memory
def _sysctl(name: str) -> str:
    return _output(["/usr/sbin/sysctl", "-n", name]).strip()


def system_memory() -> dict:
    out = _output(["/usr/bin/vm_stat"])
    page = int(re.search(r"page size of (\d+)", out).group(1))
    v = {k.strip().strip('"'): int(n) for k, n in re.findall(r"^([^:\n]+):\s+(\d+)\.", out, re.M)}
    sw = _sysctl("vm.swapusage")
    used = re.search(r"used = ([\d.]+)M", sw)
    total = re.search(r"total = ([\d.]+)M", sw)
    app = (v["Anonymous pages"] - v["Pages purgeable"]) * page
    wired = v["Pages wired down"] * page
    compressed = v["Pages occupied by compressor"] * page
    return {
        "physical": int(_sysctl("hw.memsize")),
        "used": app + wired + compressed, "app": app, "wired": wired, "compressed": compressed,
        "compressed_holds": v["Pages stored in compressor"] * page,
        "cached": (v["File-backed pages"] + v["Pages purgeable"]) * page,
        "swap_used": int(float(used.group(1)) * (1 << 20)) if used else None,
        "swap_total": int(float(total.group(1)) * (1 << 20)) if total else None,
        "pressure": {"1": "normal", "2": "warning", "4": "critical"}.get(
            _sysctl("kern.memorystatus_vm_pressure_level"), "unknown"),
    }


# ---------------------------------------------------------------- attribution
def _tilde(path: str) -> str:
    """`path` with a leading home directory written as ~. Only whole path components match."""
    home = os.path.expanduser("~").rstrip("/")
    if home and (path == home or path.startswith(home + "/")):
        return "~" + path[len(home):]
    return path


def display_name(name: str, path: str, argv: List[str], env: Dict[str, str]) -> str:
    """What to call one process: interpreters by their script, Claude Code by its session."""
    if env.get("CLAUDE_CODE_SESSION_NAME"):
        return f"Claude Code: {env['CLAUDE_CODE_SESSION_NAME']}"
    if re.fullmatch(r"\d+\.\d+\.\d+", name) and "claude" in path.lower():
        return "Claude Code"
    if CFG["INTERPRETERS"].match(name) and len(argv) > 1:
        rest = argv[1:]
        for i, a in enumerate(rest):
            if a == "-m" and i + 1 < len(rest):
                return f"{name} -m {rest[i + 1]}"
            # "-mtool": stop here, or a later option's value would be taken for the script.
            if name.lower().startswith("python") and a.startswith("-m") and len(a) > 2:
                return f"{name} -m {a[2:]}"
            for who_runs, flag, shown in CFG["INLINE_CODE"]:
                if who_runs.fullmatch(name) and flag.match(a):
                    return f"{name} {shown}"
            if a and not a.startswith("-"):
                return f"{name} {os.path.basename(a)}"
    return name


def app_name_from_path(path: str) -> Optional[str]:
    """The .app a binary lives in, unless that .app is an interpreter's own wrapper.
    Python.framework ships its interpreter as Python.app, so without this every framework
    Python (the system /usr/bin/python3 included) is blamed on an app called "Python"."""
    m = re.search(r"/([^/]+)\.app/Contents/", path)
    if not m or m.group(1) in CFG["INTERPRETER_APPS"]:
        return None
    return m.group(1)


def _marker(q: dict) -> Optional[Tuple[str, str]]:
    """The strongest owner evidence ON this one process, or None."""
    env = q.get("env") or {}
    if env.get(CFG["OWNER_ENV"]):
        return env[CFG["OWNER_ENV"]], CFG["OWNER_ENV"]
    label = q.get("launchd_label") or env.get("XPC_SERVICE_NAME", "")
    if label and label != "0" and not label.startswith("application."):
        return f"launchd: {label}", "launchd label"
    if env.get("CLAUDE_CODE_SESSION_NAME"):
        return f"Claude Code: {env['CLAUDE_CODE_SESSION_NAME']}", "CLAUDE_CODE_SESSION_NAME"
    if env.get("CLAUDE_CODE_SESSION_ID"):
        return f"Claude Code session {env['CLAUDE_CODE_SESSION_ID'][:8]}", "CLAUDE_CODE_SESSION_ID"
    if env.get("CODEX_SESSION_ID"):
        return "Codex", "CODEX env"
    base = os.path.basename(q.get("path") or "")
    if base in CFG["AGENT_BINARIES"]:
        return CFG["AGENT_BINARIES"][base], "agent binary"
    return None


def owner_marker(p: dict, by_pid: Dict[int, dict], stop: int) -> Optional[Tuple[str, str]]:
    """Walk up the parent chain (self first) to the nearest process that names an owner.
    Stops at `stop` (the responsible process) and at launchd. Children inherit nothing from a
    parent that exited, so this only recovers what is still alive -- which is what we can act on."""
    q, seen = p, 0
    while q is not None and seen < CFG["MAX_ANCESTRY"]:
        m = _marker(q)
        if m:
            return m if q is p else (m[0], f"ancestor {m[1]}")
        if q["pid"] == stop or q["ppid"] <= 1:
            return None
        q, seen = by_pid.get(q["ppid"]), seen + 1
    return None


def attribute(p: dict, by_pid: Dict[int, dict], me: int) -> Tuple[str, str]:
    """(group label, the evidence). Strongest evidence first.

    macOS's responsible process is the right answer for a real app and its helpers. It is
    the wrong answer when the responsible process is a terminal or a script: everything
    started from a terminal is blamed on the terminal. Those are refined by the nearest
    owner marker up the parent chain."""
    r = p["resp"]
    rp = by_pid.get(r) if (r > 1 and r != p["pid"]) else None
    if rp is not None:
        resp_label = rp["app"] or rp["name"]
        if rp["app"] and rp["app"] not in CFG["TERMINALS"]:
            return resp_label, "responsible"
        m = owner_marker(p, by_pid, r)
        if m:
            return m[0], f"{m[1]} (under {resp_label})"
        cwd = (p.get("env") or {}).get("PWD")
        if cwd:
            return f"{resp_label}: {_tilde(cwd)}", "responsible + cwd"
        return resp_label, "responsible (weak: terminal or script)"
    if p["app"]:
        return p["app"], "bundle"
    m = owner_marker(p, by_pid, p["pid"])
    if m:
        return m
    label = p.get("launchd_label") or ""
    if label.startswith("application."):
        return label.split(".", 1)[1].rsplit(".", 1)[0], "launchd app label"
    env = p.get("env") or {}
    if env.get("__CFBundleIdentifier"):
        return env["__CFBundleIdentifier"], "launched by app"
    if p["uid"] != me or p["path"].startswith(CFG["SYSTEM_PREFIXES"]):
        return "macOS (system)", "system path or other user"
    if env.get("TERM_PROGRAM"):
        return f"terminal: {env['TERM_PROGRAM']}", "TERM_PROGRAM"
    if env.get("PWD"):
        return f"cwd: {_tilde(env['PWD'])}", "working dir"
    return "UNATTRIBUTED", "none"


def ps_rows() -> Dict[int, dict]:
    """pid -> ppid, uid, status, start, comm for EVERY process. libproc refuses
    PROC_PIDTBSDINFO on other users' processes, and a list that silently drops them is
    misleading. ps reads them through sysctl, which is not restricted."""
    out = _output(["/bin/ps", "-axo", "pid=,ppid=,uid=,stat=,lstart=,comm="])
    rows: Dict[int, dict] = {}
    for line in out.splitlines():
        f = line.split(None, 9)
        if len(f) < 10 or not f[0].isdigit():
            continue
        try:
            start = int(time.mktime(time.strptime(" ".join(f[4:9]), "%a %b %d %H:%M:%S %Y")))
        except ValueError:
            continue
        rows[int(f[0])] = {"ppid": int(f[1]), "uid": int(f[2]), "zombie": f[3].startswith("Z"),
                           "start": start, "comm": f[9].strip()}
    return rows


def launchd_labels() -> Dict[int, str]:
    out = _output(["/bin/launchctl", "list"])
    labels: Dict[int, str] = {}
    for line in out.splitlines()[1:]:
        f = line.split("\t")
        if len(f) == 3 and f[0].isdigit():
            labels[int(f[0])] = f[2]
    return labels


# ---------------------------------------------------------------- sample
def sample(interval: float) -> dict:
    t0 = time.time()
    me = os.getuid()
    first = {p: (time.monotonic(), rusage(p)) for p in all_pids()}
    top = read_top(2, interval)           # blocks about interval; the second sample is the window
    dt = max(0.001, time.time() - t0)
    labels = launchd_labels()
    users: Dict[int, str] = {}
    procs: Dict[int, dict] = {}
    ps = ps_rows()
    for pid in sorted(set(all_pids()) | set(ps)):
        bi, pr = bsd_info(pid), ps.get(pid)
        if bi is not None:
            ppid, uid, start, zombie = bi.ppid, bi.uid, bi.start_tvsec, bi.status == 5
            name = (bi.name or bi.comm).decode(errors="replace")
        elif pr is not None:
            ppid, uid, start, zombie = pr["ppid"], pr["uid"], pr["start"], pr["zombie"]
            name = os.path.basename(pr["comm"])
        else:
            continue  # exited between the two listings
        path = pid_path(pid) or (pr["comm"] if pr else "")
        name = name or os.path.basename(path)
        argv, env = procargs(pid) if uid == me else ([], {})
        ru, tp = rusage(pid), top.get(pid, {})
        then, ru0 = first.get(pid, (t0, None))
        span = max(0.001, time.monotonic() - then)    # this pid's own two readings
        if uid not in users:
            try:
                users[uid] = pwd.getpwuid(uid).pw_name
            except KeyError:
                users[uid] = str(uid)
        mem = ru[0] if ru else tp.get("mem")
        both = ru is not None and ru0 is not None
        procs[pid] = {
            "pid": pid, "ppid": ppid, "uid": uid, "user": users[uid],
            "name": display_name(name, path, argv, env), "path": path,
            "app": app_name_from_path(path), "start": start,
            "age_s": int(time.time() - start), "resp": responsible(pid),
            "mem": mem if (mem is not None and mem > 0) else None,
            "cmprs": tp["cmprs"] if tp.get("cmprs", -1) >= 0 else None,
            "cpu": round((ru[1] - ru0[1]) / 1e9 / span * 100, 1) if both else tp.get("cpu"),
            "threads": tp.get("threads"), "ports": tp.get("ports"),
            "disk_r_bps": int((ru[2] - ru0[2]) / span) if both else None,
            "disk_w_bps": int((ru[3] - ru0[3]) / span) if both else None,
            "disk_r_total": ru[2] if ru else None, "disk_w_total": ru[3] if ru else None,
            "readable": ru is not None, "env": env, "launchd_label": labels.get(pid, ""),
            "zombie": zombie, "argv": argv,
        }
    for p in procs.values():
        p["group"], p["via"] = attribute(p, procs, me)
    return build(procs, system_memory(), dt)


def zombie_parents(procs: Dict[int, dict]) -> List[dict]:
    """A zombie is already dead and cannot be signalled; only its parent is actionable."""
    held = Counter(p["ppid"] for p in procs.values() if p.get("zombie"))
    return [{"pid": pid, "name": procs[pid]["name"] if pid in procs else "?", "count": n}
            for pid, n in held.most_common()]


def build(procs: Dict[int, dict], memory: dict, dt: float) -> dict:
    def empty() -> dict:
        return {"mem": None, "cmprs": None, "cpu": None, "disk_r_bps": None, "disk_w_bps": None,
                "count": 0, "pids": []}

    groups: Dict[str, dict] = defaultdict(empty)
    for p in procs.values():
        g = groups[p["group"]]
        g["count"] += 1
        g["pids"].append(p["pid"])
        for k in ("mem", "cmprs", "cpu", "disk_r_bps", "disk_w_bps"):
            if p.get(k) is not None:    # a total nobody could read stays None, not 0
                g[k] = (g[k] or 0) + p[k]
    ncpu = os.cpu_count() or 1
    out_groups = []
    for label, g in groups.items():
        mem, cpu = g["mem"], g["cpu"]
        g.update(label=label, cpu=None if cpu is None else round(cpu, 1),
                 ram_share=None if mem is None else round(mem / memory["physical"] * 100, 1),
                 cpu_share=None if cpu is None else round(cpu / (ncpu * 100) * 100, 1))
        out_groups.append(g)
    out_groups.sort(key=lambda g: -(g["mem"] or 0))
    for p in procs.values():
        # Keep only the two values `who` reports; the rest of env and argv never leaves.
        env = p.pop("env", None) or {}
        p.pop("argv", None)
        p["owner"] = env.get(CFG["OWNER_ENV"])
        p["session"] = next((f"{k}={env[k]}" for k in CFG["SESSION_KEYS"] if env.get(k)), None)
    return {
        "ts": int(time.time()), "window_s": round(dt, 2), "cores": ncpu, "memory": memory,
        "groups": out_groups, "procs": sorted(procs.values(), key=lambda p: -(p["mem"] or 0)),
        "unattributed": sum(1 for p in procs.values() if p["group"] == "UNATTRIBUTED"),
        "unreadable": sum(1 for p in procs.values() if not p["readable"]),
        "zombie_parents": zombie_parents(procs),
        "via": dict(Counter(p["via"] for p in procs.values()).most_common()),
    }


# ---------------------------------------------------------------- printing
def _printable(text: str) -> str:
    """Names, paths and REAPER_AF_OWNER values are other programs' text. Control characters
    in them must not reach the terminal, where they can rewrite what is on screen."""
    return re.sub(r"[\x00-\x1f\x7f-\x9f]", "?", text)


# ---------------------------------------------------------------- kill
# ASCII digits only, and few enough to fit the C int that libproc takes.
PID_ARG = r"[0-9]{1,9}"


def kill(specs: List[str], sig: str) -> int:
    signum = {"TERM": signal.SIGTERM, "KILL": signal.SIGKILL}[sig]
    rc = 0
    for spec in specs:
        pid_s, _, start_s = spec.partition(":")
        pid, start = int(pid_s), int(start_s or -1)
        if pid in (0, 1, os.getpid(), os.getppid()):
            print(f"[REFUSED] {pid}: protected")
            rc = 1
            continue
        bi = bsd_info(pid)
        if bi is None:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                print(f"[SKIP] {pid}: already gone")
                continue
            except PermissionError:
                pass
            print(f"[REFUSED] {pid}: cannot read its start time, so cannot prove it is the same process")
            rc = 1
            continue
        name = _printable((bi.name or bi.comm).decode(errors="replace"))
        if name in CFG["PROTECTED_NAMES"]:
            print(f"[REFUSED] {pid} {name}: protected")
            rc = 1
            continue
        if bi.start_tvsec != start:
            print(f"[REFUSED] {pid} {name}: started {bi.start_tvsec}, expected {start}; pid was recycled")
            rc = 1
            continue
        try:
            os.kill(pid, signum)
            print(f"[OK] SIG{sig} -> {pid} {name}")
        except OSError as e:
            print(f"[ERROR] {pid} {name}: {e.strerror}")
            rc = 1
    return rc


# ---------------------------------------------------------------- bench (against top)
def bench() -> int:
    before = set(ps_rows())
    s = sample(CFG["INTERVAL_S"])
    top = read_top(1, 1)
    ps = set(ps_rows())
    ours = {p["pid"]: p for p in s["procs"]}
    missing = sorted((before & ps) - set(ours))  # alive throughout, so it should be listed
    compared = off = 0
    worst: List[Tuple[float, int, str, int, int]] = []
    for pid, p in ours.items():
        t = top.get(pid, {}).get("mem", -1)
        if p["mem"] is None or t < (8 << 20):
            continue
        compared += 1
        ratio = abs(p["mem"] - t) / t
        if ratio > 0.10:
            off += 1
            worst.append((ratio, pid, p["name"], p["mem"] >> 20, t >> 20))
    print(f"processes: ps={len(ps)} ours={len(ours)} missing_from_ours={len(missing)} {missing[:10]}")
    print(f"memory vs top (= Activity Monitor's Memory), procs >= 8 MB: compared={compared} "
          f"off_by_more_than_10%={off}")
    for ratio, pid, name, ours_mb, top_mb in sorted(worst, reverse=True)[:8]:
        print(f"  {pid:>6} {_printable(name)[:40]:40} ours={ours_mb} MB top={top_mb} MB ({ratio:.0%})")
    print(f"unreadable (other users: footprint from top, no disk rate) = {s['unreadable']}")
    print(f"attribution: {s['via']}")
    print(f"UNATTRIBUTED = {s['unattributed']}")
    for p in [p for p in s["procs"] if p["group"] == "UNATTRIBUTED"][:25]:
        print(f"  {p['pid']:>6} {(p['mem'] or 0) >> 20:>5} MB  ppid={p['ppid']:<6} "
              f"{_printable(p['name'])[:40]:40} {_printable(p['path'])[:70]}")
    return 0 if (not missing and off == 0) else 1


# ---------------------------------------------------------------- table
def fmt_bytes(n: Optional[int]) -> str:
    if n is None:
        return "--"
    return f"{n / (1 << 30):.2f} GB" if n >= 1 << 30 else f"{n >> 20} MB"


def table(interval: float) -> int:
    s = sample(interval)
    m = s["memory"]
    print(f"memory: used {fmt_bytes(m['used'])} of {fmt_bytes(m['physical'])} (app {fmt_bytes(m['app'])}, "
          f"wired {fmt_bytes(m['wired'])}, compressed {fmt_bytes(m['compressed'])}), cached "
          f"{fmt_bytes(m['cached'])}, swap {fmt_bytes(m['swap_used'])}, pressure {m['pressure']}")
    print(f"{'GROUP':42} {'MEM':>9} {'RAM%':>5} {'CPU%':>6} {'DISK R/W KB/s':>15} {'N':>4}")
    for g in s["groups"][:30]:
        _row(g["label"], g)
    for z in s["zombie_parents"]:
        print(f"zombies: {z['count']} held by parent {z['pid']} {_printable(z['name'])}")
    print(f"unattributed={s['unattributed']} unreadable={s['unreadable']} window={s['window_s']}s")
    return 0


def _row(label: str, g: dict) -> None:
    share, cpu = ("--" if g[k] is None else g[k] for k in ("ram_share", "cpu"))
    disk_r, disk_w = ("--" if g[k] is None else g[k] >> 10 for k in ("disk_r_bps", "disk_w_bps"))
    print(f"{_printable(label)[:42]:42} {fmt_bytes(g['mem']):>9} {share:>5} {cpu:>6} "
          f"{disk_r:>7}/{disk_w:<7} {g['count']:>4}")


# ---------------------------------------------------------------- selftest
def selftest() -> int:
    """Pure rules against made-up processes, plus two read-only live checks. Sends no signal."""
    checks: List[Tuple[str, bool]] = []

    def ck(desc: str, cond: bool) -> None:
        checks.append((desc, cond))

    def proc(pid: int, **kw) -> dict:
        base = {"pid": pid, "ppid": 1, "uid": 501, "user": "example", "name": f"p{pid}", "path": "/x/bin",
                "app": None, "resp": pid, "env": {}, "launchd_label": "", "mem": 1 << 20,
                "cmprs": 0, "cpu": 0.0, "disk_r_bps": 0, "disk_w_bps": 0, "readable": True,
                "start": 1000, "argv": [], "zombie": False, "group": "x", "via": "x"}
        base.update(kw)
        return base

    def attributed(*rows: dict) -> Dict[int, dict]:
        tree = {q["pid"]: q for q in rows}
        for q in tree.values():
            q["group"], q["via"] = attribute(q, tree, 501)
        return tree

    app = proc(10, app="Sample Editor", path="/Applications/Sample Editor.app/Contents/MacOS/editor")
    child = proc(11, resp=10, name="python3 worker.py")
    owned = proc(12, env={"REAPER_AF_OWNER": "example-service"})
    lost = proc(14)
    sysd = proc(15, uid=0, path="/usr/libexec/foo")
    job = proc(16, launchd_label="com.example.nightly")
    procs = attributed(app, child, owned, lost, sysd, job)
    ck("a reparented child is grouped under its responsible app",
       child["group"] == "Sample Editor" and child["via"] == "responsible")
    ck("a process with REAPER_AF_OWNER set is filed under that name", owned["group"] == "example-service")
    ck("a launchd job is named by its label", job["group"] == "launchd: com.example.nightly")
    ck("a process with no evidence is UNATTRIBUTED", lost["group"] == "UNATTRIBUTED")
    ck("a system daemon under /usr/libexec is filed as macOS", sysd["group"] == "macOS (system)")
    ck("a Claude Code binary named by its version is labelled Claude Code",
       display_name("1.2.3", "/x/claude/versions/1.2.3", [], {}) == "Claude Code")
    ck("an interpreter is named after its script",
       display_name("python3", "/x", ["python3", "-u", "/a/b/worker.py"], {}) == "python3 worker.py")
    ck("an attached -m module is named, not a later option's value",
       display_name("python3", "/x", ["python3", "-mtool", "--token", "made-up-secret"], {}) == "python3 -m tool")
    ck("inline shell and script code never becomes part of a name",
       [display_name(n, "/x", [n, f, "made-up-secret"], {}) for n, f in
        (("zsh", "-lc"), ("python3", "-Bc"), ("node", "-e"), ("perl", "-pe"))]
       == ["zsh -c", "python3 -c", "node -e", "perl -e"])

    term = proc(30, app="Terminal", path="/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal")
    cc = proc(31, resp=30, ppid=30, env={"CLAUDE_CODE_SESSION_ID": "00000000-example"})
    tool = proc(32, resp=30, ppid=31, name="npm exec example-server")
    shell = proc(33, resp=30, ppid=30, name="zsh")
    attributed(term, cc, tool, shell)
    ck("a tool started by an agent session in a terminal is not blamed on the terminal",
       tool["group"] == "Claude Code session 00000000")
    ck("a bare shell with no evidence stays under its terminal", shell["group"] == "Terminal")

    framework = ("/Library/Developer/CommandLineTools/Library/Frameworks/Python3.framework/Versions/3.9/"
                 "Resources/Python.app/Contents/MacOS/Python")
    ck("a framework Python is not blamed on an app called Python", app_name_from_path(framework) is None)

    home = os.path.expanduser("~").rstrip("/")
    ck("only a whole home directory is shortened to ~",
       (_tilde(home + "/work"), _tilde(home + "-other/work")) == ("~/work", home + "-other/work"))
    ck("control characters in a name are not printed", _printable("a\x1b[2Jb\n\x9b") == "a?[2Jb??")

    parent = proc(40, name="leaky-parent")
    z1, z2 = proc(41, ppid=40, zombie=True), proc(42, ppid=40, zombie=True)
    ck("zombies are counted against their parent",
       zombie_parents({q["pid"]: q for q in (parent, z1, z2)}) == [{"pid": 40, "name": "leaky-parent", "count": 2}])
    ck("a machine with no zombies lists no parents", zombie_parents({40: parent}) == [])

    out = build(procs, {"physical": 16 << 30}, 1.0)
    g = {x["label"]: x for x in out["groups"]}
    ck("group members are summed into one group",
       g["Sample Editor"]["count"] == 2 and g["Sample Editor"]["mem"] == 2 << 20)
    ck("the unattributed count is reported", out["unattributed"] == 1)
    ck("argv and environment never reach the output",
       not any("env" in p or "argv" in p for p in out["procs"]))
    by_pid = {p["pid"]: p for p in out["procs"]}
    ck("who reports the owner after env has been stripped",
       who_row(by_pid[12], by_pid)["owner"] == "example-service")
    agent = attributed(proc(50, env={"CODEX_SESSION_ID": "example-session"}), proc(51, ppid=50))
    built = {p["pid"]: p for p in build(agent, {"physical": 16 << 30}, 1.0)["procs"]}
    ck("who reports the parent's agent session after env has been stripped",
       who_row(built[51], built)["session"] == "CODEX_SESSION_ID=example-session")
    ck("top's MEM cell 30G is 30 GiB", parse_top_mem("30G") == 30 << 30)
    ck("an unparseable MEM cell reads as -1, not 0", parse_top_mem("--") == -1)
    def refused_as_protected(pid: int) -> bool:
        said = io.StringIO()   # the reason matters: a wrong start time is refused too
        with contextlib.redirect_stdout(said):
            rc = kill([f"{pid}:0"], "TERM")
        return rc == 1 and said.getvalue() == f"[REFUSED] {pid}: protected\n"

    ck("our own parent is refused as protected", refused_as_protected(os.getppid()))
    ck("pid 1 is refused as protected", refused_as_protected(1))
    dark = build(attributed(proc(60, mem=None, cpu=None, disk_r_bps=None, disk_w_bps=None)),
                 {"physical": 16 << 30}, 1.0)["groups"][0]
    ck("a group nobody could read has no totals rather than zeros",
       all(dark[k] is None for k in ("mem", "cpu", "disk_r_bps", "disk_w_bps", "ram_share")))
    sm = system_memory()
    ck("used equals app + wired + compressed", sm["used"] == sm["app"] + sm["wired"] + sm["compressed"])
    ck("the responsibility API is available", _resp is not None)
    ck("our own footprint is readable", rusage(os.getpid()) is not None)
    fails = 0
    for d, ok in checks:
        print(f"{'[PASS]' if ok else '[FAIL]'} {d}")
        fails += not ok
    print(f"{len(checks) - fails}/{len(checks)} passed")
    return 1 if fails else 0


# ---------------------------------------------------------------- who
PROC_PIDLISTFDS, PROC_PIDFDVNODEPATHINFO, PROX_FDTYPE_VNODE = 1, 2, 1
_FDINFO_SIZE, _VNODE_FDINFO_SIZE, _VNODE_PATH_OFF = 8, 1200, 176


def pid_open_paths(pid: int) -> Optional[List[str]]:
    """Paths of the pid's open vnode fds, or None when its fd table cannot be read."""
    n = _lp.proc_pidinfo(pid, PROC_PIDLISTFDS, 0, None, 0)
    if n <= 0:
        return None
    buf = ctypes.create_string_buffer(n + 64 * _FDINFO_SIZE)
    n = _lp.proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buf, len(buf))
    if n <= 0:
        return None
    out, raw, vbuf = [], buf.raw, ctypes.create_string_buffer(_VNODE_FDINFO_SIZE)
    for off in range(0, n, _FDINFO_SIZE):
        fd = int.from_bytes(raw[off:off + 4], "little", signed=True)
        if int.from_bytes(raw[off + 4:off + 8], "little") != PROX_FDTYPE_VNODE:
            continue
        if _lp.proc_pidfdinfo(pid, fd, PROC_PIDFDVNODEPATHINFO, vbuf, _VNODE_FDINFO_SIZE) == _VNODE_FDINFO_SIZE:
            path = vbuf.raw[_VNODE_PATH_OFF:_VNODE_PATH_OFF + 1024].split(b"\0", 1)[0].decode(errors="replace")
            if path:
                out.append(path)
    return out


def _session_of(p: dict, by_pid: Dict[int, dict]) -> Optional[str]:
    """Nearest Claude Code / Codex session name or id up the parent chain (own-user env only)."""
    q, seen = p, 0
    while q and seen < CFG["MAX_ANCESTRY"]:
        if q.get("session"):
            return q["session"]
        q, seen = by_pid.get(q["ppid"]), seen + 1
    return None


def who_row(p: dict, by_pid: Dict[int, dict]) -> dict:
    resp = by_pid.get(p["resp"])
    chain, q = [], by_pid.get(p["ppid"])
    while q and len(chain) < CFG["MAX_ANCESTRY"] and q["pid"] > 1:
        chain.append({"pid": q["pid"], "name": q["name"]})
        q = by_pid.get(q["ppid"])
    return {"pid": p["pid"], "start": p["start"], "name": p["name"], "mem": p["mem"],
            "group": p["group"], "via": p["via"],
            "owner": p.get("owner"),
            "responsible": {"pid": p["resp"], "name": resp["name"] if resp else None},
            "session": _session_of(p, by_pid) or _session_of(resp or p, by_pid), "chain": chain}


def inside_test(root: str) -> Callable[[str], bool]:
    """Is a path the directory `root` or below it? Compared by device and inode, because the
    default filesystem ignores case: a string prefix would call a busy directory idle."""
    st = os.stat(root)
    target = (st.st_dev, st.st_ino)

    @functools.lru_cache(maxsize=None)
    def inside(path: str) -> bool:
        if not path:
            return False
        try:
            here = os.stat(path)
            if (here.st_dev, here.st_ino) == target:
                return True
        except OSError:
            pass                        # deleted but still open: judge it by its parents
        parent = os.path.dirname(path)
        return parent != path and inside(parent)

    return inside


def who(args: List[str]) -> int:
    """`who PID...` or `who --path DIR`. Prints one JSON object."""
    d = sample(0.2)
    by_pid = {p["pid"]: p for p in d["procs"]}
    if args[:1] == ["--path"] and len(args) == 2:
        root = os.path.realpath(os.path.expanduser(args[1]))
        if not os.path.isdir(root):
            print(json.dumps({"path": root, "error": "not a directory"}))
            return 2
        inside = inside_test(root)
        me, holders, unreadable = os.getuid(), [], []
        for pid, p in by_pid.items():
            if p["uid"] != me or pid == os.getpid() or p["zombie"]:
                continue        # a zombie has no open files, so it cannot be holding anything
            files = pid_open_paths(pid)
            if files is None:
                info = bsd_info(pid)
                if pid in all_pids() and not (info and info.status == 5):   # alive and not a zombie
                    unreadable.append(pid)
                continue
            why = [f for f in files if inside(f)][:3]
            cwd = pid_cwd(pid)
            if inside(cwd):
                why.append(f"cwd {cwd}")
            if inside(p["path"]):
                why.append(f"binary {p['path']}")
            if why:
                holders.append({**who_row(p, by_pid), "because": why})
        out = {"path": root, "holders": holders, "unreadable_pids": unreadable,
               "status": "UNKNOWN" if unreadable else ("busy" if holders else "idle")}
        print(json.dumps(out))
        return 3 if unreadable else (1 if holders else 0)
    pids = [int(a) for a in args if re.fullmatch(PID_ARG, a)]
    if not pids or len(pids) != len(args):
        print("[ERROR] who needs PIDs or --path DIR", file=sys.stderr)
        return 2
    rows = {str(pid): (who_row(by_pid[pid], by_pid) if pid in by_pid else {"pid": pid, "error": "not running"})
            for pid in pids}
    print(json.dumps(rows))
    return 0 if all(pid in by_pid for pid in pids) else 3


def main(argv: List[str]) -> int:
    cmd = argv[1] if len(argv) > 1 else "table"
    interval = CFG["INTERVAL_S"]
    if "--interval" in argv:
        try:
            interval = float(argv[argv.index("--interval") + 1])
        except (IndexError, ValueError):
            print("[ERROR] --interval needs a number of seconds", file=sys.stderr)
            return 2
    if cmd == "sample":
        print(json.dumps(sample(interval)))
        return 0
    if cmd == "table":
        return table(interval)
    if cmd == "bench":
        return bench()
    if cmd == "kill":
        specs, sig = argv[2:], "TERM"
        if "--signal" in specs:
            i = specs.index("--signal")
            sig = "".join(specs[i + 1:i + 2])
            specs = specs[:i] + specs[i + 2:]
        # One bad argument refuses the lot, so nothing is skipped without saying so.
        if sig not in ("TERM", "KILL") or not specs or not all(re.fullmatch(PID_ARG + r":[0-9]+", a) for a in specs):
            print("[ERROR] kill needs PID:START pairs (START comes from `sample`) and --signal TERM or KILL",
                  file=sys.stderr)
            return 2
        return kill(specs, sig)
    if cmd == "selftest":
        return selftest()
    if cmd == "who":
        return who(argv[2:])
    print(__doc__)
    return 0 if cmd in ("help", "-h", "--help") else 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
