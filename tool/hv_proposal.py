#!/usr/bin/env python3
"""hv_proposal.py - propose (never impose) the Component 14 target values, and apply them only once the owner approves.

THE PROBLEM THIS SOLVES.  `config/pulseguard/hypervisor_deployment.json` needs values that only the owner can supply:
the target hardware, the BSP, a licence attestation, the per-guest vCPU/memory/device split, the observer's guest OS and
the inter-guest transport.  Writing plausible-looking numbers directly into the model would make the evidence chain
fabricated.  Refusing to write anything leaves the owner with a 40-field JSON file to fill in by hand, which is how the
file has stayed empty.

So the values live in TWO files with different standing:
  hypervisor_deployment.json            - the MODEL.  Only owner-approved values.  Machine-validated, hash-bound.
  hypervisor_deployment.proposal.json   - the PROPOSAL.  Derived, labelled, never evidence, never read by any stage.

The proposal is derived from what can honestly be measured here (this host's CPU/RAM) plus rules that are stated in
comments, so the owner can review a concrete split, change two numbers, and approve it.  Approval is a separate explicit
command; nothing in the pipeline ever accepts a proposal as if it were a decision.

  python tool/hv_proposal.py --show                  # what would be proposed, and why
  python tool/hv_proposal.py --write                 # (re)generate the proposal file
  python tool/hv_proposal.py --check                 # validate the proposal against the static checker
  python tool/hv_proposal.py --apply --approved-by "NAME"   # copy proposal values INTO the model (owner decision)

`--apply` carries the owner's approval into the model and records who approved, when, and which proposal hash.  It refuses
to run without `--approved-by`, and it refuses to overwrite a value that is already set and differs (that is a change to a
recorded decision, not an approval of a proposal).
"""
import argparse, datetime, hashlib, json, os, sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, ".."))
sys.path.insert(0, HERE)
import hv_static_check as sc         # noqa: E402

MODEL = sc.DEFAULT
PROPOSAL = os.path.join(os.path.dirname(MODEL), "hypervisor_deployment.proposal.json")
SCHEMA = "pulseguard.hv_deployment_proposal/1"

# Which fields a proposal may ever touch.  Platform identity (hardware/BSP/licence) is NOT here: only the owner knows it,
# and a proposal that guessed a BSP name would be exactly the fabrication this mechanism exists to prevent.
PROPOSABLE_VM_FIELDS = ("vcpus", "vcpu_affinity", "memory", "devices")


def sha256_file(p):
    return hashlib.sha256(open(p, "rb").read()).hexdigest()


def detect_host():
    """CPU count and memory of the machine this runs on.  Reported as a REFERENCE POINT, labelled as such: this is the
    developer workstation, not the intended Hypervisor target, and it is never written into the model automatically."""
    cpus = os.cpu_count() or 0
    mem_mib = None
    try:
        if os.name == "nt":
            import ctypes

            class MS(ctypes.Structure):
                _fields_ = [("dwLength", ctypes.c_ulong), ("dwMemoryLoad", ctypes.c_ulong),
                            ("ullTotalPhys", ctypes.c_ulonglong), ("ullAvailPhys", ctypes.c_ulonglong),
                            ("ullTotalPageFile", ctypes.c_ulonglong), ("ullAvailPageFile", ctypes.c_ulonglong),
                            ("ullTotalVirtual", ctypes.c_ulonglong), ("ullAvailVirtual", ctypes.c_ulonglong),
                            ("ullAvailExtendedVirtual", ctypes.c_ulonglong)]
            ms = MS(); ms.dwLength = ctypes.sizeof(MS)
            if ctypes.windll.kernel32.GlobalMemoryStatusEx(ctypes.byref(ms)):
                mem_mib = int(ms.ullTotalPhys // (1024 * 1024))
        else:
            mem_mib = int(os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES") // (1024 * 1024))
    except Exception:                                          # noqa: BLE001 - reference information only
        mem_mib = None
    return {"logical_cpus": cpus, "memory_mib": mem_mib}


def propose(model, host=None):
    """Build the proposal.  Every number is derived by a rule stated below; none is measured on a Hypervisor target, because
    there is no Hypervisor target.  Returns (proposal_dict, rationale_lines)."""
    host = host or detect_host()
    cpus = host.get("logical_cpus") or 0
    mem = host.get("memory_mib") or 0
    why = []

    # --- CPU split --------------------------------------------------------------------------------------------
    # Rule: the safety guest gets WHOLE PHYSICAL CORES, pinned, and never shares a core with a non-safety guest.  This host
    # reports 6 cores / 12 threads, so the safe unit is one core = 2 logical CPUs (SMT siblings 2n, 2n+1).  One whole core
    # per guest: the safety guest runs five single-threaded processes plus the clock helper, which the microkernel schedules
    # on one CPU while the other runs its own idle/clock thread, and the observer needs a second CPU for the renderer.  That
    # leaves every remaining core to the hypervisor host domain, which must not be starved by either guest.
    cores = max(1, cpus // 2) if cpus and cpus % 2 == 0 else max(1, cpus - 1)
    smt = 2 if cpus >= 4 and cpus % 2 == 0 else 1
    saf_cores = 1 if cores >= 3 else 1                       # 1 core per guest; the host keeps the rest
    obs_cores = 1 if cores >= 3 else 1
    if cores < 2:                                            # degenerate host: still never overlap
        saf_cores, obs_cores, smt = 1, 1, max(1, cpus - 1)
    saf = [i for c in range(saf_cores) for i in range(c * smt, c * smt + smt)]
    obs = [i for c in range(saf_cores, saf_cores + obs_cores) for i in range(c * smt, c * smt + smt)]
    if len(set(saf) & set(obs)):                             # never propose an overlapping split
        obs = [i for i in range(saf_cores * smt + obs_cores * smt, cpus)][:obs_cores * smt]
    why.append("CPU: %d logical CPU(s) on this reference host -> %d core(s) x %d thread(s).  The safety guest is pinned to "
               "whole core(s) %s (%d vCPU) and the observer to disjoint core(s) %s (%d vCPU); no core is shared between them. "
               "`hv_static_check` enforces disjoint AFFINITY but cannot tell whether two ids are different physical cores, "
               "which is exactly why whole cores are allocated instead of single threads."
               % (cpus, cores, smt, sorted(set(a // smt for a in saf)), len(saf), sorted(set(a // smt for a in obs)), len(obs)))
    why.append("Remaining %d core(s) stay with the hypervisor host domain: neither guest may be able to starve the "
               "partition manager." % max(0, cores - saf_cores - obs_cores))

    # --- memory split -----------------------------------------------------------------------------------------
    # Rule: give the safety guest a fixed, generous but bounded amount; the observer more, because a renderer is memory-
    # hungry; ALWAYS leave an explicit host reservation, because the hypervisor host itself must not be starved.
    saf_mib, obs_mib = 1024, 2048
    reserve = max(2048, (mem - saf_mib - obs_mib) // 4 if mem else 2048)
    if mem and saf_mib + obs_mib + reserve > mem:            # small host: shrink the observer first, never the safety guest
        obs_mib = max(256, mem - saf_mib - reserve)
        if saf_mib + obs_mib + reserve > mem:
            reserve = max(0, mem - saf_mib - obs_mib)
    why.append("Memory: %d MiB safety / %d MiB observer out of %s MiB, leaving %d MiB reserved for the hypervisor host "
               "domain itself.  The safety figure is bounded on purpose: a protective guest that can be paged by the host "
               "has no timing guarantee, so it must fit comfortably rather than grow."
               % (saf_mib, obs_mib, mem or "an undetected amount", reserve))

    # --- devices ----------------------------------------------------------------------------------------------
    # Rule: the safety guest gets a console and a block device for its persistent latch, and NOTHING with an inbound path.
    # No virtio-net: a network device in the protective guest is an inbound channel, which the static checker rejects at
    # model level and this proposal must not quietly introduce at device level.
    saf_devs = [{"id": "vcon_safety", "kind": "virtio-console", "why": "boot/driver output only"},
                {"id": "qvmdisk0", "kind": "virtio-blk", "why": "persistent safe-state latch across guest restarts"}]
    obs_devs = [{"id": "vcon_observer", "kind": "virtio-console", "why": "boot/driver output only"}]
    why.append("Devices: console + block device for the safety guest, console only for the observer.  No network device is "
               "proposed for either guest: the safety->observer telemetry link is a separate undecided prerequisite, and a "
               "virtio-net in the safety guest would be an inbound path.")

    prop = {
        "schema": SCHEMA,
        "status": "PROPOSAL - NOT APPROVED, NOT EVIDENCE",
        "created": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
        "model_sha256_at_proposal": sc.model_sha256(model),
        "reference_host": host,
        "reference_host_warning": "This is the machine the proposal was generated on (a developer workstation), NOT the "
                                  "intended Hypervisor target.  Replace `platform.host_cpus`/`host_memory_mib` and the "
                                  "per-guest numbers with the real target's values if they differ.",
        "rationale": why,
        "proposed": {
            "platform": {"host_cpus": cpus, "host_memory_mib": mem, "host_reserved_memory_mib": reserve},
            "vms": {
                "vm1_safety": {"vcpus": len(saf), "vcpu_affinity": saf, "memory": {"size_mib": saf_mib, "base": None},
                               "devices": saf_devs},
                "vm2_observer": {"vcpus": len(obs), "vcpu_affinity": obs, "memory": {"size_mib": obs_mib, "base": None},
                                 "devices": obs_devs},
            },
        },
        "left_to_the_owner": {
            "platform.hardware": "the target machine model - a proposal cannot know it",
            "platform.bsp": "the HOST BSP matching that hardware.  (The Hypervisor install brought GUEST BSPs into "
                            "$QNX_BASE/bsp/ - BSP_hyp-guest-x86_* and -arm - but those are guest-side, not the host BSP "
                            "for the target board)",
            "platform.licence": "QNX Hypervisor 8.0 entitlement - only the owner can attest it; it cannot be proven from files",
            "vm2_observer.guest_os": "which OS runs the observer guest (the Godot Cockpit's host support is unconfirmed)",
            "channels[].transport": "how safety telemetry reaches the observer - must come from what the installed product supports",
            "stage / authorized_isolated": "raising the stage to H1 is an authorization decision, not a configuration value",
        },
    }
    return prop, why


def validate(model, prop):
    """Check the proposal by APPLYING it to a scratch copy of the model and running the real static checker."""
    import copy
    m = copy.deepcopy(model)
    m["platform"].update(prop["proposed"]["platform"])
    for vid, vals in prop["proposed"]["vms"].items():
        for v in m["vms"]:
            if v["id"] == vid:
                v.update(vals)
    r = sc.check(m)
    return {"model": r["model"], "errors": r["errors"], "still_missing": r["prerequisites_missing"]}


def apply_proposal(model, prop, approved_by):
    """Copy proposed values into the model.  Refuses to change an already-decided value.

    An approval record is write-once.  The conflict check below only catches a *differing* value; when the proposal
    happens to match what is already recorded, `conflicts` is empty and a naive re-run would silently overwrite
    `approved_by`/`approved_at` - letting anyone who re-runs the command claim authorship of a decision they did not
    make, and erasing when it was actually made.  That is the one thing an audit trail must never allow, so an existing
    record is a refusal, not an update.
    """
    existing = (model.get("platform", {}).get("owner_decisions") or {}).get("allocation")
    if existing:
        return [], ["owner_decisions.allocation already records an approval by %r at %s; an approval is write-once - "
                    "re-applying would overwrite who approved and when"
                    % (existing.get("approved_by"), existing.get("approved_at"))], "ALREADY_APPLIED"
    conflicts, applied = [], []
    p = model.setdefault("platform", {})
    for k, v in prop["proposed"]["platform"].items():
        cur = p.get(k)
        if cur is not None and cur != v:
            conflicts.append("platform.%s already %r, proposal says %r" % (k, cur, v))
        else:
            p[k] = v; applied.append("platform.%s" % k)
    for vid, vals in prop["proposed"]["vms"].items():
        for v in model["vms"]:
            if v["id"] != vid:
                continue
            for k in PROPOSABLE_VM_FIELDS:
                if k not in vals:
                    continue
                cur = v.get(k)
                if cur is not None and cur != vals[k]:
                    conflicts.append("%s.%s already set to %r, proposal says %r" % (vid, k, cur, vals[k]))
                else:
                    v[k] = vals[k]; applied.append("%s.%s" % (vid, k))
    if conflicts:
        return applied, conflicts, "CONFLICT"
    model.setdefault("platform", {}).setdefault("owner_decisions", {})["allocation"] = {
        "approved_by": approved_by,
        "approved_at": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
        "proposal_sha256": hashlib.sha256(json.dumps(prop, sort_keys=True, separators=(",", ":")).encode()).hexdigest(),
        "scope": "allocation values only (host cpus/memory, per-guest cpus/affinity/memory/devices).  NOT the licence, the "
                 "BSP, the hardware model, the observer guest OS, the transport, or the H1 authorization.",
    }
    return applied, [], "APPLIED"


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--show", action="store_true"); ap.add_argument("--write", action="store_true")
    ap.add_argument("--check", action="store_true"); ap.add_argument("--apply", action="store_true")
    ap.add_argument("--approved-by", metavar="NAME")
    ap.add_argument("--model", default=MODEL); ap.add_argument("--proposal", default=PROPOSAL); ap.add_argument("--json", action="store_true")
    a = ap.parse_args(argv)
    model = json.load(open(a.model, encoding="utf-8"))
    if a.check:
        prop = json.load(open(a.proposal, encoding="utf-8"))
        r = validate(model, prop)
        print(json.dumps(r, indent=1))
        return 0 if r["model"] == "CONSISTENT" else 1
    if a.apply:
        if not a.approved_by:
            print("refusing to apply without --approved-by \"NAME\": approval is a named owner decision, not a default", file=sys.stderr)
            return 2
        prop = json.load(open(a.proposal, encoding="utf-8"))
        applied, conflicts, why = apply_proposal(model, prop, a.approved_by)
        if why == "ALREADY_APPLIED":
            print(json.dumps({"status": "REFUSED", "reason": "ALREADY_APPLIED", "existing": conflicts[0],
                              "meaning": "an approval record already exists and is write-once; re-running would rewrite "
                                         "who approved and when.  To change a recorded decision, edit the model "
                                         "explicitly and consciously - not by re-approving."}, indent=1))
            return 1
        if conflicts:
            print(json.dumps({"status": "REFUSED", "conflicts": conflicts,
                              "meaning": "the model already records different values; changing a recorded decision is a "
                                         "separate, explicit act and is not what approving a proposal does"}, indent=1))
            return 1
        v = validate(model, prop)
        if v["model"] != "CONSISTENT":
            print(json.dumps({"status": "REFUSED", "why": "the resulting model is inconsistent", "check": v}, indent=1))
            return 1
        with open(a.model, "w", encoding="utf-8", newline="\n") as f:
            f.write(json.dumps(model, indent=1, ensure_ascii=False) + "\n")
        print(json.dumps({"status": "APPLIED", "approved_by": a.approved_by, "fields": applied,
                          "note": "only the allocation was applied; licence, BSP, hardware, observer guest OS, transport "
                                  "and the H1 authorization remain unset and still block the runtime stages"}, indent=1))
        return 0
    prop, why = propose(model)
    if a.write:
        with open(a.proposal, "w", encoding="utf-8", newline="\n") as f:
            f.write(json.dumps(prop, indent=1, ensure_ascii=False) + "\n")
        v = validate(model, prop)
        print(json.dumps({"written": a.proposal, "validation": v}, indent=1))
        return 0 if v["model"] == "CONSISTENT" else 1
    print(json.dumps(prop, indent=1) if a.json else "\n".join(["- " + x for x in why]) + "\n\n" + json.dumps(prop["proposed"], indent=1))
    return 0


if __name__ == "__main__":
    sys.exit(main())
