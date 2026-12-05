#!/usr/bin/env python3
"""Facts-only compatibility inspection for a CANDIDATE vm2_observer guest OS (component 14).

It NEVER chooses a guest OS and NEVER writes the model.  It collects what the installed SDP and the current model say, and
reports per requirement: FOUND / NOT_FOUND / MISSING / NOT_GRANTED / UNDECIDED / NOT_CHECKABLE (no SDP).  A candidate is at best
'EVIDENCE_COMPLETE_PENDING_OWNER_DECISION' - 'SUPPORTED' is a vendor statement this tool cannot make.  Run it on the machine
that has the SDP:   python tool/hv_observer_guest_check.py --candidate "Ubuntu 22.04 LTS x86_64" [--sdp ~/qnx800] [--json]
"""
import argparse, glob, hashlib, json, os, re, sys
ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
MODEL = os.path.join(ROOT, "config", "pulseguard", "hypervisor_deployment.json")
LINUX_BOOT_WORDS = re.compile(r"\b(bzimage|initrd|initramfs|ovmf|uefi|vmlinuz|kernel\s+cmdline|linux)\b", re.I)
DISPLAY_WORDS = re.compile(r"(gpu|display|vga|framebuffer|fb)", re.I)
def find_sdp(arg):
    # An EXPLICIT path is authoritative: if the caller names an SDP, do not silently substitute a different one.
    # (Falling back here made `--sdp /nonexistent` quietly inspect ~/qnx800, which hid the "no SDP" case.)
    if arg:
        c = os.path.abspath(os.path.expanduser(arg))
        return c if os.path.isdir(c) else None
    for c in (os.environ.get("QNX_BASE"), os.path.expanduser("~/qnx800")):
        if c and os.path.isdir(os.path.expanduser(c)): return os.path.abspath(os.path.expanduser(c))
    return None
def sha(p):
    with open(p, "rb") as f: return hashlib.sha256(f.read()).hexdigest()
def sdp_facts(sdp, arch=None):
    if not sdp: return None
    # vdev device support is ARCH-SPECIFIC (x86_64 ships 16, aarch64le ships 11).  Unioning the architectures
    # invents devices that do not exist for the target VM - the same class of bug as the arch-blind qvm lookup.
    if arch:
        pat = os.path.join(sdp, "target", "qnx", arch, "lib", "dll", "vdev-*.so")
        vd = sorted({os.path.basename(p)[5:-3] for p in glob.glob(pat)})
        arch_used = arch
    else:
        vd = sorted({os.path.basename(p)[5:-3] for p in glob.glob(os.path.join(sdp, "target", "qnx", "*", "lib", "dll", "vdev-*.so"))})
        arch_used = "ALL (unfiltered)"

    tpl = sorted(glob.glob(os.path.join(sdp, "host", "common", "mkqnximage", "inputs", "qvmconf-*")))
    linux_in_tpl = {}
    for t in tpl:
        try: hits = sorted({m.group(0).lower() for m in LINUX_BOOT_WORDS.finditer(open(t, errors="replace").read())})
        except OSError: hits = []
        if hits: linux_in_tpl[os.path.relpath(t, sdp)] = hits
    docs = []
    for pat in ("docs", "doc", "documentation"):
        for dp, _, fs in os.walk(os.path.join(sdp, pat)):
            for f in fs:
                if "hyp" in (dp + f).lower() and f.lower().endswith((".html", ".htm", ".txt", ".md", ".xml")): docs.append(os.path.join(dp, f))
    doc_hits = {}
    for p in docs[:400]:
        try: s = open(p, errors="replace").read(400000)
        except OSError: continue
        k = {w for w in ("ubuntu", "linux guest", "linux") if w in s.lower()}
        if k: doc_hits[os.path.relpath(p, sdp)] = sorted(k)
    bsp = sorted(os.path.basename(p) for p in glob.glob(os.path.join(sdp, "bsp", "BSP_*")))
    return {"vdev_kinds": vd, "vdev_arch": arch_used, "vendor_templates": [os.path.relpath(t, sdp) for t in tpl],
            "linux_words_in_vendor_templates": linux_in_tpl,
            "docs_scanned": len(docs), "docs_mentioning_linux_or_ubuntu": doc_hits, "bsp_dirs": bsp}
def model_facts(model, cfg_dir):
    vms = {v["id"]: v for v in model.get("vms", [])}; ob = vms.get("vm2_observer", {})
    ch = [c for c in model.get("channels", []) if c.get("to") == "vm2_observer"]
    cfg = os.path.join(cfg_dir, "vm2_observer.qvmconf"); text = open(cfg).read() if os.path.isfile(cfg) else ""
    loads = re.findall(r"^\s*load\s+(\S+)", text, re.M)
    return {"observer_present": bool(ob), "role": ob.get("role"), "guest_os": ob.get("guest_os"), "protective_authority": ob.get("protective_authority"),
            "device_kinds": [d.get("kind") for d in (ob.get("devices") or [])], "vcpus": ob.get("vcpus"), "memory_mib": (ob.get("memory") or {}).get("size_mib"),
            "channel_reverse_path": [c.get("reverse_path") for c in ch], "channel_kind": [c.get("kind") for c in ch], "channel_transport": [c.get("transport") for c in ch],
            "qvmconf_present": bool(text), "qvmconf_load_lines": loads, "qvmconf_has_virtio_blk": "virtio-blk" in re.sub(r"(?m)^\s*#.*$", "", text),
            "qvmconf_has_virtio_net_or_peer": bool(re.search(r"vdev\s+(virtio-net|peer)|vdevpeer", re.sub(r"(?m)^\s*#.*$", "", text)))}
def evaluate(sf, mf, candidate):
    R = []
    def add(i, req, st, ev): R.append({"id": i, "requirement": req, "status": st, "evidence": ev})
    nc = "NOT_CHECKABLE (no SDP)"
    add("R1", "installed docs state %s (or Linux guests) as a supported guest" % candidate,
        nc if sf is None else ("FOUND_TEXT_NEEDS_HUMAN_READING" if sf["docs_mentioning_linux_or_ubuntu"] else "NOT_FOUND"),
        None if sf is None else sf["docs_mentioning_linux_or_ubuntu"] or "no installed document mentions Linux/Ubuntu (%d scanned)" % sf["docs_scanned"])
    add("R2", "a Linux boot method exists in the vendor qvm template (kernel/initrd/UEFI)",
        nc if sf is None else ("FOUND" if sf["linux_words_in_vendor_templates"] else "NOT_FOUND"),
        None if sf is None else sf["linux_words_in_vendor_templates"] or "vendor qvmconf templates only describe loading a QNX IFS; provenance gate would reject unknown keywords")
    add("R3", "observer is granted a block device (root filesystem) or an initramfs-only boot is accepted",
        "NOT_GRANTED" if "virtio-blk" not in mf["device_kinds"] else "OK", {"observer_devices": mf["device_kinds"], "note": "the allocation approval is write-once: granting a device is a new, deliberate owner decision, not a re-apply"})
    add("R4", "a display-class virtual device is installed if the Godot Cockpit must render INSIDE the observer",
        nc if sf is None else ("FOUND" if any(DISPLAY_WORDS.search(k) for k in sf["vdev_kinds"]) else "MISSING"), None if sf is None else {"installed_vdev_kinds": sf["vdev_kinds"]})
    add("R5", "observer stays non-authoritative: no protective authority, read-only channel, no reverse path, no net/peer vdev",
        "OK" if (mf["protective_authority"] is False and mf["channel_reverse_path"] and all(x == "none" for x in mf["channel_reverse_path"])
                 and all(k == "read_only_observation" for k in mf["channel_kind"]) and not mf["qvmconf_has_virtio_net_or_peer"]) else "VIOLATION_OR_UNVERIFIED", mf)
    add("R6", "safety->observer transport is chosen", "UNDECIDED" if not any(mf["channel_transport"]) else "OK", mf["channel_transport"])
    add("R7", "the observer config loads what the candidate needs", "MISMATCH" if mf["qvmconf_load_lines"] and all(l.endswith("ifs.bin") for l in mf["qvmconf_load_lines"]) else "UNKNOWN",
        {"load_lines": mf["qvmconf_load_lines"], "note": "a QNX IFS loader; a Linux kernel/initrd would need other stanzas"})
    ok = {"OK", "FOUND", "FOUND_TEXT_NEEDS_HUMAN_READING"}
    complete = all(r["status"] in ok for r in R if r["id"] in ("R1", "R2", "R3", "R5", "R6")) and R[6]["status"] != "MISMATCH"
    return R, ("EVIDENCE_COMPLETE_PENDING_OWNER_DECISION" if complete else "NOT_ESTABLISHED")
def run(candidate, sdp_arg=None, model_path=MODEL, cfg_dir=None, arch=None):
    with open(model_path) as f: model = json.load(f)
    sdp = find_sdp(sdp_arg); before = sha(model_path)
    # default the vdev filter to the MODEL's target arch, not "whatever is installed anywhere"
    arch = arch or (model.get("platform") or {}).get("target_arch")
    mf = model_facts(model, cfg_dir or os.path.join(ROOT, "build", "guest_configs")); sf = sdp_facts(sdp, arch); R, verdict = evaluate(sf, mf, candidate)
    assert sha(model_path) == before   # this tool never writes the model
    return {"candidate": candidate, "sdp": sdp, "target_arch": arch, "compatibility": verdict,
            "guest_os_decision": "NOT_MADE_BY_THIS_TOOL", "requirements": R, "sdp_facts": sf, "model_sha256": before}
def main():
    ap = argparse.ArgumentParser(); ap.add_argument("--candidate", default="Ubuntu 22.04 LTS x86_64"); ap.add_argument("--sdp")
    ap.add_argument("--arch", help="target arch for the vdev inventory (default: the model's platform.target_arch)")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args(); r = run(a.candidate, a.sdp, arch=a.arch)
    if a.json: print(json.dumps(r, indent=1)); return 0
    print("candidate:", r["candidate"], "| SDP:", r["sdp"] or "none", "| vdev arch:", r["target_arch"])
    print("compatibility:", r["compatibility"], "| guest_os decision:", r["guest_os_decision"])
    for q in r["requirements"]: print("  %-3s %-34s %s" % (q["id"], q["status"], q["requirement"]))
    return 0
if __name__ == "__main__": sys.exit(main())
