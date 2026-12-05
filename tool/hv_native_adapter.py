"""Version-aware adapter boundary for NATIVE QNX Hypervisor (qvm) configuration generation.

Nothing in this repository documents the qvm configuration syntax of QNX Hypervisor 8.0, and no installed product is available
to read it from.  Therefore the registry of VERIFIED renderers is EMPTY and generate() refuses every version.  A renderer may be
registered only together with the authoritative documentation reference it was written from (`source`); registration without
one is rejected.  The adapter never emits directives on its own.

generate() requires, in order: a usable CONFIGURED target profile, a RESOLVED allocation, an installed qvm executable, a
declared hypervisor version that has a registered renderer.  The source profile and allocation hashes are carried into the
result so the generated text stays bound to its inputs.
"""
import os, sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import hv_build, hv_target_profile as tp

_REGISTRY = {}


class AdapterBlocked(Exception):
    pass


def register_renderer(version, fn, source):
    if not (isinstance(source, str) and source.strip()):
        raise ValueError("a renderer must cite the authoritative documentation it implements (source)")
    if not callable(fn): raise ValueError("renderer must be callable")
    _REGISTRY[version] = {"fn": fn, "source": source}


def unregister_renderer(version):
    _REGISTRY.pop(version, None)


def supported_versions():
    return sorted(_REGISTRY)


def generate(profile, model, vm_id, sdp_base=None):
    rep = tp.validate_profile(profile, model)
    if not rep["usable"]:
        raise AdapterBlocked("target profile not usable (%s); missing %d field(s)" % (rep["verdict"], len(rep["missing"])))
    plan = tp.plan_allocation(profile, model)
    if plan["status"] != "RESOLVED":
        raise AdapterBlocked("allocation unresolved: %s" % plan.get("reason"))
    if not hv_build.find_qvm(sdp_base):
        raise AdapterBlocked("qvm executable not found under the SDP: installed QNX Hypervisor required")
    ver = profile["toolchain"]["hypervisor_version"]
    r = _REGISTRY.get(ver)
    if not r:
        raise AdapterBlocked("unsupported QNX Hypervisor version %r: no verified renderer (supported: %s)" % (ver, supported_versions() or "none"))
    if vm_id not in plan["allocations"]:
        raise AdapterBlocked("unknown guest %s" % vm_id)
    text = r["fn"](profile, plan["allocations"][vm_id], vm_id)
    if not isinstance(text, str) or not text.strip():
        raise AdapterBlocked("renderer produced no configuration")
    return {"vm_id": vm_id, "config_text": text, "hypervisor_version": ver, "renderer_source": r["source"],
            "profile_sha256": rep["profile_sha256"], "allocation_sha256": plan["allocation_sha256"]}
