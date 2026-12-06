#!/usr/bin/env python3
"""Offline self-test of tool/pg_guest_evidence.py orchestration (NOT QNX evidence).

Uses mock ssh/scp scripts that run everything in a local temp dir.  Proves the
runner's own logic: refusal rules, hash match/mismatch handling, FAIL never
turned into PASS, BLOCKED when nothing can run, MOCK kind never shown as QNX."""
import json, os, stat, subprocess, sys, tempfile, glob

HERE = os.path.dirname(os.path.abspath(__file__))
TOOL = os.path.join(HERE, "pg_guest_evidence.py")
passed = failed = 0
def ck(c, m):
    global passed, failed
    if c: passed += 1; print("PASS:", m)
    else: failed += 1; print("FAIL:", m)

def w(path, text, exe=True):
    open(path, "w").write(text)
    if exe: os.chmod(path, os.stat(path).st_mode | stat.S_IEXEC)

def setup(tmp, fail_battery=False, corrupt_on_copy=False):
    mock, root, bins, sdir = (os.path.join(tmp, d) for d in ("mock", "guestroot", "bins", "scripts"))
    if os.name != "posix":
        # forward slashes keep the mock ssh's sed cd and the runner's shlex.split sane on Windows
        mock, root, bins, sdir = (p.replace("\\", "/") for p in (mock, root, bins, sdir))
    for d in (mock, root, bins, sdir): os.makedirs(d)
    w(os.path.join(mock, "ssh"), '#!/bin/sh\neval "cmd=\\${$#}"\ncd "%s" && sh -c "$(echo "$cmd" | sed "s#/data/home/root#%s#g")"\n' % (root, root))
    cp = "cp \"$f\" \"%s/\"; " % root + ("echo corrupt >> \"%s/$(basename $f)\"; " % root if corrupt_on_copy else "")
    # skip only option flags and the final destination; do NOT skip colon-containing
    # source paths (Windows drive letters like C:\... would otherwise be dropped)
    w(os.path.join(mock, "scp"), '#!/bin/sh\ni=0\nfor a in "$@"; do i=$((i+1)); case "$a" in -*) ;; *) if [ $i -ne $# ]; then f="$a"; %s fi ;; esac; done\n' % cp)
    for n in ("sensor_sim", "rt_controller", "safe_state_manager", "virtual_cell", "telemetry_bridge", "t_cell_ack"):
        w(os.path.join(bins, n), "#!/bin/sh\necho %s\n" % n)
    w(os.path.join(bins, "rt_bench"), '#!/bin/sh\nout=""; while [ $# -gt 0 ]; do [ "$1" = "-o" ] && out="$2"; shift; done\n'
      'echo \'{"platform":"mock","rate_hz":1000,"seconds":1,"busy_threads":0,"sched_fifo":false,"samples":10,"latency_us":{"p50":1.0,"p99":2.0,"max":3.0},"ipc_rtt_us":{"n":10,"mean":1.0,"p99":2.0,"max":3.0}}\' > "$out"\n')
    line = "echo 'FAIL - mock battery assertion'; exit 1" if fail_battery else "echo 'PASS - mock assertion a'; echo 'PASS - mock assertion b'"
    w(os.path.join(sdir, "guest_phase1_tests.sh"), "#!/bin/sh\n%s\n" % line, False)
    w(os.path.join(sdir, "guest_run_task3_tests.sh"), "#!/bin/sh\necho 'PASS: mock task3'\n", False)
    w(os.path.join(sdir, "pulseguard_ctl.sh"), "#!/bin/sh\ntrue\n", False)
    env = dict(os.environ, PG_GUEST_SELFTEST="1", PG_GUEST_SCRIPT_DIR=sdir)
    # invoke the mock scripts via `sh` so they run on hosts (e.g. Windows) where
    # subprocess cannot exec a #!/bin/sh script directly; use forward slashes so
    # the runner's shlex.split() does not mangle drive-letter backslashes
    sh_cmd = "sh " if os.name != "posix" else ""
    mock_ssh = os.path.join(mock, "ssh").replace("\\", "/") if os.name != "posix" else os.path.join(mock, "ssh")
    mock_scp = os.path.join(mock, "scp").replace("\\", "/") if os.name != "posix" else os.path.join(mock, "scp")
    base = [sys.executable, TOOL, "--guest", "root@127.0.0.1", "--i-authorise-isolated-guest", "--prebuilt-dir", bins,
            "--ssh", sh_cmd + mock_ssh,
            "--scp", sh_cmd + mock_scp,
            "--bench-seconds", "1", "--out", os.path.join(tmp, "out")]
    return base, env

def summary(tmp):
    return json.load(open(glob.glob(os.path.join(tmp, "out", "PGEV_QNXG_*", "summary.json"))[0]))

with tempfile.TemporaryDirectory() as t1:
    base, env = setup(t1); r = subprocess.run(base, env=env, capture_output=True, text=True)
    s = summary(t1)
    ck(r.returncode == 0, "clean mock guest run exits 0")
    ck(s["host_guest_binary_hash_match"] == "MATCH", "host/guest SHA-256 compared and MATCH")
    ck(s["counts"]["FAIL"] == 0 and s["tests"]["guest_phase1_battery"]["status"] == "PASS", "battery PASS recorded from raw assertions")
    ck(s["source_kind"] == "MOCK_SELFTEST", "self-test run is labelled MOCK_SELFTEST, never QNX_GUEST_TEST")
    ck(s["tests"]["guest_rt_bench_default"]["measured"]["ipc_rtt_us"]["p99"] == 2.0, "rt_bench JSON measurements captured with context")
    ck(s["command_ack_latency"] == "NOT MEASURED", "command->ACK latency stays NOT MEASURED")
    ck(not os.path.exists(os.path.join(t1, "out", "LATEST_QNX_GUEST.json")), "mock run does not write LATEST_QNX_GUEST.json")
with tempfile.TemporaryDirectory() as t2:
    base, env = setup(t2, fail_battery=True); r = subprocess.run(base, env=env, capture_output=True, text=True)
    s = summary(t2)
    ck(r.returncode == 1 and s["tests"]["guest_phase1_battery"]["status"] == "FAIL", "failing battery stays FAIL (exit 1), not converted to PASS")
    ck(any(x["id"] == "SC05" and x["qnx_guest_status"] == "FAIL" for x in s["scenarios"]), "scenario SC05 guest status FAIL")
with tempfile.TemporaryDirectory() as t3:
    base, env = setup(t3, corrupt_on_copy=True); r = subprocess.run(base, env=env, capture_output=True, text=True)
    s = summary(t3)
    ck(s["host_guest_binary_hash_match"].startswith("MISMATCH"), "tampered binary on guest -> hash MISMATCH")
    ck(s["tests"]["guest_phase1_battery"]["status"] == "BLOCKED", "MISMATCH blocks the guest tests")
with tempfile.TemporaryDirectory() as t4:
    base, env = setup(t4)
    r = subprocess.run([x if x != "root@127.0.0.1" else "root@8.8.8.8" for x in base], env=env, capture_output=True, text=True)
    ck(r.returncode != 0 and "REFUSED" in (r.stdout + r.stderr), "public IP guest refused")
    r = subprocess.run([x for x in base if x != "--i-authorise-isolated-guest"], env=env, capture_output=True, text=True)
    ck(r.returncode != 0, "refuses to run without --i-authorise-isolated-guest")
print("RESULT checks=%d fails=%d" % (passed + failed, failed))
sys.exit(1 if failed else 0)
