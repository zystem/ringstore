#!/usr/bin/env python3
"""Run a command under a memory and CPU limit (a transient systemd user
service, cgroup v2) and report what it used, as JUnit XML.

    tools/measure.py --duration 600 --memory 8M --cpu-quota 10% \
        --out build/measure.xml --log build/measure.log -- build/ringstore run ...

The command must stop by itself (ringstore: --duration). Test cases:
  limits_applied   memory.max and cpu.max of the cgroup are the requested ones
  ran_to_end       the service ended with exit status 0
  no_oom_kill      memory.events oom_kill == 0
  cpu_budget       average CPU <= the quota and throttled periods <= 1 %
  no_scrape_errors the last "stats" line of the log has errors=0 and
                   write_errors=0 (ringstore's own line)
Numbers go into <properties>. Exit status 1 when a test case fails.
"""
import argparse
import os
import re
import subprocess
import sys
import time
import xml.etree.ElementTree as ET

SIZES = {"K": 1024, "M": 1024 ** 2, "G": 1024 ** 3}


def size_bytes(s):
    return int(s[:-1]) * SIZES[s[-1].upper()] if s[-1].upper() in SIZES else int(s)


def read(path):
    with open(path) as f:
        return f.read().strip()


def kv(path):
    out = {}
    for line in read(path).splitlines():
        k, _, v = line.partition(" ")
        out[k] = v
    return out


def systemctl_show(unit, prop):
    return subprocess.run(["systemctl", "--user", "show", "-p", prop, "--value", unit],
                          capture_output=True, text=True, check=True).stdout.strip()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--duration", type=int, required=True)
    ap.add_argument("--memory", default="8M")
    ap.add_argument("--cpu-quota", default="10%")
    ap.add_argument("--out", required=True)
    ap.add_argument("--log", required=True)
    ap.add_argument("--interval", type=float, default=2.0)
    ap.add_argument("cmd", nargs=argparse.REMAINDER)
    a = ap.parse_args()
    cmd = a.cmd[1:] if a.cmd and a.cmd[0] == "--" else a.cmd
    if not cmd:
        ap.error("no command")
    unit = "ringstore-measure-%d" % os.getpid()
    log = os.path.abspath(a.log)
    mem_limit = size_bytes(a.memory)
    quota = float(a.cpu_quota.rstrip("%")) / 100.0
    subprocess.run(["systemd-run", "--user", "--unit", unit, "--collect", "--same-dir",
                    "-p", "MemoryMax=%d" % mem_limit, "-p", "MemorySwapMax=0",
                    "-p", "CPUQuota=" + a.cpu_quota,
                    "-p", "StandardOutput=file:" + log, "-p", "StandardError=file:" + log,
                    "--", *[os.path.abspath(cmd[0]) if os.path.exists(cmd[0]) else cmd[0]] + cmd[1:]],
                   check=True, capture_output=True)
    cg = "/sys/fs/cgroup" + systemctl_show(unit, "ControlGroup")
    props = {}
    cases = []
    mem_max = read(cg + "/memory.max")
    cpu_max = read(cg + "/cpu.max")
    props["memory.max"] = mem_max
    props["cpu.max"] = cpu_max
    period = int(cpu_max.split()[1])
    want_quota = int(round(quota * period))
    limits_ok = mem_max == str(mem_limit) and cpu_max.split()[0] == str(want_quota)
    cases.append(("limits_applied", limits_ok,
                  "memory.max=%s cpu.max=%s, wanted %d and %d" % (mem_max, cpu_max, mem_limit, want_quota)))
    start = time.monotonic()
    max_current = max_anon = max_file = 0
    usage0 = int(kv(cg + "/cpu.stat")["usage_usec"])
    last_events = last_cpu = None
    while True:
        state = systemctl_show(unit, "ActiveState")
        if state not in ("active", "activating", "deactivating"):
            break
        try:
            max_current = max(max_current, int(read(cg + "/memory.current")))
            ms = kv(cg + "/memory.stat")
            max_anon = max(max_anon, int(ms["anon"]))
            max_file = max(max_file, int(ms["file"]))
            last_events = kv(cg + "/memory.events")
            last_cpu = kv(cg + "/cpu.stat")
            peak = int(read(cg + "/memory.peak"))
        except FileNotFoundError:
            break
        if time.monotonic() - start > a.duration + 60:
            subprocess.run(["systemctl", "--user", "stop", unit])
            break
        time.sleep(a.interval)
    elapsed = time.monotonic() - start
    result = systemctl_show(unit, "Result")
    status = systemctl_show(unit, "ExecMainStatus")
    subprocess.run(["systemctl", "--user", "reset-failed", unit], capture_output=True)
    usage = int(last_cpu["usage_usec"]) - usage0 if last_cpu else 0
    avg_m = usage / 1000.0 / elapsed            # CPU ms per second = millicores
    periods = int(last_cpu.get("nr_periods", 0)) if last_cpu else 0
    throttled = int(last_cpu.get("nr_throttled", 0)) if last_cpu else 0
    props.update({
        "elapsed_s": "%.1f" % elapsed,
        "memory.peak_bytes": str(peak),
        "memory.current_max_bytes": str(max_current),
        "memory.anon_max_bytes": str(max_anon),
        "memory.file_max_bytes": str(max_file),
        "memory.events": " ".join("%s=%s" % i for i in (last_events or {}).items()),
        "cpu_avg_millicores": "%.2f" % avg_m,
        "cpu_nr_periods": str(periods),
        "cpu_nr_throttled": str(throttled),
        "cpu_throttled_usec": last_cpu.get("throttled_usec", "0") if last_cpu else "0",
        "service_result": result,
        "exit_status": status,
    })
    cases.append(("ran_to_end", result == "success" and status == "0",
                  "Result=%s ExecMainStatus=%s" % (result, status)))
    oom_kill = int((last_events or {}).get("oom_kill", "0"))
    cases.append(("no_oom_kill", oom_kill == 0, "oom_kill=%d" % oom_kill))
    thr_ok = periods == 0 or throttled <= periods / 100.0
    cases.append(("cpu_budget", avg_m <= quota * 1000 and thr_ok,
                  "avg %.2f m (limit %.0f m), throttled %d of %d periods" % (avg_m, quota * 1000, throttled, periods)))
    with open(log, errors="replace") as logfile:
        stats = [l for l in logfile if l.startswith("stats ")]
    if stats:
        fields = dict(re.findall(r"(\w+)=(\S+)", stats[-1]))
        for k in ("rss_kib", "hwm_kib", "series", "samples", "late", "errors", "write_errors",
                  "tls", "tls_state_bytes", "zstd_ctx_bytes", "round_ms_max", "flush_ms_max"):
            if k in fields:
                props["ringstore." + k] = fields[k]
        ok = fields.get("errors") == "0" and fields.get("write_errors") == "0"
        cases.append(("no_scrape_errors", ok, "errors=%s write_errors=%s" % (fields.get("errors"), fields.get("write_errors"))))
    else:
        cases.append(("no_scrape_errors", False, "no stats line in the log"))
    suites = ET.Element("testsuites")
    suite = ET.SubElement(suites, "testsuite", name="ringstore.budget", tests=str(len(cases)),
                          failures=str(sum(1 for c in cases if not c[1])), errors="0",
                          time="%.1f" % elapsed)
    p = ET.SubElement(suite, "properties")
    for k, v in props.items():
        ET.SubElement(p, "property", name=k, value=v)
    for name, ok, msg in cases:
        tc = ET.SubElement(suite, "testcase", classname="ringstore.budget", name=name)
        if not ok:
            ET.SubElement(tc, "failure", message=msg)
        else:
            ET.SubElement(tc, "system-out").text = msg
    ET.ElementTree(suites).write(a.out, encoding="utf-8", xml_declaration=True)
    for name, ok, msg in cases:
        print("%-17s %s  %s" % (name, "ok  " if ok else "FAIL", msg))
    for k, v in props.items():
        print("  %s = %s" % (k, v))
    return 0 if all(c[1] for c in cases) else 1


if __name__ == "__main__":
    sys.exit(main())
