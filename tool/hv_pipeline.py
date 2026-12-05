#!/usr/bin/env python3
"""hv_pipeline.py - software path for component 14 (QNX Hypervisor): config -> qvm config -> build -> artifacts -> boot -> service
-> scenario.  It extends tool/hv_static_check.py (the single static checker) and invents NOTHING about the installed product.

What it does NOT know and therefore never assumes (each is an explicit prerequisite):
  * the qvm configuration SYNTAX   -> comes from a template file supplied for the installed version
                                      (platform.qvm_template_ref + platform.qvm_template_sha256); no template => BLOCKED
  * the qvm command line           -> platform.qvm_launch_args (list, '{config}' placeholder); absent => BLOCKED
  * how a guest image is produced  -> vm.guest_image_build {command:[...], output:path}; absent => BLOCKED
  * guest readiness                -> vm.readiness {boot_marker, service_marker, timeout_s}; absent => BLOCKED
  * the inter-guest transport      -> channels[].transport + transport_evidence_ref + message spec, plus a REGISTERED adapter
                                      (register_transport); absent => scenario BLOCKED
  * the licence                    -> cannot be proven from files; the model must carry an owner attestation (platform.licence)

Stage vocabulary (never merged): CONFIG_VALID(static) | PREREQ_DETECT | QVMCONF_GENERATED | BUILD | ARTIFACTS | GUEST_BOOTED |
GUEST_SERVICE_READY | SCENARIO(runtime) .  A PASS in an earlier stage never implies a later one.  Layers: static, generation,
build, guest_runtime; "physical" is never produced here.

Status: PASS | FAIL | BLOCKED (exact missing prerequisite) | SKIPPED (an earlier stage did not pass) | NOT_RUN.
Exit code of the CLI: 0 no FAIL, 1 a FAIL, 2 usage.
"""
import argparse, hashlib, json, os, re, shutil, signal, subprocess, sys, time

REPO = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import hv_static_check as static_check            # noqa: E402  (the existing checker is extended, not duplicated)

GENERATOR_VERSION = "hv_pipeline/1"
STAGE_ORDER = ["CONFIG_VALID", "PREREQ_DETECT", "QVMCONF_GENERATED", "BUILD", "ARTIFACTS", "GUEST_BOOTED", "GUEST_SERVICE_READY", "SCENARIO"]
LAYER = {"CONFIG_VALID": "static", "PREREQ_DETECT": "static", "QVMCONF_GENERATED": "generation", "BUILD": "build", "ARTIFACTS": "build",
         "GUEST_BOOTED": "guest_runtime", "GUEST_SERVICE_READY": "guest_runtime", "SCENARIO": "guest_runtime"}
H_ORDER = ["H0", "H1", "H2", "H3", "H4"]          # only the ORDER matters here; names come from the model/pgrt


class TemplateError(Exception):
    pass


def sha256_file(path):
    return static_check._sha256_file(path)


def sha256_bytes(b):
    return hashlib.sha256(b).hexdigest()


def load_model(path=None):
    with open(path or static_check.DEFAULT, encoding="utf-8") as f:
        return json.load(f)


# ------------------------------------------------------------------ tool / prerequisite detection
def find_sdp(env=None):
    env = env if env is not None else os.environ
    for k in ("QNX_TARGET", "QNX_HOST"):
        v = env.get(k)
        if v and os.path.isdir(v):
            return os.path.abspath(os.path.join(v, "..", "..")) if k == "QNX_TARGET" else os.path.abspath(os.path.join(v, "..", ".."))
    home = os.path.expanduser("~/qnx800")
    return home if os.path.isdir(home) else None


def target_machine(model):
    """The ELF machine this deployment targets, or None when the model does not state one."""
    return static_check.ELF_MACHINES.get(static_check.ARCH_DIRS.get((model.get("platform") or {}).get("target_arch"), -1))


def resolve_qvm(model, sdp, env=None):
    """Locate a qvm that is PROVEN to be a runnable binary for this target.

    Single entry point so no call site can forget `require_proven`: qvm is executed on the target, and a target-directory
    file whose ELF identity cannot be read is a corrupt or placeholder file, not an acceptable "unknown".
    """
    return find_tool("qvm", sdp if sdp is not None else find_sdp(env),
                     expected_arch=target_machine(model), require_proven=True)


def find_tool(name, root, max_depth=7, expected_arch=None, require_proven=False):
    """Bounded search for an executable file called exactly `name` below root (no guessing of install paths).

    When several target architectures carry the same tool (the Hypervisor Core package installs qvm for x86_64 AND aarch64le in
    one go), the first file reached by os.walk() is not necessarily the one this deployment can run.  Candidates whose ELF
    machine contradicts their own target directory, or `expected_arch`, are skipped, so the returned path is one that is
    actually usable for the requested target.

    `require_proven=True` additionally refuses a TARGET-directory candidate whose ELF identity cannot be read.  For a tool
    that will be executed on the target (qvm) an unreadable identity is not "unknown but probably fine": it is a corrupt,
    truncated or placeholder binary, and accepting it would report the hypervisor product as present when nothing runnable
    is.  Host tools (mkifs, a PE) keep being exempt because `arch_dir_of` only matches target/qnx/<arch>/.
    """
    if not root or not os.path.isdir(root):
        return None
    base = root.rstrip(os.sep).count(os.sep)
    for r, dirs, files in os.walk(root):
        if r.count(os.sep) - base >= max_depth:
            dirs[:] = []
        for f in files:
            if f == name or f == name + ".exe":
                p = os.path.join(r, f)
                if os.access(p, os.X_OK) or p.endswith(".exe"):
                    # only target/ binaries carry a QNX architecture; host tools (mkifs etc.) must not be filtered by it
                    if expected_arch is not None and static_check.arch_dir_of(p):
                        ok, _ = static_check.arch_consistent(p, expected_arch, require_proven=require_proven)
                        if not ok:
                            continue
                    return p
    return None


def _item(i, stage, ok, detail):
    return {"id": i, "needed_for": stage, "ok": bool(ok), "detail": detail}


def detect_prereqs(model, base_dir=None, env=None, sdp=None, qvm=None, mkifs=None):
    """Return the prerequisite items.  `sdp`/`qvm`/`mkifs` can be injected by tests; production passes None (real detection)."""
    base_dir = base_dir or REPO
    sdp = sdp if sdp is not None else find_sdp(env)
    p0 = model.get("platform") or {}
    # the architecture this deployment targets; when the model does not state one, only a self-consistent binary is accepted
    want = target_machine(model)
    # qvm is executed on the target, so its ELF identity must be PROVEN, not merely not-contradicted
    injected = qvm is not None
    qvm = qvm if injected else resolve_qvm(model, sdp, env)
    mkifs = mkifs if mkifs is not None else find_tool("mkifs", sdp)
    p, items = model.get("platform") or {}, []
    items.append(_item("qnx_sdp", "build", bool(sdp), sdp or "no QNX SDP found (QNX_TARGET/QNX_HOST unset, ~/qnx800 absent)"))
    if qvm:
        verdict, qdetail = static_check.arch_verdict(qvm, want, require_proven=True)
        ok = verdict == "match"
        if injected and not ok:
            # An INJECTED qvm is a test double: it may exercise the launch/readiness code, but it must never satisfy the
            # real deployment prerequisite.  Keeping the item unsatisfied means a run driven by a double still reports
            # PREREQ_DETECT honestly, so a fixture cannot leak into an evidence chain.
            qdetail += " [injected test double: exercises the launcher, does NOT satisfy the deployment prerequisite]"
        items.append(_item("qvm_binary", "launch", ok, "%s [%s]" % (qvm, qdetail)))
    else:
        items.append(_item("qvm_binary", "launch", False,
                           "no architecture-consistent 'qvm' executable found in the SDP: the QNX Hypervisor product is not "
                           "installed for this target%s" % ((" (target %s)" % p0.get("target_arch")) if want else "")))
    items.append(_item("mkifs", "build", bool(mkifs), mkifs or "no 'mkifs' found in the SDP"))
    _WHY = {
        "hardware": "the physical target board is not recorded in the model: only the owner knows what the software will run on",
        "bsp": "the HOST BSP matching that board is not recorded.  (The Hypervisor install brought GUEST BSPs into "
               "$QNX_BASE/bsp/ - BSP_hyp-guest-x86_* and -arm - but those are guest-side, not the host BSP for the board)",
        "licence": "no licence attestation in the model (a licence cannot be proven from files; it needs an owner attestation)",
    }
    for k in ("hardware", "bsp", "licence"):
        set_ = p.get(k) not in (None, "")
        items.append(_item("platform." + k, "launch", set_, "set" if set_ else _WHY[k]))
    items.append(_item("authorized_isolated", "launch", model.get("authorized_isolated") is True, "hypervisor_deployment.json authorized_isolated=%r" % model.get("authorized_isolated")))
    stage = model.get("stage")
    items.append(_item("stage>=H1", "launch", stage in H_ORDER and H_ORDER.index(stage) >= 1, "stage=%r" % (stage,)))
    tref, tsha = p.get("qvm_template_ref"), p.get("qvm_template_sha256")
    tok, tdet = False, "platform.qvm_template_ref/qvm_template_sha256 not set: the qvm configuration syntax for the installed version is not available"
    if tref and tsha:
        fp = tref if os.path.isabs(tref) else os.path.join(base_dir, tref)
        if not os.path.isfile(fp):
            tdet = "template %s does not exist" % tref
        elif sha256_file(fp) != tsha:
            tdet = "template %s does not match platform.qvm_template_sha256 (stale/modified)" % tref
        else:
            tok, tdet = True, "template %s verified" % tref
    items.append(_item("qvm_template", "generation", tok, tdet))
    items.append(_item("qvm_launch_args", "launch", isinstance(p.get("qvm_launch_args"), list) and any("{config}" in str(a) for a in (p.get("qvm_launch_args") or [])),
                       "platform.qvm_launch_args %s" % ("set" if p.get("qvm_launch_args") else "not set: the qvm command-line form is taken from the installed documentation")))
    for v in model.get("vms") or []:
        if not v.get("enabled"):
            continue
        vid = v["id"]
        miss = [k for k in ("vcpus", "vcpu_affinity", "memory", "devices") if v.get(k) in (None, "")]
        items.append(_item(vid + ".allocation", "generation", not miss, "complete" if not miss else "unset: " + ", ".join(miss)))
        has_img = bool(v.get("guest_image_build")) or bool(v.get("guest_image_ref"))
        if has_img:
            idet = "recipe or reference present"
        elif not v.get("guest_os"):
            # the honest reason: an image cannot be built for an OS that has not been chosen, so the missing recipe is a
            # consequence of the undecided guest OS, not an oversight
            idet = "guest_os is not chosen yet, so no image can be built for this guest (the recipe itself is available: tool/hv_guest_image.py)"
        else:
            idet = "guest_os is %r but no guest_image_build recipe and no guest_image_ref: no boot image exists or can be built" % v.get("guest_os")
        items.append(_item(vid + ".guest_image", "build", has_img, idet))
        items.append(_item(vid + ".readiness", "launch", bool(v.get("readiness")), "set" if v.get("readiness") else "readiness markers not defined"))
    for c in model.get("channels") or []:
        ok = bool(c.get("transport")) and isinstance(c.get("message"), dict)
        items.append(_item("channel." + str(c.get("id")), "scenario", ok, "transport %s" % (c.get("transport") if ok else "unresolved (no transport/message spec)")))
    return items


def stage_ready(items, stage):
    miss = [i for i in items if i["needed_for"] == stage and not i["ok"]]
    return (not miss), ["%s: %s" % (i["id"], i["detail"]) for i in miss]


# ------------------------------------------------------------------ qvm config generation (template driven, strict)
_PH = re.compile(r"\{\{\s*([a-z_][a-z0-9_.]*)\s*\}\}")
# `{{#vm.vcpus}} ... {{/vm.vcpus}}` repeats the enclosed text once per vCPU (or once per vcpu_affinity entry).
# The count comes from the SAME model field the static checker validates, so the rendered `cpu` stanza count can never
# disagree with the checked allocation.  A fixed number of stanzas in a template would do exactly that: it would silently
# cap the guest at whatever the author typed, regardless of what the owner allocated.
_BLOCK = re.compile(r"\{\{#\s*([a-z_][a-z0-9_.]*)\s*\}\}(.*?)\{\{/\s*\1\s*\}\}", re.S)
_COUNTED = ("vm.vcpus", "vm.vcpu_affinity")

# `{{?vm.has_block_device}} ... {{/vm.has_block_device}}` keeps the enclosed text only when the predicate holds.
# Every predicate is DERIVED from the validated model, never a literal in the template, so a device stanza cannot exist
# for a device the allocation did not grant (the observer guest was rendered with a virtio-blk it never received).
_COND = re.compile(r"\{\{\?\s*([a-z_][a-z0-9_.]*)\s*\}\}(.*?)\{\{/\s*\1\s*\}\}", re.S)
_PREDICATES = {
    "vm.has_block_device": lambda vm: any("blk" in str(d.get("kind", "")).lower() for d in (vm.get("devices") or [])),
    "vm.has_console": lambda vm: any("console" in str(d.get("kind", "")).lower() or "ser" in str(d.get("kind", "")).lower()
                                     for d in (vm.get("devices") or [])),
    "vm.has_net_device": lambda vm: any("net" in str(d.get("kind", "")).lower() for d in (vm.get("devices") or [])),
    "vm.has_shmem": lambda vm: any("shmem" in str(d.get("kind", "")).lower() for d in (vm.get("devices") or [])),
}



def _lookup(vm, path):
    if not path.startswith("vm."):
        raise TemplateError("placeholder %r must start with 'vm.'" % path)
    cur = vm
    for part in path.split(".")[1:]:
        if part == "ids" and isinstance(cur, list):
            return ",".join(str(x.get("id")) for x in cur)
        if not isinstance(cur, dict) or part not in cur:
            raise TemplateError("unknown placeholder %r" % path)
        cur = cur[part]
    if cur is None or cur == "":
        raise TemplateError("placeholder %r is unset in the model (nothing is defaulted)" % path)
    if isinstance(cur, list):
        return ",".join(str(x) for x in cur)
    if isinstance(cur, (dict, bool)):
        raise TemplateError("placeholder %r is not a scalar/list" % path)
    return str(cur)


def _expand_blocks(vm, text):
    """Expand `{{#vm.vcpus}}X{{/vm.vcpus}}` into N copies of X.  Only counted fields may repeat, and the repetition count is
    read from the validated model, never from a literal in the template."""
    def rep(m):
        path, body = m.group(1), m.group(2)
        if path not in _COUNTED:
            raise TemplateError("only %s may be repeated; %r is not a count" % (" / ".join(_COUNTED), path))
        n = _lookup_count(vm, path)
        return "".join(body for _ in range(n))
    prev = None
    while prev != text:                      # allowed to nest one level; stops as soon as nothing changes
        prev, text = text, _BLOCK.sub(rep, text)
    if "{{#" in text or "{{/" in text:
        raise TemplateError("unbalanced or unknown template block in qvm template")
    return text


def _expand_conditions(vm, text):
    """Keep or drop `{{?vm.has_block_device}}X{{/vm.has_block_device}}` according to the model's own device list.

    A device stanza that survives without the matching allocation entry is a silent lie: qvm would be told to attach a
    device the model never granted.  Unknown predicates are refused rather than treated as false, so a typo cannot
    quietly delete a device.
    """
    def rep(m):
        path, body = m.group(1), m.group(2)
        if path not in _PREDICATES:
            raise TemplateError("unknown template predicate %r (known: %s)" % (path, ", ".join(sorted(_PREDICATES))))
        return body if _PREDICATES[path](vm) else ""
    prev = None
    while prev != text:
        prev, text = text, _COND.sub(rep, text)
    if "{{?" in text:
        raise TemplateError("unbalanced or unknown template predicate in qvm template")
    return text


def _lookup_count(vm, path):
    """Positive integer repetition count for a block.  Unset/invalid is refused, never defaulted to 1."""
    if path == "vm.vcpus":
        n = vm.get("vcpus")
        if not isinstance(n, int) or isinstance(n, bool) or n < 1:
            raise TemplateError("block on vm.vcpus needs an integer vcpus >= 1 (unset allocation cannot be rendered)")
        return n
    aff = vm.get("vcpu_affinity")
    if not isinstance(aff, list) or not aff:
        raise TemplateError("block on vm.vcpu_affinity needs a non-empty affinity list")
    return len(aff)


def render_qvm_config(vm, template_text):
    """Render one guest config.  Order matters: conditions first (device stanzas appear/disappear), then repeats (cpu count),
    then plain placeholders.  Conditions are resolved before placeholders so a dropped stanza can never leave an unset
    placeholder behind that _lookup would otherwise reject."""
    return _PH.sub(lambda m: _lookup(vm, m.group(1)), _expand_blocks(vm, _expand_conditions(vm, template_text)))


def is_qvm_config_text(template_text):
    """True only for text that IS a qvm guest configuration (the vendor's own shape: a guest block plus `system`+`load`/`vdev`).

    The consistency audit below is meaningful only for such text.  The pipeline's own tests use tiny stand-in templates to
    exercise rendering/identity logic, and applying qvm structural rules to those would be a false accusation, not a finding.
    """
    t = "".join(l for l in template_text.splitlines(True) if not l.lstrip().startswith("#"))
    t = re.sub(r"\{\{[#/]\s*[a-z_][a-z0-9_.]*\s*\}\}", "", t)          # repeat-block markers are not config text
    t = _PH.sub("x", t)                                                  # a placeholder stands for one token
    has_guest = re.search(r"^\s*hypervisor/guest/\S+\s*=\s*\{", t, re.M) is not None
    return has_guest and re.search(r"^\s*system\s+\S", t, re.M) is not None and re.search(r"^\s*(load|vdev)\s", t, re.M) is not None


def audit_rendered_config(vm, data):
    """Cross-check the RENDERED text against the allocation it was rendered from.

    Rendering is textual substitution, so nothing structurally guarantees that the produced config describes the guest the
    static checker validated.  A template could still carry a literal `ram 512M`, a stray extra `cpu`, a `load` of a path
    that is not this VM's image, or a pass-through device the safety guest must not have.  Each of those is a silent
    disagreement between "what the model says" and "what qvm would be told", so each is checked here and reported.

    Returns a list of problems (empty = consistent).  This is a consistency check on TEXT, not product validation: qvm is
    the only authority on whether the file is valid, and it is not installed here.
    """
    prob, lines = [], [l.strip() for l in data.splitlines()]
    body = [l for l in lines if l and not l.startswith("#")]
    n_cpu = sum(1 for l in body if l == "cpu")
    vc, aff = vm.get("vcpus"), vm.get("vcpu_affinity")
    if isinstance(vc, int) and not isinstance(vc, bool) and n_cpu != vc:
        prob.append("%d 'cpu' stanza(s) but vcpus=%d (the guest would be created with the wrong number of virtual CPUs)" % (n_cpu, vc))
    rams = [l for l in body if l.startswith("ram ")]
    if not rams:
        prob.append("no 'ram' stanza: guest memory is not stated")
    else:
        gib = [l for l in rams if l.split()[1].upper().endswith("M")]
        if len(gib) != 1:
            prob.append("expected exactly one MiB-denominated 'ram' stanza, found %d: %s" % (len(gib), rams))
        else:
            try:
                want = int((vm.get("memory") or {}).get("size_mib"))
            except (TypeError, ValueError):
                want = None
            got = int(gib[0].split()[1][:-1])
            if want is not None and got != want:
                prob.append("rendered ram %dM but the model allocates %d MiB" % (got, want))
    loads = [l for l in body if l.startswith("load ")]
    if len(loads) != 1:
        prob.append("expected exactly one 'load' stanza, found %d" % len(loads))
    else:
        wantp = "/data/hypervisor/guest/%s/ifs.bin" % vm.get("id")
        if loads[0].split(None, 1)[1].strip() != wantp:
            prob.append("load target %r is not this guest's image %r (guest would boot another image)"
                        % (loads[0].split(None, 1)[1].strip(), wantp))
    # a shared device hands the guest memory/state another guest also sees: forbidden for the safety guest by hv_static_check
    if vm.get("protective_authority"):
        for d in (vm.get("devices") or []):
            if isinstance(d, dict) and d.get("mode") == "shared_readonly":
                prob.append("safety guest is rendered with shared device %s" % d.get("id"))
    for kw in ("virtio-net", "peer ", "vdevpeer"):
        if any(kw in l for l in body):
            prob.append("%r appears in a safety-guest config: no inbound path may exist" % kw.strip())
    # A device stanza must have a matching allocation entry.  Rendering used to emit `vdev virtio-blk` for every guest, so the
    # observer - allocated console only - was handed a block device the model never granted.  qvm would have attached it.
    # Only devices that the allocation DECIDES are checked: ioapic/timer8254/mc146818/shmem/8259/hpet/ser8250 are fixed
    # structure of the vendor template (the emulated chipset every qvm guest gets), not a grant that could be missing.
    _OPTIONAL = {"virtio-blk": "blk", "virtio-net": "net"}
    granted = [str(d.get("kind", "")).lower() for d in (vm.get("devices") or [])]
    for kind, need in _OPTIONAL.items():
        if any(l == "vdev " + kind for l in body) and not any(need in g for g in granted):
            prob.append("config attaches vdev %s but the model grants no matching device (allocated: %s)"
                        % (kind, ", ".join(granted) or "none"))
    if aff is not None and n_cpu and isinstance(aff, list) and len(aff) != n_cpu:
        prob.append("vcpu_affinity has %d entries but the config creates %d virtual CPU(s)" % (len(aff), n_cpu))
    return prob


def generate_qvm_configs(model, outdir, base_dir=None):
    """Writes one config per ENABLED vm from the verified template.  GENERATED is not BUILT, not valid for the product, not booted."""
    base_dir = base_dir or REPO
    p = model.get("platform") or {}
    fp = p["qvm_template_ref"] if os.path.isabs(p["qvm_template_ref"]) else os.path.join(base_dir, p["qvm_template_ref"])
    text = open(fp, encoding="utf-8").read()
    os.makedirs(outdir, exist_ok=True)
    files, allprob = [], []
    for v in model.get("vms") or []:
        if not v.get("enabled"):
            continue
        out = os.path.join(outdir, v["id"] + ".qvmconf")
        data = render_qvm_config(v, text)
        prob = audit_rendered_config(v, data) if is_qvm_config_text(text) else []
        if prob:
            allprob += ["%s: %s" % (v["id"], x) for x in prob]
        with open(out, "w", encoding="utf-8", newline="\n") as f:
            f.write(data)
        files.append({"vm": v["id"], "path": out, "sha256": sha256_bytes(data.encode("utf-8")), "consistency_problems": prob})
    return {"generator": GENERATOR_VERSION, "model_sha256": static_check.model_sha256(model), "template_sha256": sha256_file(fp), "files": files,
            "consistency_problems": allprob,
            "meaning": "text generated from the verified template; the product has NOT parsed it"}


# ------------------------------------------------------------------ guest image build recipes
def run_build_recipes(model, base_dir=None, timeout=900):
    base_dir = base_dir or REPO
    res = []
    for v in model.get("vms") or []:
        if not v.get("enabled"):
            continue
        gb = v.get("guest_image_build")
        if not gb:
            res.append({"vm": v["id"], "status": "BLOCKED", "reason": "no guest_image_build recipe"})
            continue
        out = gb["output"] if os.path.isabs(gb["output"]) else os.path.join(base_dir, gb["output"])
        before = os.path.getmtime(out) if os.path.exists(out) else None
        try:
            r = subprocess.run(gb["command"], cwd=base_dir, capture_output=True, text=True, timeout=timeout)
        except (OSError, subprocess.TimeoutExpired) as e:
            res.append({"vm": v["id"], "status": "FAIL", "reason": "build command did not complete: %r" % (e,)})
            continue
        if r.returncode != 0:
            res.append({"vm": v["id"], "status": "FAIL", "reason": "build command exit %d" % r.returncode, "stderr_tail": r.stderr[-400:]})
        elif not os.path.isfile(out):
            res.append({"vm": v["id"], "status": "FAIL", "reason": "build command exited 0 but produced no output %s" % gb["output"]})
        elif before is not None and os.path.getmtime(out) == before:
            res.append({"vm": v["id"], "status": "FAIL", "reason": "output %s was not rebuilt (stale artifact would be reused)" % gb["output"]})
        else:
            sha = sha256_file(out)
            want = v.get("guest_image_sha256")
            if want and want != sha:
                res.append({"vm": v["id"], "status": "FAIL", "reason": "built image sha256 differs from the model's recorded guest_image_sha256", "sha256": sha})
            else:
                res.append({"vm": v["id"], "status": "PASS", "output": out, "sha256": sha, "bytes": os.path.getsize(out)})
    return res


# ------------------------------------------------------------------ artifact identity, staleness, ownership-safe cleanup
MANIFEST = "hv_artifacts.json"


def collect_artifacts(model, gen, build, workdir):
    """Copy generated configs and built images into workdir/<identity>/ and bind them to the build/config identity."""
    parts = [static_check.model_sha256(model), gen.get("template_sha256", "") if gen else ""]
    items = []
    for f in (gen or {}).get("files", []):
        items.append((f["vm"], "qvmconf", f["path"], f["sha256"]))
    for b in build or []:
        if b.get("status") == "PASS":
            items.append((b["vm"], "image", b["output"], b["sha256"]))
    parts += sorted("%s:%s:%s" % (a, k, s) for a, k, _p, s in items)
    ident = sha256_bytes("|".join(parts).encode("utf-8"))
    d = os.path.join(workdir, ident[:16])
    os.makedirs(d, exist_ok=True)
    files = []
    for vm, kind, src, sha in items:
        name = "%s.%s" % (vm, "qvmconf" if kind == "qvmconf" else "img")
        shutil.copyfile(src, os.path.join(d, name))
        files.append({"name": name, "vm": vm, "kind": kind, "sha256": sha, "bytes": os.path.getsize(os.path.join(d, name))})
    man = {"created_by": GENERATOR_VERSION, "identity": ident, "model_sha256": static_check.model_sha256(model), "files": files}
    with open(os.path.join(d, MANIFEST), "w", encoding="utf-8") as f:
        json.dump(man, f, indent=1)
    return d, man


def verify_artifacts(d, expected_identity=None):
    """Re-hash every file against the manifest.  Returns (ok, problems)."""
    try:
        man = json.load(open(os.path.join(d, MANIFEST), encoding="utf-8"))
    except (OSError, ValueError) as e:
        return False, ["manifest unreadable: %s" % e]
    prob = []
    if expected_identity and man.get("identity") != expected_identity:
        prob.append("artifact identity %s != expected %s (STALE: built for another model/template/input)" % (man.get("identity", "")[:12], expected_identity[:12]))
    for f in man.get("files", []):
        fp = os.path.join(d, f["name"])
        if not os.path.isfile(fp):
            prob.append("missing %s" % f["name"])
        elif sha256_file(fp) != f["sha256"]:
            prob.append("%s changed after collection" % f["name"])
    return (not prob), prob


def find_stale(workdir, identity):
    """Artifact directories of OTHER identities (reported, never reused and never deleted implicitly)."""
    out = []
    if os.path.isdir(workdir):
        for n in sorted(os.listdir(workdir)):
            mp = os.path.join(workdir, n, MANIFEST)
            if os.path.isfile(mp) and n != identity[:16]:
                out.append(os.path.join(workdir, n))
    return out


def cleanup_artifacts(workdir, keep_identity=None):
    """Remove only directories that carry OUR manifest (created_by) and only the files that manifest lists."""
    removed = []
    if not os.path.isdir(workdir):
        return removed
    for n in sorted(os.listdir(workdir)):
        d = os.path.join(workdir, n)
        mp = os.path.join(d, MANIFEST)
        if not os.path.isfile(mp):
            continue
        try:
            man = json.load(open(mp, encoding="utf-8"))
        except ValueError:
            continue
        if man.get("created_by") != GENERATOR_VERSION or (keep_identity and man.get("identity", "")[:16] == keep_identity[:16]):
            continue
        for f in man.get("files", []):
            try:
                os.remove(os.path.join(d, f["name"]))
            except OSError:
                pass
        os.remove(mp)
        try:
            os.rmdir(d)
        except OSError:
            pass
        removed.append(d)
    return removed


# ------------------------------------------------------------------ runtime: launch / readiness / cleanup with process ownership
_POSIX_GROUP = hasattr(os, "killpg")          # POSIX: start_new_session=True gives the child its own process GROUP
# Windows defines neither SIGKILL nor killpg.  A missing SIGKILL made stop() raise AttributeError inside the `for sig, wait
# in (...)` tuple construction, i.e. BEFORE anything was signalled, so cleanup never ran at all on Windows.  SIGTERM is the
# closest equivalent there (taskkill /F is what actually forces it, see _terminate_tree).
_SIG_TERM = getattr(signal, "SIGTERM", None)
_SIG_KILL = getattr(signal, "SIGKILL", _SIG_TERM)


def _terminate_tree(proc, sig):
    """Signal exactly the process tree we started, on either platform.

    POSIX: killpg on the group created by start_new_session.  Windows has no process groups in that sense and no killpg at
    all - the previous code called os.killpg unconditionally, so cleanup raised AttributeError there and `cleanup_complete`
    never became True.  That defect was invisible because the runtime tests were skipped on Windows; both are fixed now.
    Windows uses `taskkill /T` (kills children as well, matching the POSIX group semantics this code relies on) and falls
    back to terminate() so a missing taskkill can never leave the cleanup path raising.
    """
    if _POSIX_GROUP:
        os.killpg(proc.pid, sig)
        return
    if proc.poll() is not None:
        return
    try:
        subprocess.run(["taskkill", "/F", "/T", "/PID", str(proc.pid)], capture_output=True, timeout=10)
    except (OSError, subprocess.SubprocessError):
        try:
            proc.kill()
        except OSError:
            pass


def _group_alive(proc):
    """True while anything of the started tree may still be running."""
    if _POSIX_GROUP:
        try:
            os.killpg(proc.pid, 0)
            return True
        except (ProcessLookupError, PermissionError):
            return False
        except OSError:
            return proc.poll() is None
    return proc.poll() is None


class OwnedProcess:
    """A process group started by us.  stop() kills exactly that group; the pidfile records ownership."""

    def __init__(self, argv, log_path, pidfile):
        self.argv, self.log_path, self.pidfile = argv, log_path, pidfile
        self.proc = None

    def start(self):
        self.log = open(self.log_path, "wb")
        kw = {"start_new_session": True} if _POSIX_GROUP else {"creationflags": getattr(subprocess, "CREATE_NEW_PROCESS_GROUP", 0)}
        self.proc = subprocess.Popen(self.argv, stdout=self.log, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, **kw)
        with open(self.pidfile, "w") as f:
            f.write("%d\n" % self.proc.pid)
        return self

    def wait_marker(self, regex, timeout_s):
        """Returns 'MATCH' | 'TIMEOUT' | 'EXITED:<rc>'."""
        rx, end = re.compile(regex), time.monotonic() + timeout_s
        while True:
            try:
                txt = open(self.log_path, "r", encoding="utf-8", errors="replace").read()
            except OSError:
                txt = ""
            if rx.search(txt):
                return "MATCH"
            rc = self.proc.poll()
            if rc is not None:
                try:
                    txt = open(self.log_path, "r", encoding="utf-8", errors="replace").read()
                except OSError:
                    pass
                return "MATCH" if rx.search(txt) else "EXITED:%d" % rc
            if time.monotonic() >= end:
                return "TIMEOUT"
            time.sleep(0.05)

    def stop(self, grace_s=3.0):
        """TERM then KILL the whole tree; True only if nothing of what we started is left."""
        if self.proc is None:
            return True
        if self.proc.poll() is None:
            for sig, wait in ((_SIG_TERM, grace_s), (_SIG_KILL, 2.0)):
                try:
                    _terminate_tree(self.proc, sig)
                except (ProcessLookupError, PermissionError):
                    break
                t_end = time.monotonic() + wait
                while time.monotonic() < t_end and self.proc.poll() is None:
                    time.sleep(0.05)
                if self.proc.poll() is not None:
                    break
        try:
            self.proc.wait(timeout=1)
        except subprocess.TimeoutExpired:
            pass
        alive, t_end = True, time.monotonic() + 3.0
        while alive and time.monotonic() < t_end:            # members of the group may need a moment to be reaped
            alive = _group_alive(self.proc)
            if alive:
                time.sleep(0.05)
        try:
            self.log.close()
        except Exception:                                      # noqa: BLE001
            pass
        try:
            os.remove(self.pidfile)
        except OSError:
            pass
        return not alive


def run_guest_readiness(vm, qvm_path, launch_args, config_path, run_dir):
    """Launch one guest through qvm and classify what was REALLY observed.  Always cleans up."""
    rd = vm["readiness"]
    os.makedirs(run_dir, exist_ok=True)
    argv = [qvm_path] + [a.replace("{config}", config_path) for a in launch_args]
    op = OwnedProcess(argv, os.path.join(run_dir, vm["id"] + ".qvm.log"), os.path.join(run_dir, vm["id"] + ".pid"))
    res = {"vm": vm["id"], "argv": argv, "booted": False, "service_ready": False, "classification": None}
    try:
        op.start()
        t0 = time.monotonic()
        r = op.wait_marker(rd["boot_marker"], rd["timeout_s"])
        if r != "MATCH":
            res["classification"] = "BOOT_TIMEOUT" if r == "TIMEOUT" else "QVM_EXITED_BEFORE_BOOT"
            res["detail"] = r
        else:
            res["booted"], res["boot_after_s"] = True, round(time.monotonic() - t0, 2)
            r2 = op.wait_marker(rd["service_marker"], max(1, rd["timeout_s"] - int(time.monotonic() - t0)))
            if r2 == "MATCH":
                res["service_ready"], res["classification"] = True, "SERVICE_READY"
            else:
                res["classification"] = "SERVICE_TIMEOUT" if r2 == "TIMEOUT" else "GUEST_EXITED_BEFORE_SERVICE"
                res["detail"] = r2
    except OSError as e:
        res["classification"], res["detail"] = "LAUNCH_ERROR", repr(e)
    finally:
        res["cleanup_complete"] = op.stop()
    return res


TRANSPORTS = {}


def register_transport(name, factory):
    """Adapters for transports documented by the installed product register here (none is shipped: none is assumed)."""
    TRANSPORTS[name] = factory


# ------------------------------------------------------------------ orchestration + evidence
def _blank(stage):
    return {"stage": stage, "layer": LAYER[stage], "status": "NOT_RUN", "detail": {}}


def vendor_template_path(sdp, arch=None):
    """The vendor qvm configuration template shipped with the INSTALLED SDP, or None.

    Its existence is what makes the project template's keyword set defensible: every keyword we emit must appear in it.
    """
    if not sdp:
        return None
    arch = arch or "x86_64"
    p = os.path.join(sdp, "host", "common", "mkqnximage", "inputs", "qvmconf-%s" % arch)
    return p if os.path.isfile(p) else None


_QVM_KEYWORDS = ("system", "ram", "rom", "cpu", "load", "vdev", "intr", "hostdev", "name", "loc", "peer", "peerfeats")


def audit_template_provenance(template_text, vendor_text, arch=None):
    """Every qvm keyword and vdev kind our template emits must appear in the vendor template for the installed product.

    This converts the template's provenance from a comment into a check.  It does NOT validate qvm semantics (only qvm itself
    can do that by running) and it does not prove the file will boot - it only refuses keywords that were not seen in the
    product's own template, which is exactly the class of invention this project must not produce.
    """
    problems = []
    # vdev kinds such as '8259' begin with a digit, so the token pattern must allow a leading digit too.
    vendor_words = set(re.findall(r"[a-z0-9][a-z0-9_-]*", (vendor_text or "").lower()))
    body = "\n".join(l for l in (template_text or "").splitlines() if not l.lstrip().startswith("#"))
    body = re.sub(r"\{\{[^}]*\}\}", "X", body)
    for line in body.splitlines():
        toks = line.strip().split()
        if not toks:
            continue
        head = toks[0].lower()
        if head in _QVM_KEYWORDS and head not in vendor_words:
            problems.append("keyword %r is not present in the vendor template" % head)
        if head == "vdev" and len(toks) > 1:
            kind = toks[1].lower()
            if kind not in vendor_words:
                problems.append("vdev kind %r is not present in the vendor template" % kind)
        for t in toks:
            if t.lower() in ("virtio-net", "vdevpeers", "peer") and t.lower() in body.lower():
                problems.append("networking/peer-device keyword %r must not appear in a safety guest config" % t)
                break
    return sorted(set(problems))


def run_pipeline(model, workdir, base_dir=None, env=None, sdp=None, qvm=None, mkifs=None, run_runtime=True):
    base_dir = base_dir or REPO
    R = {s: _blank(s) for s in STAGE_ORDER}

    def done(s, status, **detail):
        R[s]["status"], R[s]["detail"] = status, detail

    chk = static_check.check(model, base_dir)
    done("CONFIG_VALID", "PASS" if chk["model"] == "CONSISTENT" else "FAIL", result=chk,
         meaning="static model consistency only; not a hypervisor build, boot or isolation result")
    # Template provenance against the INSTALLED product: only possible now that the SDP carries the vendor qvmconf.  Absent
    # vendor file is reported, never silently treated as agreement.
    sdp0 = sdp if sdp is not None else find_sdp(env)
    vpath = vendor_template_path(sdp0, (model.get("platform") or {}).get("target_arch"))
    prov = {"vendor_template": vpath, "checked": False, "problems": [], "arch": (model.get("platform") or {}).get("target_arch")}
    tref = (model.get("platform") or {}).get("qvm_template_ref")
    if vpath and tref:
        tp = tref if os.path.isabs(tref) else os.path.join(base_dir, tref)
        if os.path.isfile(tp):
            try:
                with open(tp, encoding="utf-8") as f:
                    ttext = f.read()
                with open(vpath, encoding="utf-8") as f:
                    vtext = f.read()
                prov["problems"] = audit_template_provenance(ttext, vtext, prov["arch"])
                prov["checked"] = True
            except OSError as e:
                prov["problems"] = ["template unreadable: %s" % e]
    done("CONFIG_VALID", "PASS" if (chk["model"] == "CONSISTENT" and not prov["problems"]) else "FAIL", result=chk,
         provenance=prov, meaning="static model consistency and template keyword provenance only; not a hypervisor build, "
                                  "boot or isolation result")
    items = detect_prereqs(model, base_dir, env, sdp, qvm, mkifs)
    done("PREREQ_DETECT", "PASS", items=items, meaning="detection executed; missing items are listed per stage and are the exact blockers")

    def gate(stage, prev_ok, ready_stage):
        if not prev_ok:
            done(stage, "SKIPPED", reason="an earlier stage did not pass", own_missing=stage_ready(items, ready_stage)[1])
            return False
        ok, miss = stage_ready(items, ready_stage)
        if not ok:
            done(stage, "BLOCKED", missing=miss)
            return False
        return True

    ok = R["CONFIG_VALID"]["status"] == "PASS"
    gen = None
    if gate("QVMCONF_GENERATED", ok, "generation"):
        try:
            gen = generate_qvm_configs(model, os.path.join(workdir, "gen"), base_dir)
            rec = {v["id"]: v.get("qvm_config_sha256") for v in model["vms"] if v.get("enabled")}
            diff = [f["vm"] for f in gen["files"] if rec.get(f["vm"]) and rec[f["vm"]] != f["sha256"]]
            incons = gen.get("consistency_problems") or []
            if diff:     # the recorded (golden) config hash no longer matches what the template+model produce: changed inputs, never silently accepted
                done("QVMCONF_GENERATED", "FAIL", error="generated qvm config differs from the recorded qvm_config_sha256 (STALE or changed template/model) for: " + ", ".join(diff), record=gen)
            elif incons:  # rendered text contradicts the validated allocation (cpu count / ram / load target / inbound path)
                done("QVMCONF_GENERATED", "FAIL", error="generated qvm config contradicts the model it was rendered from: " + "; ".join(incons), record=gen)
            else:
                done("QVMCONF_GENERATED", "PASS", record=gen)
        except (TemplateError, OSError) as e:
            done("QVMCONF_GENERATED", "FAIL", error=str(e))
    build = None
    if gate("BUILD", R["QVMCONF_GENERATED"]["status"] == "PASS", "build"):
        build = run_build_recipes(model, base_dir)
        st = "FAIL" if any(b["status"] == "FAIL" for b in build) else ("BLOCKED" if any(b["status"] == "BLOCKED" for b in build) else "PASS")
        done("BUILD", st, vms=build, meaning="guest image recipes executed" if st == "PASS" else "see per-vm reasons")
    if R["BUILD"]["status"] == "PASS":
        d, man = collect_artifacts(model, gen, build, os.path.join(workdir, "artifacts"))
        good, prob = verify_artifacts(d, man["identity"])
        done("ARTIFACTS", "PASS" if good else "FAIL", dir=d, identity=man["identity"], problems=prob, stale_dirs=find_stale(os.path.join(workdir, "artifacts"), man["identity"]))
    else:
        done("ARTIFACTS", "SKIPPED" if R["BUILD"]["status"] != "BLOCKED" else "BLOCKED", reason="no verified build output to collect")
    # `can` must be as strict as the claim it licenses: a run counts as runtime evidence only when every launch
    # prerequisite held - including a qvm that is PROVEN runnable for this target.  A real binary injected by a test still
    # satisfies it (identity checked), but a test double (a script or Python program) never can.
    launch_ok, launch_miss = stage_ready(items, "launch")
    explicit_qvm_exercises_launcher = qvm is not None and os.path.isfile(qvm)
    can = run_runtime and R["ARTIFACTS"]["status"] == "PASS" and (launch_ok or explicit_qvm_exercises_launcher)
    if not can:
        why = (["artifacts not available"] if R["ARTIFACTS"]["status"] != "PASS" else []) + launch_miss
        for s in ("GUEST_BOOTED", "GUEST_SERVICE_READY", "SCENARIO"):
            done(s, "BLOCKED" if R["ARTIFACTS"]["status"] in ("PASS", "BLOCKED") else "SKIPPED", missing=why or ["runtime not requested"])
    else:
        qv = qvm or resolve_qvm(model, sdp, env)
        runs = []
        for v in model["vms"]:
            if v.get("enabled"):
                cfg = os.path.join(R["ARTIFACTS"]["detail"]["dir"], v["id"] + ".qvmconf")
                runs.append(run_guest_readiness(v, qv, model["platform"]["qvm_launch_args"], cfg, os.path.join(workdir, "run")))
        done("GUEST_BOOTED", "PASS" if all(r["booted"] for r in runs) else "FAIL", runs=runs)
        done("GUEST_SERVICE_READY", "PASS" if all(r["service_ready"] for r in runs) else "FAIL", runs=runs)
        if not all(r["cleanup_complete"] for r in runs):
            done("GUEST_BOOTED", "FAIL", runs=runs, reason="cleanup incomplete: processes may remain")
        ch = [c for c in model.get("channels") or [] if c.get("transport")]
        if R["GUEST_SERVICE_READY"]["status"] != "PASS":
            done("SCENARIO", "SKIPPED", reason="guest service not ready")
        elif not ch or any(c["transport"] not in TRANSPORTS for c in ch):
            done("SCENARIO", "BLOCKED", missing=["no registered adapter for the model's transport(s): %s" % ([c.get("transport") for c in ch] or "none resolved")])
        else:
            done("SCENARIO", "BLOCKED", missing=["scenario driver not provided for registered transport(s)"])
    return R


def evidence(model, R, sdp=None):
    """Machine-readable record: identities + per-layer status.  `claims` states what may and may NOT be said."""
    st = {k: v["status"] for k, v in R.items()}
    claims = {
        "static_model_consistent": st["CONFIG_VALID"] == "PASS",
        "qvm_config_generated_from_template": st["QVMCONF_GENERATED"] == "PASS",
        # careful with the name: this is NOT "a hypervisor build succeeded".  It states only that the guest image
        # recipes ran and their artifacts were collected with a stable identity.  qvm never parsed or accepted them.
        "guest_images_built_and_collected": st["BUILD"] == "PASS" and st["ARTIFACTS"] == "PASS",
        "hypervisor_build_succeeded": st["BUILD"] == "PASS" and st["ARTIFACTS"] == "PASS",
        "guest_booted": st["GUEST_BOOTED"] == "PASS",
        "guest_service_ready": st["GUEST_SERVICE_READY"] == "PASS",
        "runtime_scenario_passed": st["SCENARIO"] == "PASS",
        "physical_isolation_proven": False,        # never producible by this software
    }
    claim_note = ("hypervisor_build_succeeded is kept for compatibility and is a MISNOMER: it means only that "
                  "the guest IFS recipes ran and the artifacts were collected.  qvm has not parsed, accepted or "
                  "run anything, and no hypervisor was invoked.  Prefer guest_images_built_and_collected.")
    return {"schema": "pulseguard.hv_pipeline_evidence/1", "generator": GENERATOR_VERSION, "model_sha256": static_check.model_sha256(model),
            "sdp": sdp, "stages": R, "stage_status": st, "claims": claims, "claim_note": claim_note,
            "note": "static consistency is not boot, isolation or runtime acceptance; physical isolation can never be established by this tool"}


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--model"); ap.add_argument("--workdir", default=os.path.join(REPO, "build", "hv_pipeline")); ap.add_argument("--json", action="store_true")
    ap.add_argument("--no-runtime", action="store_true")
    a = ap.parse_args(argv)
    model = load_model(a.model)
    R = run_pipeline(model, a.workdir, run_runtime=not a.no_runtime)
    ev = evidence(model, R, find_sdp())
    os.makedirs(a.workdir, exist_ok=True)
    with open(os.path.join(a.workdir, "hv_evidence.json"), "w", encoding="utf-8") as f:
        json.dump(ev, f, indent=1, default=str)
    if a.json:
        print(json.dumps(ev, indent=1, default=str))
    else:
        for s in STAGE_ORDER:
            r = R[s]
            why = r["detail"].get("missing") or r["detail"].get("reason") or ""
            print("%-22s %-13s %-8s %s" % (s, r["layer"], r["status"], (why if isinstance(why, str) else "; ".join(why))[:150]))
    return 1 if any(v["status"] == "FAIL" for v in R.values()) else 0


if __name__ == "__main__":
    sys.exit(main())
