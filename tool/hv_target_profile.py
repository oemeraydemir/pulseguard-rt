#!/usr/bin/env python3
"""Target profile, cross-validation and deterministic resource planner for component 14.

A target profile is the PROJECT's typed description of one real target: hardware capacity, toolchain identities, guest images,
allocations, channels, boot and readiness.  It is NOT native QNX qvm configuration (see hv_native_adapter.py).

Status model:  UNCONFIGURED | EXAMPLE_ONLY | CONFIGURED.  Only CONFIGURED with zero errors and zero missing fields is `usable`.
An example/unconfigured profile is never usable and never yields PASS.  No capacity, device, image or version is ever defaulted.
Discovery: only an explicit target-collected inventory file is imported (import_inventory).  No QNX discovery command is
invoked because none is verified here; host-machine data is never accepted as target capacity.
"""
import copy, hashlib, json, os, re, sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import hv_static_check

SCHEMA = "pulseguard.hv_target_profile/1"
INV_SCHEMA = "pulseguard.hv_inventory/1"
STATUSES = ("UNCONFIGURED", "EXAMPLE_ONLY", "CONFIGURED")
ARCHS = ("x86_64", "aarch64")
_SHA = re.compile(r"^[0-9a-f]{64}$")
_ID = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]*$")
DEFAULT_PROFILE = os.path.join(HERE, "..", "config", "pulseguard", "hypervisor_target_profile.json")
EXAMPLE_PROFILE = os.path.join(HERE, "..", "config", "pulseguard", "hypervisor_target_profile.example.json")


def canon_sha256(obj):
    return hashlib.sha256(json.dumps(obj, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def _int(x, lo=1):
    return isinstance(x, int) and not isinstance(x, bool) and x >= lo


def _str(x):
    return isinstance(x, str) and bool(x.strip())


def validate_profile(p, model=None):
    """Returns {status, usable, errors, missing, verdict}.  `missing` = required target-specific fields that are null/absent."""
    errors, missing = [], []

    def need(path, v, ok, what):
        if v is None or v == "" or v == []:
            missing.append(path)
        elif not ok(v):
            errors.append("%s invalid: %s" % (path, what))

    if not isinstance(p, dict) or p.get("schema") != SCHEMA:
        return {"status": None, "usable": False, "errors": ["schema must be %r" % SCHEMA], "missing": [], "verdict": "INVALID"}
    st = p.get("status")
    if st not in STATUSES: errors.append("status must be one of %s" % ", ".join(STATUSES))
    t, tc = p.get("target") or {}, p.get("toolchain") or {}
    need("target.id", t.get("id"), lambda v: _str(v) and _ID.match(v), "identifier")
    need("target.hardware_model", t.get("hardware_model"), _str, "non-empty string")
    need("target.cpu_arch", t.get("cpu_arch"), lambda v: v in ARCHS, "one of %s" % ", ".join(ARCHS))
    need("target.physical_cpus", t.get("physical_cpus"), _int, "positive integer")
    need("target.memory_mib", t.get("memory_mib"), _int, "positive integer")
    need("target.devices", t.get("devices"), lambda v: isinstance(v, list), "list")
    need("target.inventory_sha256", t.get("inventory_sha256"), lambda v: bool(_SHA.match(str(v))), "64 hex chars (hash of the target-collected inventory)")
    for k in ("qnx_sdp_version", "hypervisor_version", "bsp_id", "bsp_version"):
        need("toolchain." + k, tc.get(k), _str, "non-empty string")
    devs = {}
    for d in (t.get("devices") or []):
        if not (isinstance(d, dict) and _str(d.get("id")) and isinstance(d.get("passthrough_capable"), bool)):
            errors.append("target.devices entries need id and boolean passthrough_capable"); continue
        if d["id"] in devs: errors.append("duplicate target device %s" % d["id"])
        devs[d["id"]] = d
    res = p.get("reserved_for_host") or {}
    rc, rm = res.get("cpus"), res.get("memory_mib")
    need("reserved_for_host.cpus", rc, lambda v: isinstance(v, list) and all(_int(c, 0) for c in v) and len(set(v)) == len(v), "list of unique cpu ids")
    if rc == []: missing = [m for m in missing if m != "reserved_for_host.cpus"]   # an explicit empty reservation is a stated value
    need("reserved_for_host.memory_mib", rm, lambda v: _int(v, 0), "integer >= 0")
    if rm == 0: missing = [m for m in missing if m != "reserved_for_host.memory_mib"]
    guests = p.get("guests")
    if not isinstance(guests, dict) or not guests:
        missing.append("guests")
        guests = {}
    ncpu, mem = t.get("physical_cpus"), t.get("memory_mib")
    if _int(ncpu) and isinstance(rc, list):
        if any(isinstance(c, int) and c >= ncpu for c in rc): errors.append("reserved_for_host.cpus outside physical cpus")
    cpu_owner, dev_owner, mem_sum = {}, {}, (rm if _int(rm, 0) else 0)
    for gid in sorted(guests):
        g = guests[gid] or {}
        b = "guests.%s." % gid
        if not _ID.match(gid): errors.append("guest id %r invalid" % gid)
        for ref in ("image", "qvm_config"):
            r = g.get(ref) or {}
            need(b + ref + ".path", r.get("path"), _str, "non-empty path")
            need(b + ref + ".sha256", r.get("sha256"), lambda v: bool(_SHA.match(str(v))), "64 hex chars")
        need(b + "cpu.vcpus", (g.get("cpu") or {}).get("vcpus"), _int, "positive integer")
        aff = (g.get("cpu") or {}).get("affinity")
        if aff is not None:
            if not (isinstance(aff, list) and aff and all(_int(c, 0) for c in aff) and len(set(aff)) == len(aff)): errors.append(b + "cpu.affinity invalid")
            else:
                if _int(ncpu) and any(c >= ncpu for c in aff): errors.append(b + "cpu.affinity outside physical cpus")
                if isinstance(rc, list) and set(aff) & set(rc): errors.append(b + "cpu.affinity overlaps host-reserved cpus")
                if _int((g.get("cpu") or {}).get("vcpus")) and g["cpu"]["vcpus"] > len(aff): errors.append(b + "vcpus exceed affinity set")
                for c in aff:
                    if c in cpu_owner: errors.append("cpu %d assigned to both %s and %s" % (c, cpu_owner[c], gid))
                    else: cpu_owner[c] = gid
        need(b + "memory_mib", g.get("memory_mib"), _int, "positive integer")
        if _int(g.get("memory_mib")): mem_sum += g["memory_mib"]
        gd = g.get("devices")
        if gd is None: missing.append(b + "devices")
        else:
            for d in gd:
                if not (isinstance(d, dict) and _str(d.get("id")) and d.get("mode") in ("passthrough", "emulated", "shared_readonly")): errors.append(b + "devices entries need id and mode"); continue
                if d["mode"] == "passthrough":
                    if devs and d["id"] not in devs: errors.append("%s passthrough device %s not on target" % (gid, d["id"]))
                    elif devs and not devs[d["id"]]["passthrough_capable"]: errors.append("device %s is not passthrough capable" % d["id"])
                    if d["id"] in dev_owner: errors.append("passthrough device %s assigned to both %s and %s" % (d["id"], dev_owner[d["id"]], gid))
                    dev_owner[d["id"]] = gid
        need(b + "boot.argv", (g.get("boot") or {}).get("argv"), lambda v: isinstance(v, list) and all(_str(x) for x in v), "non-empty argv strings")
        rd = g.get("readiness") or {}
        need(b + "readiness.boot_marker", rd.get("boot_marker"), _str, "non-empty")
        need(b + "readiness.service_marker", rd.get("service_marker"), _str, "non-empty")
        if _str(rd.get("boot_marker")) and rd.get("boot_marker") == rd.get("service_marker"): errors.append(b + "boot and service marker must differ")
    if _int(mem) and mem_sum > mem: errors.append("memory over-allocated: guests+host reservation %d MiB > target %d MiB" % (mem_sum, mem))
    chans = p.get("channels")
    if not isinstance(chans, dict): missing.append("channels")
    else:
        for cid, c in chans.items():
            need("channels.%s.transport" % cid, (c or {}).get("transport"), _str, "non-empty")
            env = (c or {}).get("envelope") or {}
            for k in ("msg_id", "version", "max_len", "stale_after_ms"):
                if env.get(k) in (None, ""): missing.append("channels.%s.envelope.%s" % (cid, k))
    if model is not None:
        enabled = {v["id"] for v in model.get("vms") or [] if v.get("enabled")}
        if guests and set(guests) != enabled: errors.append("profile guests %s != enabled model VMs %s" % (sorted(guests), sorted(enabled)))
        mc = {c.get("id") for c in model.get("channels") or []}
        if isinstance(chans, dict) and set(chans) != mc: errors.append("profile channels %s != model channels %s" % (sorted(chans), sorted(mc)))
    if st in ("UNCONFIGURED", "EXAMPLE_ONLY"):
        verdict = st
    elif errors: verdict = "INVALID"
    elif missing: verdict = "INCOMPLETE"
    else: verdict = "VALID"
    usable = st == "CONFIGURED" and not errors and not missing
    return {"status": st, "usable": usable, "errors": errors, "missing": sorted(set(missing)), "verdict": verdict,
            "profile_sha256": canon_sha256(p),
            "note": "an example/unconfigured profile is never a real target profile" if st != "CONFIGURED" else None}


def import_inventory(path):
    """Import hardware facts from a TARGET-collected inventory file.  Returns the `target` section plus inventory hash."""
    raw = open(path, "rb").read()
    d = json.loads(raw)
    if d.get("schema") != INV_SCHEMA: raise ValueError("inventory schema must be %r" % INV_SCHEMA)
    if d.get("collected_on_target") is not True: raise ValueError("inventory not declared collected_on_target: host data is never target capacity")
    for k in ("id", "hardware_model", "cpu_arch", "physical_cpus", "memory_mib", "devices"):
        if d.get(k) in (None, ""): raise ValueError("inventory missing %s" % k)
    t = {k: d[k] for k in ("id", "hardware_model", "cpu_arch", "physical_cpus", "memory_mib", "devices")}
    t["inventory_sha256"] = hashlib.sha256(raw).hexdigest()
    return t


def plan_allocation(p, model):
    """Deterministic planner.  Fills CPU affinity for guests lacking one: safety guest first, then guests by id, lowest free
    non-reserved CPUs, contiguous order.  Memory/devices are never invented.  Same profile -> same plan and hash.
    Returns {status: RESOLVED|UNRESOLVED, ...}."""
    rep = validate_profile(p, model)
    if rep["errors"] or rep["missing"] or p.get("status") != "CONFIGURED":
        return {"status": "UNRESOLVED", "reason": "profile %s" % rep["verdict"], "missing": rep["missing"], "errors": rep["errors"]}
    t, res = p["target"], p["reserved_for_host"]
    roles = {v["id"]: v["role"] for v in model["vms"]}
    free = [c for c in range(t["physical_cpus"]) if c not in set(res["cpus"])]
    used = {c for g in p["guests"].values() for c in ((g["cpu"].get("affinity")) or [])}
    free = [c for c in free if c not in used]
    alloc = {}
    for gid in sorted(p["guests"], key=lambda k: (roles.get(k) != "safety_guest", k)):
        g = p["guests"][gid]
        aff = g["cpu"].get("affinity")
        if aff is None:
            n = g["cpu"]["vcpus"]
            if len(free) < n: return {"status": "UNRESOLVED", "reason": "not enough free physical cpus for %s (need %d, free %d)" % (gid, n, len(free)), "missing": [], "errors": []}
            aff, free = free[:n], free[n:]
        alloc[gid] = {"vcpus": g["cpu"]["vcpus"], "vcpu_affinity": list(aff), "memory": {"size_mib": g["memory_mib"]}, "devices": copy.deepcopy(g["devices"])}
    out = {"status": "RESOLVED", "allocations": alloc}
    out["allocation_sha256"] = canon_sha256(alloc)
    return out


def apply_profile(model, p):
    """Merge a usable profile into a COPY of the deployment model and run the existing static checker on the result."""
    rep = validate_profile(p, model)
    if not rep["usable"]:
        raise ValueError("profile not usable (%s): %s" % (rep["verdict"], "; ".join(rep["errors"] + ["missing " + m for m in rep["missing"]])))
    plan = plan_allocation(p, model)
    if plan["status"] != "RESOLVED":
        raise ValueError("allocation unresolved: %s" % plan.get("reason"))
    m = copy.deepcopy(model)
    t, tc = p["target"], p["toolchain"]
    m["platform"].update(hardware=t["hardware_model"], bsp="%s %s" % (tc["bsp_id"], tc["bsp_version"]), licence=m["platform"].get("licence"),
                         hypervisor_product="QNX Hypervisor " + tc["hypervisor_version"], resources={"host_cpus": t["physical_cpus"], "host_memory_mib": t["memory_mib"]})
    for v in m["vms"]:
        g = p["guests"].get(v["id"])
        if not v.get("enabled") or not g: continue
        a = plan["allocations"][v["id"]]
        v.update(vcpus=a["vcpus"], vcpu_affinity=a["vcpu_affinity"], memory=a["memory"], devices=a["devices"],
                 qvm_config_ref=g["qvm_config"]["path"], qvm_config_sha256=g["qvm_config"]["sha256"],
                 guest_image_ref=g["image"]["path"], guest_image_sha256=g["image"]["sha256"],
                 launch={"argv": g["boot"]["argv"]}, readiness=g["readiness"])
    for c in m["channels"]:
        pc = p["channels"][c["id"]]
        c["transport"], c["envelope"], c["status"] = pc["transport"], pc["envelope"], "DEFINED_UNVALIDATED"
        # A resolved transport also needs its message spec and the installed-product evidence reference; the checker requires both.
        # Carried through only when the profile supplies them (never invented here).
        for k in ("message", "transport_evidence_ref"):
            if pc.get(k) is not None:
                c[k] = pc[k]
    return m, plan, rep


def load(path):
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def main(argv):
    path = argv[0] if argv else (DEFAULT_PROFILE if os.path.isfile(DEFAULT_PROFILE) else EXAMPLE_PROFILE)
    model = load(hv_static_check.DEFAULT)
    r = validate_profile(load(path), model)
    print(json.dumps(r, indent=1))
    return 0 if r["usable"] else 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
