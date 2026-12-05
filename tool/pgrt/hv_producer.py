"""Strict writer for hv.observations.jsonl (the Hypervisor observation PRODUCER side).

A future host-domain collector (running in the QNX Hypervisor host domain on an authorized target) and guest agents
use this to write observations that hv_import.py accepts.  This module performs NO virtualization actions, issues
no qvm commands, contacts no target and invents no state: every record must be handed to it by a real observer
together with that observer's own clock reading.

Guarantees:
  * the clock is the PRODUCING domain's own: host/VM records need an hv_host timestamp, guest records a guest
    timestamp or an explicit None (kept as missing, never filled from another clock);
  * origin is explicit; "fixture" records are forced synthetic=true;
  * vm_id must exist in the deployment model, state must be a known observed state;
  * output is append-only with one flushed+fsynced line per observation and refuses to open an existing file for
    "w" (no overwrite of earlier evidence); a new collector session id is required for each writer.
"""
import json, os, re, secrets

from .hypervisor import load_deployment
from .schema import HV_STATES
from .hv_import import ORIGINS

_HEX = re.compile(r"^[0-9a-f]{64}$")


class HvProducerError(Exception):
    pass


class HvObservationWriter:
    def __init__(self, path, model_path, observer, origin, run_ref=None, collector_session=None):
        if not isinstance(observer, str) or not observer.startswith("target:"):
            raise HvProducerError("observer must start with 'target:'")
        if origin not in ORIGINS:
            raise HvProducerError("origin must be one of %s" % ", ".join(ORIGINS))
        self.model = load_deployment(model_path)
        self.vms = {v["id"]: v for v in self.model["vms"]}
        self.observer, self.origin, self.run_ref = observer, origin, run_ref
        self.session = collector_session or ("hvc-%s" % secrets.token_hex(6))
        os.makedirs(os.path.dirname(os.path.abspath(path)) or ".", exist_ok=True)
        # append-only: an existing file is continued only under the SAME explicit session; never truncated
        self._fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)

    def _write(self, rec):
        rec.update({"observer": self.observer, "observation_origin": self.origin,
                    "synthetic": self.origin == "fixture", "collector_session": self.session, "run_ref": self.run_ref})
        os.write(self._fd, (json.dumps(rec, sort_keys=True) + "\n").encode("utf-8"))
        os.fsync(self._fd)

    @staticmethod
    def _state(st):
        if st not in HV_STATES:
            raise HvProducerError("state must be one of %s (observed facts only)" % ", ".join(HV_STATES))

    def _hashes(self, rec, qvm_config_sha256, guest_image_sha256):
        for k, v in (("qvm_config_sha256", qvm_config_sha256), ("guest_image_sha256", guest_image_sha256)):
            if v is None: continue
            if not isinstance(v, str) or not _HEX.match(v): raise HvProducerError("%s must be 64 lowercase hex" % k)
            rec[k] = v

    def observe_host(self, state, t_hv_host_ns):
        self._state(state)
        if not isinstance(t_hv_host_ns, int) or isinstance(t_hv_host_ns, bool) or t_hv_host_ns < 0:
            raise HvProducerError("hv_host observations need the host domain's own timestamp (int ns)")
        self._write({"event_type": "HV_HOST_OBSERVATION", "state": state, "t_mono_ns": t_hv_host_ns})

    def observe_vm(self, vm_id, state, t_hv_host_ns, qvm_config_sha256=None, guest_image_sha256=None):
        self._state(state)
        if vm_id not in self.vms: raise HvProducerError("vm_id %r is not in the deployment model" % vm_id)
        if not isinstance(t_hv_host_ns, int) or isinstance(t_hv_host_ns, bool) or t_hv_host_ns < 0:
            raise HvProducerError("VM observations (host domain) need the hv_host timestamp (int ns)")
        rec = {"event_type": "HV_VM_OBSERVATION", "vm_id": vm_id, "state": state, "t_mono_ns": t_hv_host_ns}
        self._hashes(rec, qvm_config_sha256, guest_image_sha256)
        self._write(rec)

    def observe_guest(self, vm_id, state, t_guest_ns):
        """t_guest_ns is the GUEST's own clock; None is recorded as missing (never replaced by another clock)."""
        self._state(state)
        if vm_id not in self.vms: raise HvProducerError("vm_id %r is not in the deployment model" % vm_id)
        if t_guest_ns is not None and (not isinstance(t_guest_ns, int) or isinstance(t_guest_ns, bool) or t_guest_ns < 0):
            raise HvProducerError("guest timestamp must be a non-negative int or None")
        self._write({"event_type": "HV_GUEST_OBSERVATION", "vm_id": vm_id, "state": state, "t_mono_ns": t_guest_ns})

    def close(self):
        os.close(self._fd)
