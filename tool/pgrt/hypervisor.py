"""QNX Hypervisor deployment model (config/pulseguard/hypervisor_deployment.json): loader, validator, and
layered status derivation.

This module performs NO virtualization actions and contacts NO target.  It is the software-side integration
point so that, when a licensed QNX Hypervisor environment and an authorized target exist, the same model,
event vocabulary (schema.HV_*), clock domains and Cockpit view are used -- no separate project.

Enforced rules (violations raise ConfigError):
  * stage is H0..H8; any stage above H0 needs stage_evidence (run ids of verified bundles) -- a stage is
    never claimed from the configuration alone;
  * exactly ONE VM holds protective_authority, it must be role safety_guest and contain safe_state_manager;
  * no other VM (host domain included) may hold protective authority;
  * the safety guest must not depend on, or require, any other VM; no VM may be required for protective
    operation by the safety guest;
  * every channel touching the safety guest as destination is forbidden: observation flows safety -> observer
    only (reverse_path must be "none"), and the observer has no control path to the safety guest;
  * authorized_isolated is a boolean and is never flipped by this module.

Derived status (layer_status): every layer defaults to UNKNOWN.  "configured" is a property of the model, not
an observation.  A layer takes a state ONLY from an observed event of the matching type, and observations are
never promoted across layers (a running VM says nothing about its guest OS; a live guest OS says nothing about
a PulseGuard process).  Staleness is derived from observation age by the caller (observed_age_ns), never
assumed.
"""
import re

from .io import read_json
from .schema import ConfigError, HV_STATES

SCHEMA = "pulseguard.hypervisor_deployment/1"
STAGES = ("H0", "H1", "H2", "H3", "H4", "H5", "H6", "H7", "H8")
LAYERS = ("hypervisor_host", "vm", "guest_os", "process")
_ID = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]*$")


def _need(cond, msg):
    if not cond:
        raise ConfigError("hypervisor_deployment: " + msg)


def validate_deployment(d):
    _need(isinstance(d, dict) and d.get("schema") == SCHEMA, "schema must be %r" % SCHEMA)
    _need(d.get("stage") in STAGES, "stage must be one of %s" % ", ".join(STAGES))
    ev = d.get("stage_evidence")
    _need(isinstance(ev, list) and all(isinstance(x, str) and x for x in ev), "stage_evidence must be a list of run ids")
    if d["stage"] != "H0":
        _need(len(ev) > 0, "stage %s claimed without stage_evidence (stages are never claimed from configuration alone)" % d["stage"])
    _need(isinstance(d.get("authorized_isolated"), bool), "authorized_isolated (boolean) is mandatory")
    hd = d.get("host_domain")
    _need(isinstance(hd, dict) and hd.get("protective_authority") is False, "host_domain must have protective_authority=false")
    vms = d.get("vms")
    _need(isinstance(vms, list) and vms, "vms[] missing")
    ids, holders, safety = set(), [], None
    for v in vms:
        _need(isinstance(v, dict) and isinstance(v.get("id"), str) and _ID.match(v["id"]), "vm id invalid")
        _need(v["id"] not in ids, "duplicate vm id %s" % v["id"])
        ids.add(v["id"])
        _need(isinstance(v.get("protective_authority"), bool), "vm %s: protective_authority must be boolean" % v["id"])
        _need(isinstance(v.get("enabled"), bool), "vm %s: enabled must be boolean" % v["id"])
        if v["protective_authority"]:
            holders.append(v)
        if v.get("role") == "safety_guest":
            safety = v
    _need(len(holders) == 1, "exactly one VM may hold protective authority (found %d)" % len(holders))
    _need(holders[0].get("role") == "safety_guest", "protective authority belongs to the safety_guest only")
    _need(safety is holders[0], "the safety_guest must be the protective-authority holder")
    _need("safe_state_manager" in (safety.get("contains_processes") or []), "safety guest must contain safe_state_manager")
    for k in ("depends_on", "required_for_protective_operation"):
        _need(isinstance(safety.get(k), list) and not safety[k], "safety guest %s must be empty (no dependency on any other VM)" % k)
    for v in vms:
        if v is safety:
            continue
        _need(v.get("role") in ("observer_hmi_guest", "development_simulation_guest"), "vm %s: unknown role %r" % (v["id"], v.get("role")))
        for dep in (v.get("depends_on") or []):
            _need(dep in ids, "vm %s depends on unknown vm %s" % (v["id"], dep))
    chans = d.get("channels")
    _need(isinstance(chans, list), "channels[] must be a list")
    for c in chans:
        _need(isinstance(c, dict) and c.get("from") in ids and c.get("to") in ids, "channel endpoints must be known VMs")
        _need(c["to"] != safety["id"], "channel %s: no channel may deliver INTO the safety guest (no control path)" % c.get("id"))
        _need(c.get("kind") == "read_only_observation" and c.get("reverse_path") == "none",
              "channel %s must be read_only_observation with reverse_path none" % c.get("id"))
    return d


def load_deployment(path):
    try:
        d = read_json(path)
    except (OSError, ValueError) as ex:
        raise ConfigError("cannot read %s: %s" % (path, ex))
    return validate_deployment(d)


def layer_status(d, observations=None, now_ns=None, stale_after_ns=None):
    """Derive per-VM layer status.  `observations` = iterable of schema-v2 HV_*/GUEST_* events (already
    verified bundle events).  Returns {vm_id: {layer: {state, configured, basis}}} + host entry.  Nothing is
    invented: no observation -> state UNKNOWN."""
    out = {"hypervisor_host": {"state": "UNKNOWN", "basis": "no HV_HOST_OBSERVATION"}}
    for v in d["vms"]:
        out[v["id"]] = {
            "configured": True, "enabled": v["enabled"], "role": v["role"],
            "vm": {"state": "UNKNOWN", "basis": "no HV_VM_OBSERVATION"},
            "guest_os": {"state": "UNKNOWN", "basis": "no HV_GUEST_OBSERVATION"},
            "process": {"state": "UNKNOWN", "basis": "no guest lifecycle observation"},
        }
    last = {}
    for e in (observations or []):
        if not isinstance(e, dict):
            continue
        et, pl, clk = e.get("event_type"), e.get("payload") or {}, e.get("clock") or {}
        if et == "HV_HOST_OBSERVATION":
            key, layer = "hypervisor_host", None
        elif et == "HV_VM_OBSERVATION" and pl.get("vm_id") in out:
            key, layer = pl["vm_id"], "vm"
        elif et == "HV_GUEST_OBSERVATION" and pl.get("vm_id") in out:
            key, layer = pl["vm_id"], "guest_os"
        else:
            continue
        st = pl.get("state")
        if st not in HV_STATES:
            continue
        t = e.get("t_mono_ns")
        slot = out[key] if layer is None else out[key][layer]
        prev = last.get((key, layer))
        if prev is None or (isinstance(t, int) and t >= prev):
            slot["state"] = st
            slot["basis"] = "%s seq=%s run=%s clock=%s%s" % (et, e.get("seq"), e.get("run_id"), clk.get("domain"),
                                                              ("/" + clk["vm_id"]) if clk.get("vm_id") else "")
            slot["observed_t_mono_ns"] = t
            if isinstance(t, int):
                last[(key, layer)] = t
    return out
