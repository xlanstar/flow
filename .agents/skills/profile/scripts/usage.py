#!/usr/bin/env python3
"""CPU, GPU, and memory of a running app, the processes it is responsible for, and WindowServer (see ../SKILL.md).

  usage.py watch   [--process NAME|PID] [--include NAME]...         live CPU/GPU/memory table, Ctrl-C to quit
  usage.py record  [--process NAME|PID] [--include NAME]... [--seconds N] [--warmup N] [--output PATH] [--json]
  usage.py summary [RUN [RUN2]] [--start S] [--end S] [--json]      summarize a run, or compare two

--process defaults to Flow, --include to WindowServer. Helpers are the processes macOS holds the app responsible
for, such as its VTDecoderXPCService, found on every sample. `record` attaches to the running app, saves one JSON
line per sample to tmp/usage/<app>-<time>.jsonl (linked as tmp/usage/latest.jsonl), and prints the summary.
RUN defaults to tmp/usage/latest.jsonl.

Sources, all without root: `top` (CPU %, footprint, instructions, cycles, threads; the only way to read
WindowServer), proc_pid_rusage for same-user processes (P-core share, energy, peak footprint, wakeups), the
IORegistry (per-process GPU time as in Activity Monitor, GPU utilization), and Flow's MCP `statistics` and
`status` when "mcp.enabled" is true in ~/.config/flow/settings.json (frame rates, drops, GPU time per frame).
The sampler's own `top` costs about 8% of one core, outside the measured processes.
"""

import argparse
import ctypes
import datetime
import json
import math
import os
import plistlib
import pty
import re
import select
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[4]
RUNS = ROOT / "tmp" / "usage"
SETTINGS = Path.home() / ".config" / "flow" / "settings.json"
TOP_STATS = "pid,cpu,mem,cmprs,th,instrs,cycles,csw,faults"

# (key, label, kind): kind "count" sums per-sample counts; others are per-sample values.
PROCESS_METRICS = [
    ("cpu", "CPU % (of one core)", "value"),
    ("pcore", "P-core share of CPU %", "value"),
    ("gpu", "GPU % (busy time)", "value"),
    ("mem", "memory MB (footprint)", "value"),
    ("mem_peak", "peak memory MB (lifetime)", "value"),
    ("cmprs", "compressed MB", "value"),
    ("threads", "threads", "value"),
    ("instructions", "instructions G/s", "value"),
    ("cycles", "cycles G/s", "value"),
    ("ipc", "IPC", "value"),
    ("energy", "energy mW", "value"),
    ("wakeups", "idle wakeups /s", "value"),
    ("csw", "context switches /s", "value"),
    ("faults", "page faults /s", "value"),
]
TOTAL_METRICS = [("cpu", "CPU %", "value"), ("gpu", "GPU %", "value"), ("mem", "memory MB", "value")]
SYSTEM_METRICS = [
    ("cpu_user", "CPU user % (all cores)", "value"),
    ("cpu_sys", "CPU sys % (all cores)", "value"),
    ("gpu_device", "GPU device utilization %", "value"),
    ("gpu_renderer", "GPU renderer utilization %", "value"),
    ("gpu_tiler", "GPU tiler utilization %", "value"),
    ("gpu_mem", "GPU in-use system memory MB", "value"),
    ("mem_used", "memory used GB", "value"),
    ("mem_compressor", "compressor GB", "value"),
    ("swap", "swap used MB", "value"),
    ("pressure", "memory pressure level", "value"),
    ("thermal", "thermal state", "value"),
]
APP_METRICS = [
    ("presented", "presented fps", "value"),
    ("rendered", "rendered fps", "value"),
    ("gpu_frame_ms", "GPU ms per frame", "value"),
    ("latency_ms", "presentation latency ms", "value"),
    ("passes", "display passes", "value"),
    ("surfaces", "decoded surfaces", "value"),
    ("surface_mb", "decoded surface MB", "value"),
    ("dropped", "dropped frames", "count"),
    ("hidden", "hidden frames (vsync stopped)", "count"),
    ("late", "late frames", "count"),
    ("overflowed", "overflowed frames", "count"),
    ("skipped", "skipped frames (display)", "count"),
    ("redrawn", "redrawn frames", "count"),
    ("underruns", "audio underruns", "count"),
    ("gpu_errors", "GPU errors", "count"),
]

# MARK: - Darwin

libc = ctypes.CDLL(None, use_errno=True)
for name, args in {
    "proc_listallpids": [ctypes.c_void_p, ctypes.c_int],
    "proc_name": [ctypes.c_int, ctypes.c_char_p, ctypes.c_uint32],
    "proc_pidpath": [ctypes.c_int, ctypes.c_char_p, ctypes.c_uint32],
    "proc_pid_rusage": [ctypes.c_int, ctypes.c_int, ctypes.c_void_p],
    "responsibility_get_pid_responsible_for_pid": [ctypes.c_int],
    "sysctlbyname": [ctypes.c_char_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_size_t],
}.items():
    getattr(libc, name).argtypes = args

RUSAGE_FIELDS = (
    "user_time system_time pkg_idle_wkups interrupt_wkups pageins wired_size resident_size phys_footprint "
    "proc_start_abstime proc_exit_abstime child_user_time child_system_time child_pkg_idle_wkups "
    "child_interrupt_wkups child_pageins child_elapsed_abstime diskio_bytesread diskio_byteswritten "
    "cpu_time_qos_default cpu_time_qos_maintenance cpu_time_qos_background cpu_time_qos_utility "
    "cpu_time_qos_legacy cpu_time_qos_user_initiated cpu_time_qos_user_interactive billed_system_time "
    "serviced_system_time logical_writes lifetime_max_phys_footprint instructions cycles billed_energy "
    "serviced_energy interval_max_phys_footprint runnable_time flags user_ptime system_ptime pinstructions "
    "pcycles energy_nj penergy_nj"
).split()


class RUsageInfo(ctypes.Structure):
    # rusage_info_v6; the tail covers fields after ri_penergy_nj.
    _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [(n, ctypes.c_uint64) for n in RUSAGE_FIELDS] + [("tail", ctypes.c_uint64 * 24)]


class Timebase(ctypes.Structure):
    _fields_ = [("numer", ctypes.c_uint32), ("denom", ctypes.c_uint32)]


class SwapUsage(ctypes.Structure):
    _fields_ = [("total", ctypes.c_uint64), ("avail", ctypes.c_uint64), ("used", ctypes.c_uint64),
                ("pagesize", ctypes.c_uint32), ("encrypted", ctypes.c_bool)]


_timebase = Timebase()
libc.mach_timebase_info(ctypes.byref(_timebase))
TICK_NS = _timebase.numer / _timebase.denom


def all_pids():
    count = libc.proc_listallpids(None, 0)
    buffer = (ctypes.c_int * (count + 128))()
    count = libc.proc_listallpids(buffer, ctypes.sizeof(buffer))
    return [pid for pid in buffer[: max(count, 0)] if pid > 0]


def process_name(pid):
    """Executable name; proc_name truncates to 32 bytes and fails for other users' processes."""
    path = process_path(pid)
    if path:
        return os.path.basename(path)
    buffer = ctypes.create_string_buffer(256)
    length = libc.proc_name(pid, buffer, 256)
    return buffer.raw[:length].decode(errors="replace") if length > 0 else None


def process_path(pid):
    buffer = ctypes.create_string_buffer(4096)
    length = libc.proc_pidpath(pid, buffer, 4096)
    return buffer.raw[:length].decode(errors="replace") if length > 0 else None


def rusage(pid):
    """proc_pid_rusage(RUSAGE_INFO_V6), or None for other users' processes (WindowServer)."""
    info = RUsageInfo()
    if libc.proc_pid_rusage(pid, 6, ctypes.byref(info)) != 0:
        return None
    return {name: getattr(info, name) for name in RUSAGE_FIELDS}


def sysctl_int(name):
    value, size = ctypes.c_int64(0), ctypes.c_size_t(8)
    if libc.sysctlbyname(name.encode(), ctypes.byref(value), ctypes.byref(size), None, 0) != 0:
        return None
    return value.value


def swap_used_mb():
    usage, size = SwapUsage(), ctypes.c_size_t(ctypes.sizeof(SwapUsage))
    if libc.sysctlbyname(b"vm.swapusage", ctypes.byref(usage), ctypes.byref(size), None, 0) != 0:
        return None
    return usage.used / 2**20


class ProcessInfo:
    """NSProcessInfo's thermalState and isLowPowerModeEnabled through the Objective-C runtime."""

    def __init__(self):
        try:
            objc = ctypes.CDLL("/usr/lib/libobjc.A.dylib")
            ctypes.CDLL("/System/Library/Frameworks/Foundation.framework/Foundation")
            objc.objc_getClass.restype = objc.sel_registerName.restype = ctypes.c_void_p
            objc.objc_getClass.argtypes = objc.sel_registerName.argtypes = [ctypes.c_char_p]
            self._send = ctypes.CFUNCTYPE(ctypes.c_long, ctypes.c_void_p, ctypes.c_void_p)(
                ctypes.cast(objc.objc_msgSend, ctypes.c_void_p).value)
            self._sel = objc.sel_registerName
            self._info = self._send(objc.objc_getClass(b"NSProcessInfo"), self._sel(b"processInfo"))
        except OSError:
            self._info = None

    def thermal_state(self):
        return self._send(self._info, self._sel(b"thermalState")) if self._info else None

    def low_power(self):
        return bool(self._send(self._info, self._sel(b"isLowPowerModeEnabled")) & 0xFF) if self._info else None


# MARK: - Sources


def read_gpu():
    """(per-pid accumulated GPU ns, PerformanceStatistics) from the IORegistry; no root needed."""
    out = subprocess.run(["ioreg", "-a", "-r", "-c", "IOAccelerator", "-l", "-d", "2"], capture_output=True).stdout
    times, performance = {}, {}
    try:
        accelerators = plistlib.loads(out) if out else []
    except Exception:
        return times, performance
    for accelerator in accelerators:
        performance = accelerator.get("PerformanceStatistics", performance)
        for client in accelerator.get("IORegistryEntryChildren", []):
            match = re.match(r"pid (\d+),", client.get("IOUserClientCreator", ""))
            if not match:
                continue
            pid = int(match.group(1))
            times[pid] = times.get(pid, 0) + sum(u.get("accumulatedGPUTime", 0) for u in client.get("AppUsage", []))
    return times, performance


class Top:
    """`top -l 0` on a pty (pipes are block-buffered), one parsed block per interval."""

    def __init__(self, pids, interval):
        self.pids = pids
        master, slave = pty.openpty()
        args = ["top", "-l", "0", "-s", str(interval), "-stats", TOP_STATS]
        for pid in pids:
            args += ["-pid", str(pid)]
        self.process = subprocess.Popen(args, stdin=subprocess.DEVNULL, stdout=slave, stderr=subprocess.DEVNULL)
        os.close(slave)
        self.fd, self.buffer, self.pending = master, b"", []

    def close(self):
        self.process.kill()
        self.process.wait()
        os.close(self.fd)

    def _line(self, deadline):
        if self.pending:
            return self.pending.pop()
        while b"\n" not in self.buffer:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([self.fd], [], [], remaining)[0]:
                return None
            try:
                chunk = os.read(self.fd, 65536)
            except OSError:
                return None
            if not chunk:
                return None
            self.buffer += chunk
        line, self.buffer = self.buffer.split(b"\n", 1)
        return line.decode(errors="replace").rstrip("\r")

    def block(self, timeout):
        """{"header": {...}, "rows": {pid: {...}}}, or None on timeout."""
        deadline = time.monotonic() + timeout
        header, rows, in_rows = {}, {}, False
        while True:
            line = self._line(deadline)
            if line is None:
                return {"header": header, "rows": rows} if in_rows else None
            if line.startswith("Processes:") and in_rows:
                self.pending.append(line)
                return {"header": header, "rows": rows}
            if line.startswith("CPU usage:"):
                values = re.findall(r"([\d.]+)% (user|sys|idle)", line)
                header.update({f"cpu_{kind}": float(value) for value, kind in values})
            elif line.startswith("PhysMem:"):
                used = re.search(r"([\d.]+[BKMGT]) used", line)
                compressor = re.search(r"([\d.]+[BKMGT]) compressor", line)
                header["mem_used"] = size_bytes(used.group(1)) / 2**30 if used else None
                header["mem_compressor"] = size_bytes(compressor.group(1)) / 2**30 if compressor else None
            elif line.startswith("PID"):
                in_rows = True
            elif in_rows and line.strip():
                fields = line.split()
                if len(fields) >= 9 and fields[0].isdigit():
                    rows[int(fields[0])] = {
                        "cpu": number(fields[1]), "mem": size_bytes(fields[2]), "cmprs": size_bytes(fields[3]),
                        "threads": number(fields[4].split("/")[0]), "instructions": number(fields[5]),
                        "cycles": number(fields[6]), "csw": number(fields[7]), "faults": number(fields[8]),
                    }
                if len(rows) >= len(self.pids):
                    return {"header": header, "rows": rows}


def number(text):
    try:
        return float(text.rstrip("+-*"))
    except ValueError:
        return None


def size_bytes(text):
    match = re.match(r"([\d.]+)([BKMGT]?)", text)
    if not match:
        return None
    return float(match.group(1)) * 1024 ** "BKMGT".index(match.group(2) or "B")


def mcp_port():
    try:
        text = SETTINGS.read_text()
    except OSError:
        return 17996
    match = re.search(r'"mcp\.port"\s*:\s*(\d+)', text)
    return int(match.group(1)) if match else 17996


_opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def mcp_call(port, tool):
    """Result of an MCP tool of Flow, or None when the server is off."""
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": tool}}).encode()
    request = urllib.request.Request(f"http://127.0.0.1:{port}/mcp", body, {
        "Content-Type": "application/json", "Accept": "application/json, text/event-stream"})
    try:
        with _opener.open(request, timeout=0.5) as response:
            text = response.read().decode()
    except Exception:
        return None
    data = [line[5:].strip() for line in text.splitlines() if line.startswith("data:")]
    try:
        result = json.loads(data[-1] if data else text).get("result", {})
        if result.get("isError"):
            return None
        if "structuredContent" in result:
            return result["structuredContent"]
        return json.loads(result["content"][0]["text"])
    except Exception:
        return None


# MARK: - Sampling


class Sampler:
    def __init__(self, process, includes, interval, port):
        self.process, self.includes, self.interval, self.port = process, includes, interval, port
        self.process_info = ProcessInfo()
        self.target = None
        self.events = []

    def resolve(self):
        """{group: {"role", "pids"}} for the target, its helpers, and the included processes."""
        pids = all_pids()
        names = {pid: process_name(pid) for pid in pids}
        if self.process.isdigit():
            target = int(self.process) if int(self.process) in names else None
        else:
            matches = [pid for pid, name in names.items() if name == self.process]
            starts = {pid: (rusage(pid) or {}).get("proc_start_abstime", pid) for pid in matches}
            target = max(matches, key=lambda pid: starts[pid]) if matches else None
        groups = {}
        if target:
            groups[names[target]] = {"role": "app", "pids": [target]}
            for pid in pids:
                if pid != target and libc.responsibility_get_pid_responsible_for_pid(pid) == target:
                    groups.setdefault(names[pid] or str(pid), {"role": "helper", "pids": []})["pids"].append(pid)
        for name in self.includes:
            matches = [pid for pid, process in names.items() if process == name and pid != target]
            if matches:
                groups.setdefault(name, {"role": "include", "pids": []})["pids"].extend(matches)
        if target != self.target:
            self.events.append(f"{self.process} {'is pid ' + str(target) if target else 'is not running'}")
            self.target = target
        return groups

    def snapshot(self, block, groups):
        pids = [pid for group in groups.values() for pid in group["pids"]]
        gpu, performance = read_gpu()
        app = None
        if self.port and self.target:
            statistics_, status = mcp_call(self.port, "statistics"), mcp_call(self.port, "status")
            if statistics_ is not None:
                app = {"statistics": statistics_, "status": status or {}}
        return {"time": time.monotonic(), "block": block, "gpu": gpu, "performance": performance,
                "rusage": {pid: rusage(pid) for pid in pids}, "app": app}

    def samples(self):
        """Yields one sample per interval; the first arrives after two `top` blocks."""
        top, previous = None, None
        try:
            while True:
                groups = self.resolve()
                pids = sorted(pid for group in groups.values() for pid in group["pids"])
                if not pids:
                    if top:
                        top.close()
                    top, previous = None, None
                    yield {"groups": {}, "events": self.drain()}
                    time.sleep(self.interval)
                    continue
                if top is None or top.pids != pids:
                    if top:
                        top.close()
                    top, previous = Top(pids, self.interval), None
                block = top.block(self.interval * 3 + 2)
                if block is None:
                    top.close()
                    top, previous = None, None
                    continue
                current = self.snapshot(block, groups)
                if previous:
                    yield self.sample(previous, current, groups)
                previous = current
        finally:
            if top:
                top.close()

    def drain(self):
        events, self.events = self.events, []
        return events

    def sample(self, previous, current, groups):
        dt = current["time"] - previous["time"]
        result = {"dt": round(dt, 3), "groups": {}, "events": self.drain()}
        for name, group in groups.items():
            totals = {key: 0.0 for key in ("cpu", "gpu", "mem", "cmprs", "threads", "instructions", "cycles",
                                           "csw", "faults")}
            extras = {"cpu_ns": 0, "pcore_ns": 0, "energy": 0.0, "wakeups": 0.0, "mem_peak": 0.0}
            has_rusage = True
            for pid in group["pids"]:
                row = current["block"]["rows"].get(pid)
                if row is None:
                    continue
                last = previous["block"]["rows"].get(pid, {})
                for key in ("cpu", "mem", "cmprs", "threads"):
                    totals[key] += row[key] or 0
                totals["instructions"] += (row["instructions"] or 0) / dt / 1e9
                totals["cycles"] += (row["cycles"] or 0) / dt / 1e9
                for key in ("csw", "faults"):
                    if last.get(key) is not None and row[key] is not None:
                        totals[key] += max(row[key] - last[key], 0) / dt
                start_gpu = previous["gpu"].get(pid, current["gpu"].get(pid, 0))
                totals["gpu"] += max(current["gpu"].get(pid, 0) - start_gpu, 0) / (dt * 1e9) * 100
                now, before = current["rusage"].get(pid), previous["rusage"].get(pid)
                if now is None or before is None:
                    has_rusage = False
                    continue
                extras["cpu_ns"] += (now["user_time"] + now["system_time"] - before["user_time"] - before["system_time"]) * TICK_NS
                extras["pcore_ns"] += (now["user_ptime"] + now["system_ptime"] - before["user_ptime"] - before["system_ptime"]) * TICK_NS
                extras["energy"] += (now["energy_nj"] - before["energy_nj"]) / dt / 1e6
                extras["wakeups"] += (now["pkg_idle_wkups"] + now["interrupt_wkups"] - before["pkg_idle_wkups"] - before["interrupt_wkups"]) / dt
                extras["mem_peak"] += now["lifetime_max_phys_footprint"] / 2**20
            metrics = {
                "pids": group["pids"], "role": group["role"],
                "cpu": totals["cpu"], "gpu": totals["gpu"], "mem": totals["mem"] / 2**20, "cmprs": totals["cmprs"] / 2**20,
                "threads": totals["threads"], "instructions": totals["instructions"], "cycles": totals["cycles"],
                "ipc": totals["instructions"] / totals["cycles"] if totals["cycles"] else None,
                "csw": totals["csw"], "faults": totals["faults"],
            }
            if has_rusage:
                metrics.update({
                    "pcore": extras["pcore_ns"] / extras["cpu_ns"] * 100 if extras["cpu_ns"] else None,
                    "energy": extras["energy"], "wakeups": extras["wakeups"], "mem_peak": extras["mem_peak"],
                })
            result["groups"][name] = {key: rounded(value) for key, value in metrics.items()}
        header, performance = current["block"]["header"], current["performance"]
        result["system"] = {key: rounded(value) for key, value in {
            "cpu_user": header.get("cpu_user"), "cpu_sys": header.get("cpu_sys"),
            "gpu_device": performance.get("Device Utilization %"),
            "gpu_renderer": performance.get("Renderer Utilization %"),
            "gpu_tiler": performance.get("Tiler Utilization %"),
            "gpu_mem": performance.get("In use system memory", 0) / 2**20 if performance else None,
            "mem_used": header.get("mem_used"), "mem_compressor": header.get("mem_compressor"),
            "swap": swap_used_mb(), "pressure": sysctl_int("kern.memorystatus_vm_pressure_level"),
            "thermal": self.process_info.thermal_state(),
        }.items()}
        if previous["app"] and current["app"]:
            result["app"] = app_metrics(previous["app"], current["app"], dt)
        return result


def app_metrics(previous, current, dt):
    def counters(snapshot, section):
        return snapshot["statistics"].get(section) or {}

    playback, last_playback = counters(current, "playback"), counters(previous, "playback")
    display, last_display = counters(current, "display"), counters(previous, "display")

    def delta(now, before, key):
        return max(now.get(key, 0) - before.get(key, 0), 0) if key in now else None

    gpu_frames = delta(display, last_display, "gpuFrames")
    gpu_time = delta(display, last_display, "totalGPUTime")
    status = current["status"]
    metrics = {
        "state": status.get("playback.state"), "paused": status.get("playback.paused"),
        "position": status.get("playback.position"), "rate": status.get("playback.rate"),
        "fullscreen": status.get("window.fullscreen"),
        "presented": (delta(playback, last_playback, "framesPresented") or 0) / dt,
        "rendered": (delta(playback, last_playback, "framesRendered") or 0) / dt,
        "gpu_frame_ms": gpu_time / gpu_frames / 1e6 if gpu_frames else None,
        "latency_ms": playback.get("presentationLatency", 0) / 1e6 if playback else None,
        "passes": display.get("lastPassCount"), "surfaces": display.get("decodedSurfaces"),
        "surface_mb": display.get("decodedSurfaceBytes", 0) / 2**20 if display else None,
        "dropped": delta(playback, last_playback, "framesDropped"),
        "hidden": delta(playback, last_playback, "framesHidden"),
        "late": delta(playback, last_playback, "framesLate"),
        "overflowed": delta(playback, last_playback, "framesOverflowed"),
        "underruns": delta(playback, last_playback, "audioUnderruns"),
        "skipped": delta(display, last_display, "framesSkipped"),
        "redrawn": delta(display, last_display, "framesRedrawn"),
        "gpu_errors": delta(display, last_display, "gpuErrors"),
    }
    return {key: rounded(value) for key, value in metrics.items()}


def rounded(value):
    return round(value, 3) if isinstance(value, float) else value


# MARK: - Metadata


def host_info(process_info):
    def sysctl(name):
        return subprocess.run(["sysctl", "-n", name], capture_output=True, text=True).stdout.strip()

    def sw_vers(flag):
        return subprocess.run(["sw_vers", flag], capture_output=True, text=True).stdout.strip()

    power = subprocess.run(["pmset", "-g", "ps"], capture_output=True, text=True).stdout
    match = re.search(r"'(.+?)'", power)
    displays = []
    try:
        report = json.loads(subprocess.run(["system_profiler", "SPDisplaysDataType", "-json"],
                                           capture_output=True, text=True, timeout=10).stdout)
        for gpu in report.get("SPDisplaysDataType", []):
            for display in gpu.get("spdisplays_ndrvs", []):
                displays.append({"name": display.get("_name"), "pixels": display.get("_spdisplays_pixels"),
                                 "resolution": display.get("_spdisplays_resolution"),
                                 "main": display.get("spdisplays_main") == "spdisplays_yes"})
    except Exception:
        pass
    return {
        "model": sysctl("hw.model"), "chip": sysctl("machdep.cpu.brand_string"),
        "pcores": int(sysctl("hw.perflevel0.physicalcpu") or 0), "ecores": int(sysctl("hw.perflevel1.physicalcpu") or 0),
        "memory_gb": round(int(sysctl("hw.memsize") or 0) / 2**30),
        "macos": f"{sw_vers('-productVersion')} ({sw_vers('-buildVersion')})",
        "power": match.group(1) if match else None, "low_power": process_info.low_power(), "displays": displays,
    }


def app_info(pid, port):
    path = process_path(pid) or ""
    bundle = path.split(".app/")[0] + ".app" if ".app/" in path else None
    version = None
    if bundle:
        try:
            with open(Path(bundle) / "Contents" / "Info.plist", "rb") as file:
                plist = plistlib.load(file)
            version = f"{plist.get('CFBundleShortVersionString')} ({plist.get('CFBundleVersion')})"
        except Exception:
            pass
    info = {"pid": pid, "path": bundle or path, "version": version}
    if port:
        statistics_, status = mcp_call(port, "statistics"), mcp_call(port, "status")
        if statistics_ is not None:
            info.update({"components": statistics_.get("components"), "video": statistics_.get("video"),
                         "media": (status or {}).get("playback.path"), "video_size": (status or {}).get("video.display-size")})
    return info


# MARK: - Summary

def stats(values, kind):
    values = [value for value in values if value is not None]
    if not values:
        return None
    ordered = sorted(values)

    def percentile(p):
        return ordered[min(len(ordered) - 1, max(0, math.ceil(p / 100 * len(ordered)) - 1))]

    result = {"mean": sum(values) / len(values), "p50": percentile(50), "p95": percentile(95),
              "min": ordered[0], "max": ordered[-1]}
    if kind == "count":
        result["total"] = sum(values)
    return {key: round(value, 3) for key, value in result.items()}


def load_run(path, start, end):
    meta, samples, events = {}, [], []
    with open(path) as file:
        for line in file:
            record = json.loads(line)
            if record["type"] == "meta":
                meta = record
            elif record["type"] == "end":
                meta["end"] = record
            elif record["type"] == "sample":
                events += [{"t": record["t"], "message": message} for message in record.get("events", [])]
                if (start is None or record["t"] >= start) and (end is None or record["t"] <= end):
                    samples.append(record)
    return meta, samples, events


def summarize(path, start=None, end=None):
    meta, samples, events = load_run(path, start, end)
    groups = {}
    for sample in samples:
        for name, group in sample.get("groups", {}).items():
            groups.setdefault(name, {"role": group["role"], "pids": set()})["pids"].update(group["pids"])
    summary = {
        "path": str(path), "meta": {key: value for key, value in meta.items() if key not in ("type", "end")},
        "window": {"samples": len(samples), "start": samples[0]["t"] - samples[0]["dt"] if samples else None,
                   "end": samples[-1]["t"] if samples else None},
        "groups": {}, "events": events,
    }
    for name, group in groups.items():
        metrics = {key: stats([s["groups"].get(name, {}).get(key) for s in samples], kind)
                   for key, _, kind in PROCESS_METRICS}
        summary["groups"][name] = {"role": group["role"], "pids": sorted(group["pids"]),
                                   "metrics": {key: value for key, value in metrics.items() if value}}
    if len(groups) > 1:
        summary["total"] = {key: stats([sum(g.get(key) or 0 for g in s["groups"].values()) for s in samples if s["groups"]], kind)
                            for key, _, kind in TOTAL_METRICS}
    summary["system"] = {key: stats([s.get("system", {}).get(key) for s in samples], kind) for key, _, kind in SYSTEM_METRICS}
    app_samples = [s["app"] for s in samples if s.get("app")]
    if app_samples:
        summary["app"] = {key: stats([a.get(key) for a in app_samples], kind) for key, _, kind in APP_METRICS}
    summary["notes"] = notes(summary, samples, app_samples)
    return summary


def notes(summary, samples, app_samples):
    result = []
    meta, app = summary["meta"], summary.get("app") or {}
    if len(samples) < 5:
        result.append(f"Only {len(samples)} samples; record at least 10 s.")
    target = meta.get("process")
    if target and not any(g.get("role") == "app" for g in summary["groups"].values()):
        result.append(f"{target} was not running.")
    missing = sum(1 for s in samples if not any(g["role"] == "app" for g in s.get("groups", {}).values()))
    if missing and missing < len(samples):
        result.append(f"{target} was missing in {missing} of {len(samples)} samples.")
    if target == "Flow" and summary["groups"] and not app_samples:
        result.append('No playback statistics: set "mcp.enabled": true in ~/.config/flow/settings.json.')
    not_playing = [a for a in app_samples if a.get("state") != "playing" or a.get("paused")]
    if not_playing:
        states = sorted({str(a.get("state")) + (" (paused)" if a.get("paused") else "") for a in not_playing})
        result.append(f"Not playing in {len(not_playing)} of {len(app_samples)} samples: {', '.join(states)}.")
    video = (meta.get("app") or {}).get("video") or {}
    frame_rate = ((video.get("source") or {}).get("frameRate"))
    rates = [a.get("rate") for a in app_samples if a.get("rate")]
    presented = (app.get("presented") or {}).get("mean")
    if frame_rate and presented is not None and rates:
        expected = frame_rate * (sum(rates) / len(rates))
        if presented < expected * 0.95:
            result.append(f"Presented {presented:.1f} fps, below the content's {expected:.1f} fps: occluded or "
                          "minimized window, pause, EOF, or dropped frames.")
    for key, label, kind in APP_METRICS:
        if kind == "count" and (app.get(key) or {}).get("total"):
            result.append(f"{label}: {app[key]['total']:.0f}.")
    thermal = (summary["system"].get("thermal") or {}).get("max")
    if thermal and thermal >= 2:
        result.append(f"Thermal state reached {['nominal', 'fair', 'serious', 'critical'][int(thermal)]}; the system was throttling.")
    pressure = (summary["system"].get("pressure") or {}).get("max")
    if pressure and pressure >= 2:
        result.append("Memory pressure was elevated.")
    host = meta.get("host") or {}
    if host.get("low_power"):
        result.append("Low Power Mode was on.")
    if host.get("power") and host["power"] != "AC Power":
        result.append(f"Running on {host['power']}.")
    end_app = (meta.get("end") or {}).get("app") or {}
    if end_app.get("media") and end_app.get("media") != (meta.get("app") or {}).get("media"):
        result.append(f"Media changed during the run: {end_app['media']}.")
    return result


def format_value(value):
    if value is None:
        return "-"
    if abs(value) >= 1000:
        return f"{value:,.0f}"
    if abs(value) >= 100:
        return f"{value:.0f}"
    if abs(value) >= 10:
        return f"{value:.1f}"
    return f"{value:.2f}"


def describe(summary):
    meta = summary["meta"]
    lines = [f"Run: {summary['path']}"]
    window = summary["window"]
    if window["samples"]:
        lines.append(f"Window: {window['samples']} samples, t {window['start']:.1f}–{window['end']:.1f} s")
    host = meta.get("host") or {}
    if host:
        displays = ", ".join(f"{d['name']} {d['pixels']} ({d['resolution']})" for d in host.get("displays", []))
        lines.append(f"Host: {host.get('model')} · {host.get('chip')} · {host.get('pcores')}P+{host.get('ecores')}E · "
                     f"{host.get('memory_gb')} GB · macOS {host.get('macos')} · {host.get('power')} · "
                     f"Low Power Mode {'on' if host.get('low_power') else 'off'}")
        if displays:
            lines.append(f"Displays: {displays}")
    app = meta.get("app") or {}
    if app:
        lines.append(f"App: {meta.get('process')} {app.get('version') or ''} pid {app.get('pid')} · {app.get('path')}")
        if app.get("media"):
            lines.append(f"Media: {app['media']}")
        video = app.get("video") or {}
        if video:
            source, output = video.get("source") or {}, video.get("output") or {}
            size, out_size = source.get("size") or {}, output.get("size") or {}
            lines.append(
                f"Video: {source.get('codec')} {size.get('width')}x{size.get('height')} {source.get('frameRate')} fps "
                f"{source.get('bitDepth')}-bit {source.get('chromaFormat')} → {video.get('pixelFormat')} "
                f"(native {video.get('isNativeLayout')}) → {output.get('pixelFormat')} {out_size.get('width')}x"
                f"{out_size.get('height')} {(output.get('color') or {}).get('dynamicRange')}, tone mapper {output.get('toneMapper')}")
        if app.get("components"):
            lines.append("Components: " + ", ".join(f"{k} {v}" for k, v in app["components"].items() if v))
    return lines


def table(title, metrics, specs):
    rows = [(label, metrics.get(key)) for key, label, _ in specs if metrics.get(key)]
    if not rows:
        return []
    columns = f"{'mean':>9} {'p50':>9} {'p95':>9} {'max':>9}"
    lines = [f"\n{title:<34} {columns}" if len(title) <= 34 else f"\n{title}\n{'':<34} {columns}"]
    for label, value in rows:
        if "total" in value:
            total = "total {:.0f}".format(value["total"])
            lines.append(f"  {label:<32} {total:>39}")
        else:
            lines.append(f"  {label:<32} " + " ".join(f"{format_value(value[k]):>9}" for k in ("mean", "p50", "p95", "max")))
    return lines


def is_idle(group):
    return all(((group["metrics"].get(key) or {}).get("max") or 0) < 0.1 for key in ("cpu", "gpu"))


def print_summary(summary):
    lines = describe(summary)
    idle = []
    for name, group in summary["groups"].items():
        if group["role"] == "helper" and is_idle(group):
            idle.append(name)
            continue
        pids = group["pids"]
        detail = f"pid {pids[0]}" if len(pids) == 1 else f"{len(pids)} processes"
        lines += table(f"{name} ({'helper, ' if group['role'] == 'helper' else ''}{detail})", group["metrics"], PROCESS_METRICS)
    if idle:
        lines.append(f"\nIdle helpers (CPU and GPU below 0.1%): {', '.join(idle)}")
    if summary.get("total"):
        lines += table("Total of listed processes", summary["total"], TOTAL_METRICS)
    lines += table("System", summary["system"], SYSTEM_METRICS)
    if summary.get("app"):
        lines += table("Playback (Flow MCP statistics)", summary["app"], APP_METRICS)
    if summary["events"]:
        lines.append("\nEvents:")
        lines += [f"  t {event['t']:.1f} s: {event['message']}" for event in summary["events"]]
    if summary["notes"]:
        lines.append("\nNotes:")
        lines += [f"  - {note}" for note in summary["notes"]]
    print("\n".join(lines))


def print_comparison(a, b):
    lines = ["A: " + "\n   ".join(describe(a)), "B: " + "\n   ".join(describe(b))]

    def section(title, left, right, specs):
        rows = []
        for key, label, kind in specs:
            x, y = (left or {}).get(key), (right or {}).get(key)
            if not x and not y:
                continue
            field = "total" if kind == "count" else "mean"
            xm, ym = (x or {}).get(field), (y or {}).get(field)
            change = f"{(ym - xm) / abs(xm) * 100:+.1f}%" if xm and ym is not None else "-"
            p95 = "" if kind == "count" else f" {format_value((x or {}).get('p95')):>9} {format_value((y or {}).get('p95')):>9}"
            name = label + (" (total)" if kind == "count" else "")
            rows.append(f"  {name:<32} {format_value(xm):>9} {format_value(ym):>9} {change:>8}{p95}")
        if rows:
            columns = f"{'A mean':>9} {'B mean':>9} {'Δ':>8} {'A p95':>9} {'B p95':>9}"
            lines.append(f"\n{title:<34} {columns}" if len(title) <= 34 else f"\n{title}\n{'':<34} {columns}")
            lines.extend(rows)

    for name in list(dict.fromkeys(list(a["groups"]) + list(b["groups"]))):
        if all(name not in s["groups"] or (s["groups"][name]["role"] == "helper" and is_idle(s["groups"][name])) for s in (a, b)):
            continue
        section(name, a["groups"].get(name, {}).get("metrics"), b["groups"].get(name, {}).get("metrics"), PROCESS_METRICS)
    section("Total of listed processes", a.get("total"), b.get("total"), TOTAL_METRICS)
    section("System", a["system"], b["system"], SYSTEM_METRICS)
    section("Playback (Flow MCP statistics)", a.get("app"), b.get("app"), APP_METRICS)
    for label, summary in (("A", a), ("B", b)):
        if summary["notes"]:
            lines.append(f"\nNotes {label}:")
            lines += [f"  - {note}" for note in summary["notes"]]
    print("\n".join(lines))


# MARK: - Commands


def memory_text(mb):
    return f"{mb / 1024:.2f} GB" if mb >= 1024 else f"{mb:.0f} MB"


def watch(args):
    sampler = Sampler(args.process, args.include, args.interval, None)
    print(f"Waiting for {args.process}…", flush=True)
    active = set()
    for sample in sampler.samples():
        lines = [f"{'':<24} {'CPU':>8} {'GPU':>8} {'Memory':>10}"]
        for name, group in sample["groups"].items():
            # Idle helpers (MTLCompilerService and the like) stay hidden until they first do work.
            if group["role"] == "helper" and name not in active:
                if group["cpu"] < 0.1 and group["gpu"] < 0.1:
                    continue
                active.add(name)
            label = ("↳ " if group["role"] == "helper" else "") + name
            lines.append(f"{label[:24]:<24} {group['cpu']:>7.1f}% {group['gpu']:>7.1f}% {memory_text(group['mem']):>10}")
        if not any(g["role"] == "app" for g in sample["groups"].values()):
            lines.append(f"Waiting for {args.process}…")
        sys.stdout.write("\033[H\033[2J" + "\n".join(lines) + "\n")
        sys.stdout.flush()


def record(args):
    port = args.mcp_port if args.mcp_port is not None else (mcp_port() if args.process == "Flow" else 0)
    sampler = Sampler(args.process, args.include, args.interval, port)
    groups = sampler.resolve()
    deadline = time.monotonic() + args.wait
    while sampler.target is None:
        if time.monotonic() > deadline:
            sys.exit(f"usage: {args.process} is not running")
        time.sleep(0.5)
        groups = sampler.resolve()
    sampler.events.clear()
    output = Path(args.output) if args.output else RUNS / f"{args.process}-{datetime.datetime.now():%Y%m%d-%H%M%S}.jsonl"
    output.parent.mkdir(parents=True, exist_ok=True)
    meta = {"type": "meta", "process": args.process, "includes": args.include, "interval": args.interval,
            "started": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
            "host": host_info(sampler.process_info), "app": app_info(sampler.target, port),
            "mcp_port": port or None}
    print(f"usage: recording {args.process} (pid {sampler.target}, {', '.join(groups)}) for {args.seconds} s "
          f"after {args.warmup} s warmup", file=sys.stderr)
    begin = time.monotonic()
    with open(output, "w") as file:
        file.write(json.dumps(meta) + "\n")
        for sample in sampler.samples():
            now = time.monotonic() - begin
            if now < args.warmup:
                continue
            if "dt" not in sample:
                continue
            file.write(json.dumps({"type": "sample", "t": round(now - args.warmup, 3), **sample}) + "\n")
            file.flush()
            if now - args.warmup >= args.seconds:
                break
        end_app = app_info(sampler.target, port) if sampler.target else {}
        file.write(json.dumps({"type": "end", "app": end_app}) + "\n")
    if not args.output:
        latest = RUNS / "latest.jsonl"
        latest.unlink(missing_ok=True)
        latest.symlink_to(output.name)
    summary = summarize(output)
    if args.json:
        print(json.dumps(summary, ensure_ascii=False))
    else:
        print_summary(summary)


def summary_command(args):
    runs = args.runs or [str(RUNS / "latest.jsonl")]
    summaries = [summarize(Path(run), args.start, args.end) for run in runs]
    if args.json:
        print(json.dumps(summaries[0] if len(summaries) == 1 else summaries, ensure_ascii=False))
    elif len(summaries) == 1:
        print_summary(summaries[0])
    else:
        print_comparison(*summaries)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    for name in ("watch", "record"):
        command = commands.add_parser(name)
        command.add_argument("--process", default="Flow", help="app name or pid (default: Flow; newest if several)")
        command.add_argument("--include", action="append", help="other process name, repeatable; '' for none (default: WindowServer)")
        command.add_argument("--interval", type=int, default=1, help="seconds per sample (default: 1)")
    record_parser = commands.choices["record"]
    record_parser.add_argument("--seconds", type=float, default=10, help="recording length (default: 10)")
    record_parser.add_argument("--warmup", type=float, default=0, help="seconds to skip first (default: 0)")
    record_parser.add_argument("--wait", type=float, default=10, help="seconds to wait for the app (default: 10)")
    record_parser.add_argument("--mcp-port", type=int, help="Flow MCP port, 0 = off (default: settings.json or 17996)")
    record_parser.add_argument("--output", help="samples path (default: tmp/usage/<app>-<time>.jsonl)")
    record_parser.add_argument("--json", action="store_true", help="print the summary as JSON")
    summary_parser = commands.add_parser("summary")
    summary_parser.add_argument("runs", nargs="*", metavar="RUN", help="one run, or two to compare (A then B)")
    summary_parser.add_argument("--start", type=float, help="first second to include")
    summary_parser.add_argument("--end", type=float, help="last second to include")
    summary_parser.add_argument("--json", action="store_true")
    args = parser.parse_args()
    if args.command in ("watch", "record"):
        args.include = [name for name in args.include if name] if args.include is not None else ["WindowServer"]
    if args.command == "summary" and len(args.runs) > 2:
        parser.error("summary takes at most two runs")
    try:
        {"watch": watch, "record": record, "summary": summary_command}[args.command](args)
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
