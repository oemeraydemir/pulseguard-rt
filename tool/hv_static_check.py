#!/usr/bin/env python3
"""Static consistency + prerequisite preflight for config/pulseguard/hypervisor_deployment.json (component 14).

It validates the ARCHITECTURE MODEL only.  It never starts, simulates or substitutes a hypervisor, and a clean result is NOT
hypervisor verification (that needs an installed, licensed QNX Hypervisor, a supported target and owner authorization).
Result:
  model: CONSISTENT | INCONSISTENT          (structural rules below)
  prerequisites: list of missing external items (product/licence/BSP/target/qvm configs/resources/transport) = exact blockers
Exit: 0 consistent (prerequisites may still be missing), 1 inconsistent.

MERGE NOTE (2026-12-01 integration): this file combines the two diverged Component 14 checker revisions that existed in the tree.
  * The hv_pipeline revision contributed: resource/conflict checks (host cpu + memory budgets, vcpu affinity, guest memory
    overlap/overcommit, per-device exclusive assignment), qvm-config / guest-image artifact-hash binding, readiness and
    guest_image_build validation, message-envelope validation, transport_evidence_ref, and model_sha256 identity.
  * The earlier revision contributed the SAFETY rules that the hv_pipeline revision had dropped, restored here: legal device
    modes, the safety guest may not use shared devices, no non-safety guest may contain a protective process, the safety guest
    must be enabled, boot and service readiness markers must differ, only read_only_observation channels, no safety-critical
    traffic on any channel, envelope completeness, and a channel may not claim validation from static configuration.
Both rule sets are enforced; neither supersedes the other.  Everything here is STATIC: a clean result proves nothing about
isolation on a target.
"""
import hashlib, json, os, sys

REPO = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
DEFAULT = os.path.join(REPO, "config", "pulseguard", "hypervisor_deployment.json")

# Device kinds allowed in the model.  'mode' and 'kind' are both accepted so that a model written against either revision of the
# schema validates; 'shared_readonly' is rejected for the safety guest below regardless of which spelling is used.
_DEVICE_MODES = ("passthrough", "emulated", "shared_readonly")
_PROTECTIVE_PROCESSES = ("safe_state_manager", "rt_controller")
_SAFETY_CRITICAL_CARRIES = ("safety_command", "resume", "reset", "ack")
_ENVELOPE_KEYS = ("msg_id", "version", "max_len", "stale_after_ms")


def _is_int(x):
    return isinstance(x, int) and not isinstance(x, bool)


# ------------------------------------------------------------------ target ELF identity
# The QNX Hypervisor "Hypervisor Core" package ships qvm for MORE THAN ONE target architecture in the same install (this host
# received target/qnx/x86_64/sbin/qvm and target/qnx/aarch64le/sbin/qvm at the same moment).  A plain "walk until a file called
# qvm is found" therefore satisfies an x86_64 deployment with an ARM binary, which would be a false PASS.  These helpers make
# architecture part of the answer, and report it instead of hiding it.
ELF_MACHINES = {3: "i386", 40: "arm", 62: "x86_64", 183: "aarch64"}
# QNX target directory names -> the ELF machine that belongs in them.  'aarch64le_unanchored' is a linker variant, not a target.
ARCH_DIRS = {"x86_64": 62, "aarch64le": 183, "aarch64": 183, "armle-v7": 40, "armle-v7_unanchored": 40, "x86_64_unanchored": 62}


def elf_machine(path):
    """Return (machine_name, ei_class) for an ELF file, or (None, None) if it is not ELF.  Never raises on bad input."""
    try:
        with open(path, "rb") as f:
            h = f.read(20)
    except (OSError, IOError):
        return None, None
    if len(h) < 20 or h[:4] != b"\x7fELF":
        return None, None
    magic_le = h[5] == 1
    m = (h[18] | (h[19] << 8)) if magic_le else ((h[18] << 8) | h[19])
    return ELF_MACHINES.get(m, "machine:%d" % m), (32 if h[4] == 1 else 64)


def arch_dir_of(path):
    """The TARGET architecture directory that contains `path` (…/target/qnx/<arch>/…), or None.

    Only target/ is inspected: host tools also live in an x86_64-named directory (host/win64/x86_64/usr/bin), but those are
    host executables (PE on Windows), not QNX target binaries, and must never be architecture-filtered.
    """
    parts = os.path.normpath(os.path.abspath(path)).replace("\\", "/").split("/")
    for i in range(len(parts) - 1, 0, -1):
        if parts[i - 1] == "qnx" and parts[i] in ARCH_DIRS:
            return parts[i]
    return None


def arch_verdict(path, expected=None, require_proven=False):
    """Three-state answer about a binary's target architecture, because "unknown" is not "wrong".

    Returns (verdict, detail) where verdict is:
      "match"    - ELF machine agrees with its own target directory and with `expected` (when given)  -> usable
      "unknown"  - not ELF (host tool, script, or a test double): identity cannot be read, so it is neither proven nor refuted
      "mismatch" - ELF machine contradicts its target directory or `expected`                          -> must NOT be used

    Only "mismatch" is a rejection when `require_proven` is False.  Turning "unknown" into a rejection there would make
    every legitimate host tool (mkifs is a PE) and every fixture fail; turning "mismatch" into an acceptance is precisely
    the false PASS this function exists to prevent.

    `require_proven=True` is for artifacts that must actually RUN ON THE TARGET.  "unknown" is only defensible as an
    accept when the file is a host tool or a test double; for a QNX target binary it means the identity is unreadable,
    which is exactly the state a corrupted, truncated or placeholder `qvm` is in.  A target-directory file whose ELF
    machine cannot be read is therefore reported "mismatch" in that mode: it does not satisfy a deployment prerequisite.

    `expected` accepts either an ELF machine NAME ("x86_64") or its NUMBER (62), because comparing a number against a
    name silently produced "mismatch" for a perfectly correct binary when this was called with ELF_MACHINES values.
    """
    if not path or not os.path.isfile(path):
        return "mismatch", "not a file: %r" % (path,)
    # normalise: a numeric e_machine is as legitimate a way to name the target as the string form
    if isinstance(expected, int):
        expected = ELF_MACHINES.get(expected, "machine:%d" % expected)
    mach, bits = elf_machine(path)
    d = arch_dir_of(path)
    if not mach:
        if require_proven and d:
            return "mismatch", ("%s sits in the %s target directory but has no readable ELF identity: it is not a runnable "
                                "%s binary, so it cannot satisfy a deployment prerequisite"
                                % (os.path.basename(path), d, d))
        return "unknown", "%s (no readable ELF identity, so the target architecture is neither proven nor refuted)" % os.path.basename(path)
    want = ARCH_DIRS.get(d)
    if want is not None and ELF_MACHINES.get(want) != mach:
        return "mismatch", "%s is %s but sits in the %s target directory" % (os.path.basename(path), mach, d)
    if expected and mach != expected:
        return "mismatch", "%s is %s, expected %s for this deployment" % (os.path.basename(path), mach, expected)
    return "match", "%s (%s, ELF%d%s)" % (os.path.basename(path), mach, bits, (", target dir %s" % d) if d else "")


def arch_consistent(path, expected=None, require_proven=False):
    """(ok, detail) for arch_verdict: acceptable unless the architecture is provably wrong."""
    verdict, detail = arch_verdict(path, expected, require_proven)
    return verdict != "mismatch", detail


def _sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for blk in iter(lambda: f.read(1 << 20), b""):
            h.update(blk)
    return h.hexdigest()


def _dev_mode(x):
    """Assignment semantics of a device entry.  Models may spell it 'mode' (earlier schema) or 'kind' (hv_pipeline schema)."""
    return x.get("mode") or x.get("kind")


def _resource_checks(d, vms, by, err, pre, base_dir):
    """Allocation / conflict / artifact-binding rules (schema fields are optional and default to null).
    Everything here is STATIC: a clean result proves nothing about isolation on a target."""
    p = d.get("platform") or {}
    # host budgets: flat platform.* (hv_pipeline schema) with platform.resources.* (earlier schema) as fallback.
    # NOTE: the flat keys normally EXIST but are null, so a plain dict.get(k, fallback) would never reach the fallback.
    res = p.get("resources") or {}
    host_cpus = p.get("host_cpus") if p.get("host_cpus") is not None else res.get("host_cpus")
    host_mem = p.get("host_memory_mib") if p.get("host_memory_mib") is not None else res.get("host_memory_mib")
    reserve = p.get("host_reserved_memory_mib")
    for nm, val in (("host_cpus", host_cpus), ("host_memory_mib", host_mem)):
        if val is not None and not (_is_int(val) and val >= 1): err.append("platform.%s must be an integer >= 1" % nm)
    if reserve is not None and not (_is_int(reserve) and reserve >= 0): err.append("platform.host_reserved_memory_mib must be an integer >= 0")
    cpu_owner, dev_owner, ranges, total_mem = {}, {}, [], 0
    for v in vms:
        vid, en = v.get("id"), bool(v.get("enabled"))
        vc, aff, mem, devs = v.get("vcpus"), v.get("vcpu_affinity"), v.get("memory"), v.get("devices")
        if vc is not None and not (_is_int(vc) and vc >= 1): err.append("%s.vcpus must be an integer >= 1" % vid)
        if aff is not None:
            if not (isinstance(aff, list) and aff and all(_is_int(a) and a >= 0 for a in aff)): err.append("%s.vcpu_affinity must be a non-empty list of host cpu ids >= 0" % vid)
            else:
                if len(set(aff)) != len(aff): err.append("%s.vcpu_affinity contains duplicate cpu ids" % vid)
                if _is_int(vc) and len(aff) != vc: err.append("%s.vcpu_affinity length %d != vcpus %d (vcpus %d exceeds its affinity set of %d cpus)" % (vid, len(aff), vc, vc, len(aff)))
                if _is_int(host_cpus) and any(a >= host_cpus for a in aff): err.append("%s.vcpu_affinity references a cpu outside the host / outside platform.host_cpus=%d" % (vid, host_cpus))
                if en:
                    for a in aff:
                        if a in cpu_owner and cpu_owner[a] != vid: err.append("host cpu %d is assigned to both %s and %s (safety and non-safety guests must not share cpus)" % (a, cpu_owner[a], vid))
                        cpu_owner.setdefault(a, vid)
        if mem is not None:
            # Two schema revisions coexist: 'base' (hv_pipeline, absolute guest physical address) and 'host_base_mib'
            # (earlier schema, MiB offset on the host).  Either is accepted; 'base' wins when both are present.
            if isinstance(mem, dict) and mem.get("base") is None and _is_int(mem.get("host_base_mib")):
                mem = dict(mem, base=mem["host_base_mib"] * 1048576)
            if not (isinstance(mem, dict) and _is_int(mem.get("size_mib")) and mem["size_mib"] >= 1 and (mem.get("base") is None or (_is_int(mem["base"]) and mem["base"] >= 0))):
                err.append("%s.memory must be {size_mib:int>=1, base:int>=0|null}" % vid)
            elif en:
                total_mem += mem["size_mib"]
                if mem.get("base") is not None:
                    lo, hi = mem["base"], mem["base"] + mem["size_mib"] * 1048576
                    for (o, a, b) in ranges:
                        if lo < b and a < hi: err.append("guest memory of %s overlaps guest memory of %s (overlap)" % (vid, o))
                    ranges.append((vid, lo, hi))
        if devs is not None:
            if not isinstance(devs, list):
                err.append("%s.devices must be a list" % vid)
            elif not all(isinstance(x, dict) and isinstance(x.get("id"), str) and x["id"] for x in devs):
                err.append("%s.devices entries need an id, and either a 'mode' in (passthrough|emulated|shared_readonly) or a 'kind'" % vid)
            else:
                # Two schema revisions coexist: the earlier one describes ASSIGNMENT SEMANTICS via 'mode', the hv_pipeline one
                # describes the device TYPE via 'kind'.  Validate whichever is present; a 'kind'-only entry is treated as exclusively
                # assigned, which is the stricter reading.
                bad = [x["id"] for x in devs if "mode" in x and x.get("mode") not in _DEVICE_MODES]
                if bad: err.append("%s.devices entries need id and mode in (passthrough|emulated|shared_readonly): %s" % (vid, sorted(bad)))
                badk = [x["id"] for x in devs if "mode" not in x and not (isinstance(x.get("kind"), str) and x.get("kind"))]
                if badk: err.append("%s.devices entries need a non-empty 'kind' when no 'mode' is given: %s" % (vid, sorted(badk)))
                ids = [x["id"] for x in devs]
                if len(set(ids)) != len(ids): err.append("%s.devices lists a device twice" % vid)
                if en:
                    for x in devs:
                        # shared devices are not exclusive: sharing them between guests is the point, isolation is not provable from them.
                        if _dev_mode(x) != "shared_readonly":
                            if x["id"] in dev_owner and dev_owner[x["id"]] != vid: err.append("device %s is assigned to both %s and %s (exclusive assignment required)" % (x["id"], dev_owner[x["id"]], vid))
                            dev_owner.setdefault(x["id"], vid)
        if en:
            for t in v.get("depends_on") or []:
                if t in by and not by[t].get("enabled"): err.append("enabled vm %s depends on disabled vm %s" % (vid, t))
        # artifact <-> hash binding (stale / swapped artifacts are rejected, never silently reused)
        for ref_k, sha_k, what in (("qvm_config_ref", "qvm_config_sha256", "qvm config"), ("guest_image_ref", "guest_image_sha256", "guest image")):
            ref, sha = v.get(ref_k), v.get(sha_k)
            if (ref in (None, "")) != (sha in (None, "")):
                err.append("%s: %s and %s must be set together (a reference without its hash is an unbound artifact)" % (vid, ref_k, sha_k))
            elif ref not in (None, ""):
                if not (isinstance(sha, str) and len(sha) == 64 and all(c in "0123456789abcdef" for c in sha)): err.append("%s.%s is not a lowercase sha256" % (vid, sha_k))
                else:
                    fp = ref if os.path.isabs(ref) else os.path.join(base_dir, ref)
                    if not os.path.isfile(fp): err.append("%s: %s %s does not exist (artifact missing)" % (vid, what, ref))
                    elif _sha256_file(fp) != sha: err.append("%s: %s %s does not match its recorded sha256 (STALE or modified artifact)" % (vid, what, ref))
        rd = v.get("readiness")
        if rd is not None:
            b, sv, to = (rd.get("boot_marker"), rd.get("service_marker"), rd.get("timeout_s")) if isinstance(rd, dict) else (None, None, None)
            if not (isinstance(b, str) and b and isinstance(sv, str) and sv):
                err.append("%s.readiness needs non-empty boot_marker and service_marker" % vid)
            elif b == sv:
                err.append("%s.readiness boot_marker and service_marker must differ (boot must not imply service readiness)" % vid)
            elif to is not None and not (_is_int(to) and 1 <= to <= 3600):
                err.append("%s.readiness must be {boot_marker:str, service_marker:str, timeout_s:1..3600}" % vid)
        la = v.get("launch")
        if la is not None:
            a = la.get("argv") if isinstance(la, dict) else None
            if not (isinstance(a, list) and a and all(isinstance(x, str) and x for x in a)):
                err.append("%s.launch.argv must be a non-empty list of non-empty strings" % vid)
        gb = v.get("guest_image_build")
        if gb is not None and not (isinstance(gb, dict) and isinstance(gb.get("command"), list) and gb["command"] and all(isinstance(x, str) for x in gb["command"]) and isinstance(gb.get("output"), str) and gb["output"]):
            err.append("%s.guest_image_build must be {command:[str...], output:str}" % vid)
    if _is_int(host_mem) and total_mem > host_mem - (reserve if _is_int(reserve) else 0):
        err.append("sum of enabled guest memory (%d MiB) exceeds host_memory_mib minus reservation -> exceeds platform.host_memory_mib (%d MiB)" % (total_mem, host_mem - (reserve if _is_int(reserve) else 0)))
    for c in d.get("channels") or []:
        if c.get("transport"):
            m = c.get("message")
            if not (isinstance(m, dict) and _is_int(m.get("version")) and m["version"] >= 1 and _is_int(m.get("max_len")) and 1 <= m["max_len"] <= 65536):
                err.append("channel %s: a resolved transport requires message {version>=1, max_len 1..65536}" % c.get("id"))
            if not (isinstance(c.get("transport_evidence_ref"), str) and c["transport_evidence_ref"]):
                err.append("channel %s: a resolved transport must cite transport_evidence_ref (installed-product documentation); none is assumed" % c.get("id"))


def _check_safety_rules(d, vms, by, safety, err, pre):
    """Safety rules restored from the earlier revision: they constrain what the model is ALLOWED to express, independent of
    whether the allocations are filled in yet."""
    prot = set(_PROTECTIVE_PROCESSES)
    if safety is not None:
        for dv in (safety.get("devices") or []):
            if isinstance(dv, dict) and _dev_mode(dv) == "shared_readonly":
                err.append("safety guest must not use shared devices (%s): isolation not provable" % dv.get("id"))
        if safety.get("enabled") is not True:
            err.append("safety guest must be enabled")
    # protective authority uniqueness at PROCESS level: no non-safety VM may contain a protective process
    for v in vms:
        if v is not safety:
            hit = prot & set((v.get("contains_processes") or []) + (v.get("contains_components") or []))
            if hit:
                err.append("%s contains protective process(es) %s: they belong only to the safety guest" % (v.get("id"), sorted(hit)))


def _check_channels_extended(d, by, safety, err, pre):
    ids = [c.get("id") for c in d.get("channels") or []]
    if len(ids) != len(set(ids)): err.append("duplicate channel ids")
    for c in d.get("channels") or []:
        cid = c.get("id")
        if c.get("kind") != "read_only_observation": err.append("channel %s: only read_only_observation channels are permitted" % cid)
        carried = set(c.get("carries") or [])
        hit = carried & set(_SAFETY_CRITICAL_CARRIES)
        if hit: err.append("channel %s carries safety-critical traffic (%s): safety commands must stay inside the safety guest" % (cid, sorted(hit)))
        env = c.get("envelope")
        if env is None: pre.append("channel %s message envelope (msg_id/version/max_len/stale_after_ms) not defined" % cid)
        else:
            miss = [k for k in _ENVELOPE_KEYS if env.get(k) in (None, "")]
            if miss: err.append("channel %s envelope missing %s" % (cid, ", ".join(miss)))
            else:
                if not (_is_int(env["max_len"]) and env["max_len"] > 0) or not (_is_int(env["stale_after_ms"]) and env["stale_after_ms"] > 0): err.append("channel %s envelope max_len/stale_after_ms must be positive integers" % cid)
        if c.get("status") not in (None, "NOT_DEFINED", "DEFINED_UNVALIDATED"): err.append("channel %s status %r may not claim validation from static configuration" % (cid, c.get("status")))


def model_sha256(d):
    """Identity of the deployment model: sha256 over its canonical JSON (sorted keys, no whitespace)."""
    return hashlib.sha256(json.dumps(d, sort_keys=True, separators=(",", ":")).encode("utf-8")).hexdigest()


def check(d, base_dir=None):
    base_dir = base_dir or REPO
    err, pre = [], []
    vms = d.get("vms") or []
    ids = [v.get("id") for v in vms]
    if len(ids) != len(set(ids)): err.append("duplicate vm ids")
    by = {v.get("id"): v for v in vms}
    auth = [v["id"] for v in vms if v.get("protective_authority")]
    if len(auth) != 1: err.append("exactly one vm must hold protective_authority, found %s" % auth)
    elif by[auth[0]].get("role") != "safety_guest": err.append("protective_authority must belong to the safety_guest, found %s" % auth[0])
    for v in vms:
        for k in ("depends_on", "required_for_protective_operation"):
            for t in v.get(k) or []:
                if t not in by: err.append("%s.%s references unknown vm %s" % (v["id"], k, t))
    # acyclic
    state = {}
    def dfs(n, path):
        if state.get(n) == 1: err.append("dependency cycle: %s" % " -> ".join(path + [n])); return
        if state.get(n) == 2: return
        state[n] = 1
        for t in (by.get(n, {}).get("depends_on") or []):
            if t in by: dfs(t, path + [n])
        state[n] = 2
    for n in by: dfs(n, [])
    safety = by.get(auth[0]) if len(auth) == 1 else None
    if safety:
        for k in ("depends_on", "required_for_protective_operation"):
            for t in safety.get(k) or []:
                if t in by and not by[t].get("protective_authority"): err.append("safety guest %s a non-authority guest (%s): the protective path must not depend on it" % (k, t))
    for c in d.get("channels") or []:
        for e in ("from", "to"):
            if c.get(e) not in by: err.append("channel %s endpoint %s unknown" % (c.get("id"), e))
        if safety and c.get("to") == safety["id"]: err.append("channel %s carries data INTO the safety guest (no control/reverse path allowed)" % c.get("id"))
        if c.get("reverse_path") != "none": err.append("channel %s reverse_path must be 'none'" % c.get("id"))
        if not c.get("transport"): pre.append("channel %s transport unresolved" % c.get("id"))
    stage = d.get("stage")
    if stage == "H0":
        if d.get("stage_evidence"): err.append("stage H0 must not carry stage_evidence")
        if d.get("authorized_isolated") is not False: err.append("stage H0 requires authorized_isolated=false")
    elif stage not in (None, "H0"):
        # A stage above H0 is an AUTHORIZATION claim backed by run ids - never something inferred from complete
        # configuration.  (Regression: with every VM fully allocated, `stage: H1` produced no error at all, so
        # authorization could be claimed by ticking boxes instead of by an owner decision plus evidence.)
        if not d.get("stage_evidence"): err.append("stage %s requires stage_evidence (a stage is never claimed from configuration alone)" % stage)
        if d.get("authorized_isolated") is not True: err.append("stage %s requires authorized_isolated=true" % stage)
    for v in vms:
        if v.get("enabled"):
            miss = [k for k in ("vcpus", "memory", "devices", "qvm_config_ref", "qvm_config_sha256", "guest_image_ref", "guest_image_sha256") if v.get(k) in (None, "")]
            if miss:
                pre.append("%s unallocated: %s" % (v["id"], ", ".join(miss)))
                if stage not in (None, "H0"): err.append("stage %s requires %s to define %s" % (stage, v["id"], ", ".join(miss)))
        if v.get("enabled") and v.get("guest_os") is None and v.get("role") != "development_simulation_guest":
            pre.append("%s guest OS unconfirmed" % v["id"])
    _resource_checks(d, vms, by, err, pre, base_dir)
    _check_safety_rules(d, vms, by, safety, err, pre)
    _check_channels_extended(d, by, safety, err, pre)
    p = d.get("platform") or {}
    for k in ("hardware", "bsp", "licence"):
        if p.get(k) in (None, ""): pre.append("platform.%s not confirmed" % k)
    if "UNSPECIFIED" in str(p.get("qvm_configuration_syntax", "")): pre.append("qvm configuration syntax taken from installed QNX Hypervisor docs: product not installed")
    # This string reports the MODEL's view; it is deliberately not a probe of the SDP (this module is model-only).  It must not
    # claim the product is missing, because that stops being true the moment someone installs it - which is exactly what
    # happened: the Hypervisor was installed and the message kept saying "no installed QNX Hypervisor".
    missing_runtime = [c for c in ("platform.hardware", "platform.bsp", "platform.licence") if p.get(c.split(".")[1]) in (None, "")]
    runtime_why = "no authorized isolated runtime: " + ", ".join(missing_runtime) if missing_runtime else "no authorized isolated runtime: stage/authorization not granted"
    return {"model": "INCONSISTENT" if err else "CONSISTENT", "model_sha256": model_sha256(d), "errors": err, "prerequisites_missing": pre,
            "hypervisor_runtime": "BLOCKED: %s; a VirtualBox-hosted guest is not a hypervisor partition. Whether the Hypervisor "
                                  "product is installed is NOT decided here - see tool/hv_pipeline.py PREREQ_DETECT for that" % runtime_why,
            "scope": "static model check only; not hypervisor verification"}


def main(argv):
    path = argv[0] if argv else DEFAULT
    r = check(json.load(open(path)))
    print(json.dumps(r, indent=1))
    return 1 if r["errors"] else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
