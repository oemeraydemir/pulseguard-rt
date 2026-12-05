"""Structured event stream (schema v2, JSON Lines). Contiguous seq from 1, monotonic time per clock domain."""
import json, time
from .io import _mk
from .schema import SCHEMA_VERSION, TIERS, DOMAINS, EVENT_TYPES, OBSERVED_TYPES, OBSERVER_PREFIXES

def now_ns():
    return time.monotonic_ns()          # CLOCK_MONOTONIC on Linux

class EventLog:
    def __init__(self, path, run_id, tier, component="runner"):
        if tier not in TIERS: raise ValueError("invalid tier %r" % (tier,))
        _mk(path)
        self.path, self.run_id, self.tier, self.component = path, run_id, tier, component
        self.seq = 0
        self.emitted = []          # in-memory copy of every emitted event (read by the offline advisor at build time)
        self._f = open(path, "w", encoding="utf-8", newline="\n")

    def emit(self, event_type, scenario=None, step=None, payload=None, component=None, domain="host",
             t_mono_ns=None, clock_source="CLOCK_MONOTONIC", clock_available=True, vm_id=None):
        """Append one event.  A missing timestamp is minted from the HOST monotonic clock ONLY for host-domain
        events.  For a TARGET-domain event no timestamp is ever invented: if none is supplied (or
        clock_available=False) the event records t_mono_ns=null with clock.available=false."""
        if event_type not in EVENT_TYPES: raise ValueError("unknown event type %r" % (event_type,))
        if domain not in DOMAINS: raise ValueError("invalid clock domain %r" % (domain,))
        comp = component or self.component
        if event_type in OBSERVED_TYPES and not comp.startswith(OBSERVER_PREFIXES):
            raise ValueError("%s is an observed event; source %r is not an observer (harness:/target:/test:/replay:)" % (event_type, comp))
        if domain in ("target", "guest") and t_mono_ns is None: clock_available = False   # never minted from the host
        if domain == "hv_host" and t_mono_ns is None:
            raise ValueError("hv_host-domain events need a timestamp from that domain's own clock; none is ever minted from the host")
        if not clock_available and domain not in ("target", "guest"): raise ValueError("clock_available=False is only valid for target/guest-domain events")
        self.seq += 1
        clk = {"source": clock_source, "domain": domain}
        if vm_id: clk["vm_id"] = vm_id
        if clock_available: t = int(now_ns() if t_mono_ns is None else t_mono_ns)
        else: t = None; clk["available"] = False
        e = {"schema_version": SCHEMA_VERSION, "run_id": self.run_id, "seq": self.seq, "event_type": event_type,
             "source": {"component": comp, "tier": self.tier},
             "t_mono_ns": t,
             "clock": clk,
             "scenario": {"id": scenario, "step": step} if scenario else None,
             "payload": dict(payload or {})}
        self._f.write(json.dumps(e, ensure_ascii=False) + "\n"); self._f.flush()
        self.emitted.append(e)
        return e

    def reorder_by_timestamp(self):
        """Rewrite the log so timestamps are non-decreasing within every clock domain.

        A bundle may import several guest logs (cell, manager, controller) that
        were written concurrently. Emitting them source-by-source is not
        chronological: a later cell record can precede an earlier manager record
        in the same CLOCK_MONOTONIC/target clock, which verification correctly
        rejects as "time went backwards". Sort by each event's OWN timestamp (no
        clock mixing, no invented times), renumber seq contiguously, and refresh
        the in-memory copy used by the offline advisor. Call before any event that
        refers to earlier events by sequence (e.g. advisory findings).
        """
        events = sorted(self.emitted, key=lambda e: (e.get("t_mono_ns") is None,
                                                     e.get("t_mono_ns") or 0))
        for n, e in enumerate(events, 1): e["seq"] = n
        self._f.seek(0); self._f.truncate()
        for e in events: self._f.write(json.dumps(e, ensure_ascii=False) + "\n")
        self._f.flush()
        self.emitted = events
        self.seq = len(events)

    def close(self):
        if not self._f.closed: self._f.close()

def latency_ns(a, b):
    """Elapsed ns between two events of the SAME clock (source and domain). Mixed clocks are refused."""
    ca, cb = a["clock"], b["clock"]
    if ca["domain"] != cb["domain"] or ca["source"] != cb["source"] or ca.get("vm_id") != cb.get("vm_id"):
        raise ValueError("refusing latency between different clocks: %s/%s vs %s/%s" % (ca["source"], ca["domain"], cb["source"], cb["domain"]))
    if a.get("t_mono_ns") is None or b.get("t_mono_ns") is None:
        raise ValueError("refusing latency: an event has no timestamp (clock unavailable)")
    return int(b["t_mono_ns"]) - int(a["t_mono_ns"])
