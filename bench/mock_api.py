#!/usr/bin/env python3
"""A stand-in for the API server's node proxy with 6 nodes and PODS pods of one container each:
series = 6*2 + PODS*4 (5000 with PODS=1247). Usage: mock_api.py PORT PKI_DIR PODS"""
import http.server
import json
import os
import random
import ssl
import sys
import time
import urllib.parse

port, pki, pods = int(sys.argv[1]), sys.argv[2], int(sys.argv[3])
NODES = [f"node-{i}" for i in range(6)]
t0 = time.time()
rnd = random.Random(1)
base_mem = [rnd.randint(10_000_000, 400_000_000) for _ in range(pods)]


def pod(i):
    return f"ns-{i % 20}", f"pod-{i:04d}", NODES[i % 6]


def metrics(node):
    el = time.time() - t0
    ts = int(time.time() * 1000)
    out = [f"node_cpu_usage_seconds_total {el * 0.8:.3f} {ts}",
           f"node_memory_working_set_bytes {2e9 + el * 1000:.0f} {ts}"]
    for i in range(pods):
        ns, p, n = pod(i)
        if n != node:
            continue
        lab = f'namespace="{ns}",pod="{p}"'
        cpu = el * (0.01 + (i % 7) * 0.003)
        mem = base_mem[i] + int(el * (i % 5) * 100)
        out.append(f'container_cpu_usage_seconds_total{{container="c",{lab}}} {cpu:.4f} {ts}')
        out.append(f'container_memory_working_set_bytes{{container="c",{lab}}} {mem} {ts}')
        # one pod in seven is restarted 30 s after the stand-in started: a new start time
        start = t0 + (30 if i % 7 == 3 and el > 30 else 0)
        out.append(f'container_start_time_seconds{{container="c",{lab}}} {start:.3f} {ts}')
        out.append(f'pod_cpu_usage_seconds_total{{{lab}}} {cpu:.4f} {ts}')
        out.append(f'pod_memory_working_set_bytes{{{lab}}} {mem} {ts}')
    return ("\n".join(out) + "\n").encode()


def cadvisor(node):
    """The CFS counters of cadvisor, with the lines that must be left out: the pod's own cgroup
    (container=""), the pause container ("POD") and the other container_cpu_usage_seconds_total."""
    el = time.time() - t0
    ts = int(time.time() * 1000)
    per, thr, sec, extra = [], [], [], []
    for i in range(pods):
        ns, p, n = pod(i)
        if n != node:
            continue
        for c in ("c", "", "POD"):
            lab = f'container="{c}",namespace="{ns}",pod="{p}"'
            periods = el * 10
            throttled = periods * (i % 5) / 10      # 0, 10, 20, 30, 40 % of the periods
            per.append(f"container_cpu_cfs_periods_total{{{lab}}} {periods:.0f} {ts}")
            thr.append(f"container_cpu_cfs_throttled_periods_total{{{lab}}} {throttled:.0f} {ts}")
            sec.append(f"container_cpu_cfs_throttled_seconds_total{{{lab}}} {throttled * 0.01:.4f} {ts}")
        for c in ("c", "", "POD"):
            lab = f'container="{c}",namespace="{ns}",pod="{p}"'
            extra.append(f"container_memory_rss{{{lab}}} {64 * 2**20 + i * 1000} {ts}")
            extra.append(f"container_memory_cache{{{lab}}} {16 * 2**20 + i * 1000} {ts}")
            extra.append(f"container_memory_failcnt{{{lab}}} {int(el) * (i % 3)} {ts}")
            for dev in ("/dev/sda", "/dev/sdb"):       # a counter per device: the container's rate is the sum
                dl = f'device="{dev}",{lab}'
                extra.append(f"container_fs_reads_bytes_total{{{dl}}} {int(el * 1000) * (1 + i % 4)} {ts}")
                extra.append(f"container_fs_writes_bytes_total{{{dl}}} {int(el * 500) * (1 + i % 4)} {ts}")
            extra.append(f"container_pressure_cpu_waiting_seconds_total{{{lab}}} {el * 0.01:.4f} {ts}")
            extra.append(f"container_pressure_memory_waiting_seconds_total{{{lab}}} {el * 0.02:.4f} {ts}")
            extra.append(f"container_pressure_memory_stalled_seconds_total{{{lab}}} {el * 0.005:.4f} {ts}")
            extra.append(f"container_pressure_io_waiting_seconds_total{{{lab}}} {el * 0.03:.4f} {ts}")
        per.append(f'container_cpu_usage_seconds_total{{container="c",cpu="total",namespace="{ns}",pod="{p}"}} 1 {ts}')
    # the lines a real cadvisor sends and ringstore throws away (MOCK_DECOYS per container): the size of the answer
    decoys = [f'container_decoy_{k}{{container="c",namespace="{pod(i)[0]}",pod="{pod(i)[1]}"}} 1 {ts}'
              for i in range(pods) if pod(i)[2] == node for k in range(int(os.environ.get("MOCK_DECOYS", "0")))]
    return ("\n".join(per + thr + sec + extra + decoys) + "\n").encode()


def iso(t):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t))


def restarts(i):
    """(time of the change, restart count, reason, exit code, finished at) of pod i, or None: one pod in seven
    is OOM killed 30 s after the stand-in started; one in eleven is restarted twice within a second at 20 s
    (the status then shows a count of 2 and only the last termination)."""
    if i % 7 == 3:
        return t0 + 30, 1, "OOMKilled", 137, t0 + 30
    if i % 11 == 5:
        return t0 + 20.5, 2, "Error", 1, t0 + 20.5
    return None


def full_pod(i, now):
    ns, p, node = pod(i)
    r = restarts(i)
    cs = {"name": "c", "restartCount": 0, "state": {"running": {"startedAt": iso(t0)}}}
    if r and now >= r[0]:
        cs["restartCount"] = r[1]
        cs["lastState"] = {"terminated": {"reason": r[2], "exitCode": r[3], "finishedAt": iso(r[4])}}
    return {"metadata": {"name": p, "namespace": ns, "uid": f"uid-{i:04d}", "resourceVersion": str(int(now * 1000))},
            "spec": {"nodeName": node, "containers": [{"name": "c", "resources": {
                "limits": {"memory": "256Mi"}, "requests": {"memory": "128Mi"}}}]},
            "status": {"phase": "Running", "qosClass": "Burstable", "containerStatuses": [cs]}}


class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def reply(self, body, ctype):
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        q = urllib.parse.parse_qs(u.query)
        if u.path == "/api/v1/nodes":
            items = [{"metadata": {"name": n}} for n in NODES]
            return self.reply(json.dumps({"items": items, "metadata": {}}).encode(), "application/json")
        if u.path.startswith("/api/v1/nodes/") and u.path.endswith("/proxy/metrics/resource"):
            return self.reply(metrics(u.path.split("/")[4]), "text/plain")
        if u.path.startswith("/api/v1/nodes/") and u.path.endswith("/proxy/metrics/cadvisor"):
            return self.reply(cadvisor(u.path.split("/")[4]), "text/plain")
        if u.path == "/api/v1/pods" and "watch" in q:
            # a watch that ends after a second: the pods whose status changed since the version asked for
            since = int(q.get("resourceVersion", ["0"])[0]) / 1000
            time.sleep(1)
            now = time.time()
            out = []
            for i in range(pods):
                r = restarts(i)
                if r and since < r[0] <= now:
                    out.append(json.dumps({"type": "MODIFIED", "object": full_pod(i, now)}))
            out.append(json.dumps({"type": "BOOKMARK", "object": {"metadata": {"resourceVersion": str(int(now * 1000))}}}))
            return self.reply(("\n".join(out) + "\n").encode(), "application/json")
        if u.path == "/api/v1/pods" and "PartialObjectMetadataList" not in self.headers.get("Accept", ""):
            lim = int(q.get("limit", ["10"])[0])
            start = int(q["continue"][0]) if "continue" in q else 0
            now = time.time()
            items = [full_pod(i, now) for i in range(start, min(start + lim, pods))]
            nxt = start + lim
            meta = {"resourceVersion": str(int(now * 1000))}
            if nxt < pods:
                meta["continue"] = str(nxt)
            return self.reply(json.dumps({"items": items, "metadata": meta}).encode(), "application/json")
        if u.path == "/api/v1/pods":
            lim = int(q.get("limit", ["10"])[0])
            start = int(q["continue"][0]) if "continue" in q else 0
            items = []
            for i in range(start, min(start + lim, pods)):
                ns, p, _ = pod(i)
                items.append({"metadata": {"name": p, "namespace": ns, "labels": {
                    "app.kubernetes.io/name": f"app-{i % 50}", "app.kubernetes.io/instance": f"release-{i % 50}",
                    "controller-revision-hash": f"app-{i % 50}-{i * 7919 % 100000:05d}", "tier": "backend",
                    "team": "platform"}, "ownerReferences": [
                    {"kind": "StatefulSet", "name": f"app-{i % 50}", "controller": True}]}})
            nxt = start + lim
            meta = {"continue": str(nxt)} if nxt < pods else {}
            return self.reply(json.dumps({"items": items, "metadata": meta}).encode(), "application/json")
        self.send_error(404)


srv = http.server.ThreadingHTTPServer(("127.0.0.1", port), H)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(f"{pki}/kube.pem", f"{pki}/kube.key")
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
print("mock api on", port, "series", 12 + 4 * pods, flush=True)
srv.serve_forever()
