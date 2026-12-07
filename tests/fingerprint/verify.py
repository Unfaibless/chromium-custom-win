"""Checks the fingerprint patches on a built chrome.exe.

Runs the probe page (window + dedicated, shared and service workers) for:
  A  = seed 1001, A2 = seed 1001 again (restart), B = seed 2002, real = no flags.
Then checks: window == every worker, A == A2, A != B, A != real.

Usage: python tests/fingerprint/verify.py [path/to/chrome.exe]
"""
import http.server
import json
import os
import shutil
import socketserver
import subprocess
import sys
import tempfile
import threading

HERE = os.path.dirname(os.path.abspath(__file__))
CHROME = sys.argv[1] if len(sys.argv) > 1 else r"D:\cr\src\out\Default\chrome.exe"
# WebGPU info.device stays empty, as in stock Chrome (not exposed to pages).
RTX2080 = "ANGLE (NVIDIA, NVIDIA GeForce RTX 2080 (0x00001E82) Direct3D11 vs_5_0 ps_5_0, D3D11)"
RUNS = {
    "A": ["--fingerprint=1001", "--fingerprint-platform=windows", "--fingerprint-brand=Chrome",
          "--fingerprint-memory=8", "--fingerprint-hardware-concurrency=12", "--timezone=Europe/Brussels"],
    "A2": ["--fingerprint=1001", "--fingerprint-platform=windows", "--fingerprint-brand=Chrome",
           "--fingerprint-memory=8", "--fingerprint-hardware-concurrency=12", "--timezone=Europe/Brussels"],
    "B": ["--fingerprint=2002", "--fingerprint-platform=windows", "--fingerprint-brand=Edge",
          "--fingerprint-memory=16", "--fingerprint-hardware-concurrency=8", "--timezone=America/New_York"],
    "mac": ["--fingerprint=1001", "--fingerprint-platform=macos"],
    "seed": ["--fingerprint=3003"],  # no explicit CPU/RAM/GPU flags
    "explicit": ["--fingerprint=1001", "--fingerprint-gpu-renderer=" + RTX2080],
    "real": [],
}
# Values a seed (or the launcher's per-profile flags) must change.
MUST_DIFFER = ["hardwareConcurrency", "deviceMemory", "uaData", "webglReadPixels", "canvasImageData",
               "canvasBlob", "measureText", "htmlCanvasDataURL", "audio", "rects", "timezone"]
# --timezone: Intl zone id, then getTimezoneOffset() in January/July (minutes).
TIMEZONE = {"A": "Europe/Brussels -60/-120", "B": "America/New_York 300/240"}
WORKERS = ["dedicated", "shared", "service"]

results = {}
arrived = threading.Event()


class Handler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *a, **k):
        super().__init__(*a, directory=HERE, **k)

    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        results["last"] = json.loads(body)
        self.send_response(204)
        self.end_headers()
        arrived.set()

    def log_message(self, *a):
        pass


def run(flags, port):
    arrived.clear()
    profile = tempfile.mkdtemp(prefix="fp-verify-")
    proc = subprocess.Popen([CHROME, "--headless=new", f"--user-data-dir={profile}", "--no-first-run",
                             "--enable-unsafe-swiftshader", *flags, f"http://localhost:{port}/index.html"],
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        if not arrived.wait(90):
            raise TimeoutError("no result from the probe page within 90 s")
        return results.pop("last")
    finally:
        proc.kill()
        proc.wait()
        shutil.rmtree(profile, ignore_errors=True)


def main():
    server = socketserver.ThreadingTCPServer(("127.0.0.1", 0), Handler)
    port = server.server_address[1]
    threading.Thread(target=server.serve_forever, daemon=True).start()
    data = {name: run(flags, port) for name, flags in RUNS.items()}
    server.shutdown()

    failures = []
    for name, res in data.items():
        win = res["window"]
        for w in WORKERS:
            other = res.get(w, {})
            if "error" in other:
                failures.append(f"{name}: {w} worker failed: {other['error']}")
                continue
            for key, value in other.items():
                if win.get(key) != value:
                    failures.append(f"{name}: {key} window={win.get(key)!r} {w}={value!r}")
    a, a2, b, real = (data[k]["window"] for k in ("A", "A2", "B", "real"))
    for key in a:
        if a[key] != a2[key]:
            failures.append(f"restart: {key} changed with the same seed: {a[key]!r} -> {a2[key]!r}")
    for key in MUST_DIFFER:
        if a.get(key) == b.get(key):
            failures.append(f"seeds: {key} identical for seeds 1001 and 2002: {a.get(key)!r}")
    for name, want in TIMEZONE.items():
        if data[name]["window"].get("timezone") != want:
            failures.append(f"{name}: timezone {data[name]['window'].get('timezone')!r}, expected {want!r}")
    if "Apple" not in str(data["mac"]["window"].get("webglRenderer")):
        failures.append(f"mac: webglRenderer not Apple: {data['mac']['window'].get('webglRenderer')!r}")
    explicit = data["explicit"]["window"]
    for key, want in (("webglRenderer", "Google Inc. (NVIDIA) | " + RTX2080),
                      ("webgpu", "nvidia | turing | ")):
        if explicit.get(key) != want:
            failures.append(f"explicit: {key} {explicit.get(key)!r}, expected {want!r}")
    seed, real_win = data["seed"]["window"], data["real"]["window"]
    if seed.get("hardwareConcurrency") not in (4, 6, 8, 12):
        failures.append(f"seed: hardwareConcurrency {seed.get('hardwareConcurrency')!r} not derived")
    if seed.get("deviceMemory") not in (4, 8, 16):
        failures.append(f"seed: deviceMemory {seed.get('deviceMemory')!r} not derived")
    if seed.get("webglRenderer") == real_win.get("webglRenderer"):
        failures.append(f"seed: webglRenderer is the real GPU: {seed.get('webglRenderer')!r}")
    for key, value in a.items():
        if isinstance(value, str) and value.startswith("ERR"):
            failures.append(f"A: {key} raised {value}")

    width = max(map(len, a))
    print(f"{'probe':<{width}}  {'seed 1001':<34} {'seed 2002':<34} real")
    for key in a:
        cells = [str(d.get(key))[:32] for d in (a, b, real)]
        print(f"{key:<{width}}  {cells[0]:<34} {cells[1]:<34} {cells[2]}")
    print()
    for f in failures:
        print("FAIL", f)
    print("OK: window == workers, same seed stable, seeds differ" if not failures
          else f"{len(failures)} check(s) failed")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
