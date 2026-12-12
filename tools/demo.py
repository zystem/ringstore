#!/usr/bin/env python3
"""The try-it of the README: ringstore against a stand-in for the API server, no cluster needed.

    python3 -I tools/demo.py [--binary build/ringstore] [--seconds 40]

Makes test certificates with openssl (in a temporary directory), starts bench/mock_api.py (6 nodes, 20 pods)
and `ringstore run` with a read API, waits, then asks the read API: /readyz, /v1/series, /v1/range.
Everything it started is stopped at the end, and the temporary directory is removed.
"""
import argparse
import shutil
import ssl
import subprocess
import sys
import tempfile
import time
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MOCK_PORT, READ_PORT = 18443, 18444          # below 32768: not in the kernel's own port range


def openssl(*args):
    subprocess.run(["openssl", *map(str, args)], check=True, capture_output=True)


def make_ca(d, name):
    openssl("req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes",
            "-keyout", d / f"{name}.key", "-out", d / f"{name}.pem", "-days", "2", "-subj", f"/CN={name}")


def make_cert(d, issuer, name, cn, san, usage):
    openssl("req", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes",
            "-keyout", d / f"{name}.key", "-out", d / f"{name}.csr", "-subj", f"/CN={cn}")
    (d / f"{name}.ext").write_text(f"subjectAltName={san}\nextendedKeyUsage={usage}\nbasicConstraints=CA:FALSE\n")
    openssl("x509", "-req", "-in", d / f"{name}.csr", "-CA", d / f"{issuer}.pem", "-CAkey", d / f"{issuer}.key",
            "-CAcreateserial", "-out", d / f"{name}.pem", "-days", "2", "-extfile", d / f"{name}.ext")


def get(d, path):
    ctx = ssl.create_default_context(cafile=str(d / "replicaca.pem"))
    ctx.check_hostname = False
    ctx.load_cert_chain(str(d / "client.pem"), str(d / "client.key"))
    with urllib.request.urlopen(f"https://127.0.0.1:{READ_PORT}{path}", context=ctx, timeout=10) as r:
        return r.status, r.read().decode()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--binary", default=str(ROOT / "build" / "ringstore"))
    ap.add_argument("--seconds", type=int, default=40)
    ap.add_argument("--signals", default="", help="passed to ringstore as --signals (none by default)")
    ap.add_argument("--events", action="store_true", help="run with --events and print the log of terminations")
    a = ap.parse_args()
    if a.seconds < 40:
        sys.exit("--seconds must be at least 40: the first window of the store is flushed after about 30 s")
    if not Path(a.binary).exists():
        sys.exit(f"{a.binary} does not exist: build it first (see the README)")
    d = Path(tempfile.mkdtemp(prefix="ringstore-demo-"))
    procs = []
    try:
        make_ca(d, "kubeca")
        make_ca(d, "replicaca")
        make_cert(d, "kubeca", "kube", "kubernetes", "DNS:kubernetes", "serverAuth")
        make_cert(d, "replicaca", "replica", "ringstore", "DNS:ringstore", "serverAuth,clientAuth")
        make_cert(d, "replicaca", "client", "me", "DNS:me", "clientAuth")
        (d / "token").write_text("demo-token\n")
        procs.append(subprocess.Popen([sys.executable, "-I", str(ROOT / "bench" / "mock_api.py"),
                                       str(MOCK_PORT), str(d), "20"], stdout=subprocess.DEVNULL))
        time.sleep(1)
        print(f"ringstore run, {a.seconds} s, step 5 s, against the stand-in API server", flush=True)
        rs = subprocess.Popen([a.binary, "run", f"--server=https://127.0.0.1:{MOCK_PORT}",
                               "--server-name=kubernetes", f"--ca={d / 'kubeca.pem'}",
                               f"--token-file={d / 'token'}", f"--data={d / 'data'}", "--step=5",
                               f"--duration={a.seconds}", f"--listen={READ_PORT}", "--bind=127.0.0.1",
                               f"--tls-ca={d / 'replicaca.pem'}", f"--tls-cert={d / 'replica.pem'}",
                               f"--tls-key={d / 'replica.key'}", "--stats-every=15"] + ([f"--signals={a.signals}"] if a.signals else [])
                               + (["--events"] if a.events else []), stderr=subprocess.PIPE, text=True)
        procs.append(rs)
        time.sleep(a.seconds - 8)
        print("\nGET /readyz ->", *get(d, "/readyz"))
        status, body = get(d, "/v1/series")
        keys = body.splitlines()
        print(f"\nGET /v1/series -> {status}, {len(keys)} series; the first 3 (fields by tab):")
        for k in keys[:3]:
            print("  ", repr(k))
        if a.signals:
            names = {}
            for k in keys:
                name = k.replace("\x1f", "\t").split("\t")[0]
                names[name] = names.get(name, 0) + 1
            print("\nseries by name:", ", ".join(f"{n}={c}" for n, c in sorted(names.items())))
        if "diskio" in a.signals:
            dkey = next(k for k in keys if k.startswith("crd\t"))
            now = int(time.time())
            status, body = get(d, "/v1/range?key=" + urllib.request.quote(dkey) + f"&from={now - 60}&to={now}")
            print(f"\nGET /v1/range for {dkey!r} (two devices added up) -> {status}, last lines:")
            for line in body.splitlines()[-2:]:
                print("  ", line)
        key = next(k for k in keys if k.startswith("ccpu"))
        now = int(time.time())
        status, body = get(d, "/v1/range?key=" + urllib.request.quote(key) + f"&from={now - 60}&to={now}")
        print(f"\nGET /v1/range for the key {key!r} -> {status}, last lines (unix seconds, value):")
        for line in body.splitlines()[-3:]:
            print("  ", line)
        if a.events:
            status, body = get(d, "/v1/events")
            print(f"\nGET /v1/events -> {status}, {len(body.splitlines())} records (fields by tab):")
            for line in body.splitlines():
                print("  ", repr(line))
        rs.wait(timeout=30)
        print("\nthe replica's own lines (stderr):")
        for line in rs.stderr.read().splitlines():
            if line.strip():
                print("  ", line)
        print("\nexit status of ringstore:", rs.returncode)
    finally:
        for p in procs:
            if p.poll() is None:
                p.terminate()
        shutil.rmtree(d, ignore_errors=True)


if __name__ == "__main__":
    main()
