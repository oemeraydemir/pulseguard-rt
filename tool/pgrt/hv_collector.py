"""Adapter boundary between a (future) QNX Hypervisor host collector and the pgrt Hypervisor evidence model.

This module defines WHAT a host-domain collector must hand over; it contains NO qvm commands, NO Hypervisor API
calls, NO device or platform assumptions.  A real collector is a separate component that implements
HvHostCollector inside the Hypervisor host domain on an authorized target and is registered with
register_collector().  Until then only two collectors exist:
  "none"     returns nothing (the H0 truth: no Hypervisor, no observations; writes an EMPTY result, never "unknown"
             values it did not observe)
  "fixture"  replays an explicit scripted JSON file; every record is forced origin "fixture" / synthetic=true
Collector contract (each method returns None = "not observed", which writes NOTHING, or an Observation):
  host()           -> Observation(state, t_ns)   t_ns = the hv_host clock reading taken by the collector itself
  vm(vm_id)        -> Observation(state, t_ns, qvm_config_sha256?, guest_image_sha256?)   hv_host clock
  guest(vm_id)     -> Observation(state, t_ns | None)   the GUEST's own clock; None is kept missing
A collector must NEVER fill a timestamp from another clock; this module cannot detect that, it only refuses
records without the required clock and never adds one.

Authorization gate (fail closed): any collector other than the fixture is refused unless the deployment model says
authorized_isolated == true, which this project keeps false.  Running a real collector is not possible from here.
"""
import json, os

from .hypervisor import load_deployment
from .hv_producer import HvObservationWriter, HvProducerError


class Observation:
    def __init__(self, state, t_ns, qvm_config_sha256=None, guest_image_sha256=None):
        self.state, self.t_ns = state, t_ns
        self.qvm_config_sha256, self.guest_image_sha256 = qvm_config_sha256, guest_image_sha256


class HvHostCollector:
    name = "abstract"
    origin = "hypervisor_host_collector"

    def host(self): return None
    def vm(self, vm_id): return None
    def guest(self, vm_id): return None


class NoCollector(HvHostCollector):
    name = "none"


class FixtureCollector(HvHostCollector):
    """Scripted, SYNTHETIC observations from an explicit JSON file:
       {"host": {"state":..,"t_ns":..}, "vms": {"<vm_id>": {"vm": {...}, "guest": {"state":..,"t_ns":null|int}}}}"""
    name = "fixture"
    origin = "fixture"

    def __init__(self, path):
        with open(path, "r", encoding="utf-8") as f:
            self.d = json.load(f)

    @staticmethod
    def _obs(x):
        if not isinstance(x, dict): return None
        return Observation(x.get("state"), x.get("t_ns"), x.get("qvm_config_sha256"), x.get("guest_image_sha256"))

    def host(self): return self._obs(self.d.get("host"))
    def vm(self, vm_id): return self._obs(((self.d.get("vms") or {}).get(vm_id) or {}).get("vm"))
    def guest(self, vm_id): return self._obs(((self.d.get("vms") or {}).get(vm_id) or {}).get("guest"))


def _no_fixture():
    raise HvProducerError("the fixture collector needs --fixture FILE")


_REGISTRY = {"none": lambda **kw: NoCollector(), "fixture": lambda fixture=None, **kw: FixtureCollector(fixture) if fixture else _no_fixture()}


def register_collector(name, factory):
    """Register a real host collector factory (implemented in the Hypervisor host domain on an authorized target)."""
    if name in _REGISTRY:
        raise HvProducerError("collector %r already registered" % name)
    _REGISTRY[name] = factory


def run_collection(model_path, out_path, collector_name, observer, run_ref=None, **collector_kw):
    """Run one collection pass and append the observations to out_path.  Returns {"written": n, "collector": ...}.
    Observations not provided by the collector are NOT written (missing stays missing)."""
    model = load_deployment(model_path)
    if collector_name not in _REGISTRY:
        raise HvProducerError("unknown collector %r (registered: %s)" % (collector_name, ", ".join(sorted(_REGISTRY))))
    col = _REGISTRY[collector_name](**collector_kw)
    if col.origin != "fixture" and not model["authorized_isolated"]:
        raise HvProducerError("refused: collector %r is not a fixture and the deployment model has authorized_isolated=false "
                              "(no authorized Hypervisor target)" % collector_name)
    n = 0
    if col.name == "none":
        return {"written": 0, "collector": col.name, "note": "no collector: stage H0, no Hypervisor observations exist"}
    w = HvObservationWriter(out_path, model_path, observer, col.origin, run_ref=run_ref)
    try:
        h = col.host()
        if h is not None: w.observe_host(h.state, h.t_ns); n += 1
        for v in model["vms"]:
            if not v["enabled"]:
                continue
            o = col.vm(v["id"])
            if o is not None: w.observe_vm(v["id"], o.state, o.t_ns, o.qvm_config_sha256, o.guest_image_sha256); n += 1
            g = col.guest(v["id"])
            if g is not None: w.observe_guest(v["id"], g.state, g.t_ns); n += 1
    finally:
        w.close()
    return {"written": n, "collector": col.name, "origin": col.origin, "collector_session": w.session}
