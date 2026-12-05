#!/usr/bin/env python3
"""READ-ONLY raw capture of the telemetry_bridge JSON lines (TCP, nothing is ever sent to the bridge).
The raw bytes are written UNMODIFIED to the output file; a sidecar .meta.json records host/port/time/line count.

This script performs a network connection.  It therefore refuses to run unless the operator passes --owner-authorized-isolated,
a deliberate acknowledgement that the project owner has authorized contact with this isolated VM (targets.json
authorized_isolated is NOT changed or evaluated by this script - the owner decision stays with the owner).
Usage: t1a_capture_bridge_lines.py --owner-authorized-isolated HOST PORT SECONDS OUT.jsonl
"""
import ipaddress, json, socket, sys, time
def main(a):
    if "--owner-authorized-isolated" not in a:
        print("REFUSED: pass --owner-authorized-isolated only if the owner has authorized contact with the isolated VM."); return 42
    a = [x for x in a if x != "--owner-authorized-isolated"]
    host, port, secs, out = a[0], int(a[1]), float(a[2]), a[3]
    ip = ipaddress.ip_address(host)
    if not (ip.is_private or ip.is_loopback):
        print("REFUSED: %s is not a private/loopback address" % host); return 43
    t0 = time.time(); n = 0; buf = b""
    with socket.create_connection((host, port), timeout=10) as s, open(out, "wb") as f:
        s.settimeout(5)
        while time.time() - t0 < secs:
            try: d = s.recv(65536)
            except socket.timeout: continue
            if not d: break
            f.write(d); buf += d
    n = buf.count(b"\n")
    json.dump({"host": host, "port": port, "seconds_requested": secs, "captured_unix": t0, "lines": n, "bytes": len(buf)}, open(out + ".meta.json", "w"))
    print("captured %d lines, %d bytes -> %s" % (n, len(buf), out)); return 0
sys.exit(main(sys.argv[1:]))
