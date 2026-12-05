"""Constants and validators shared by the tool: tiers, target kinds, event schema (v2), address policy."""
import ipaddress

SCHEMA_VERSION = 2

TIER_HOST_MODEL = "HOST_MODEL"
TIER_QNX_TARGET = "QNX_TARGET"
TIER_REPLAY = "REPLAY"
TIER_BLOCKED = "BLOCKED"
TIERS = (TIER_HOST_MODEL, TIER_QNX_TARGET, TIER_REPLAY, TIER_BLOCKED)

KINDS = ("host-model", "qnx-guest", "qnx-qemu", "replay")
QNX_KINDS = ("qnx-guest", "qnx-qemu")
VARIANT_CLASSES = ("host-model", "qnx")
# Clock domains.  "host" = the developer/collector host; "target" = a single QNX guest as used by the existing
# qnx-qemu / qnx-guest flows.  The Hypervisor deployment adds domains that are NEVER comparable with each other
# or with host/target: "hv_host" (QNX Hypervisor host domain) and "guest" (one guest VM; the event's clock.vm_id
# names which one).  Cross-domain latency/ordering is refused unless a verified sync contract exists (none does).
DOMAINS = ("host", "target", "hv_host", "guest")

class ConfigError(Exception):
    """Invalid or unsafe configuration (targets, scenarios, profiles)."""

EVENT_TYPES = frozenset("""
RUN_START RUN_END TARGET_PROBE TARGET_BLOCKED SCENARIO_START SCENARIO_END STEP_START STEP_END BUILD_START BUILD_END
MESSAGE_SENT MESSAGE_REPLY SAFE_STOP_SENT STATE_STOPPED ZERO_MOTION_VERIFIED ACK_RECEIVED ACK_NOT_OBSERVED RESUME_SENT
RESUME_RECEIVED MODEL_ADVANCED FLOW_RESTART_CONFIRMED HEARTBEAT HEARTBEAT_LOST TIMEOUT PROCESS_RESTART RECOVERED
TEST_CASE_PASS TEST_CASE_FAIL MEASUREMENT ARTIFACT NOTE
LOG_COLLECTION COLLECTION_INCOMPLETE
GUEST_LAUNCH GUEST_LIVENESS GUEST_STOP_SIGTERM GUEST_STOP_FORCE GUEST_STOP_FINAL GUEST_RUN_END GUEST_ENDPOINT LIFECYCLE_IMPORT
HV_HOST_OBSERVATION HV_VM_OBSERVATION HV_GUEST_OBSERVATION
TELEMETRY_LINK TELEMETRY_RECEIPT SIM_OBSERVATION ADVISORY_FINDING PLC_ADAPTER_HEALTH PLC_ADAPTER_EVENT MANAGER_COMMAND_EVENT MANAGER_PROTECTION_EVENT CONTROLLER_EVENT
FOUR_ARM_SNAPSHOT
""".split())

# Guest lifecycle observation types (structured guest JSONL -> pgrt).  They are PROCESS-LIFECYCLE
# facts only (launch / liveness / termination signal / forced stop / final presence / run end).
# They are a separate observation layer and NEVER imply SAFE_STOP, STATE_STOPPED, ACK, RESUME,
# heartbeat, readiness, zero motion or recovery.  LIFECYCLE_IMPORT is the HOST-side record of
# importing that file (host import observation, not target collection).
GUEST_LIFECYCLE_TYPES = frozenset("GUEST_LAUNCH GUEST_LIVENESS GUEST_STOP_SIGTERM GUEST_STOP_FORCE GUEST_STOP_FINAL GUEST_RUN_END GUEST_ENDPOINT".split())

# Things that can only be *observed*: the tool's own "runner" must never be the source of these.
OBSERVED_TYPES = frozenset("""
STATE_STOPPED ZERO_MOTION_VERIFIED ACK_RECEIVED RESUME_RECEIVED MODEL_ADVANCED FLOW_RESTART_CONFIRMED
HEARTBEAT HEARTBEAT_LOST TIMEOUT PROCESS_RESTART RECOVERED
LOG_COLLECTION COLLECTION_INCOMPLETE
GUEST_LAUNCH GUEST_LIVENESS GUEST_STOP_SIGTERM GUEST_STOP_FORCE GUEST_STOP_FINAL GUEST_RUN_END GUEST_ENDPOINT LIFECYCLE_IMPORT
HV_HOST_OBSERVATION HV_VM_OBSERVATION HV_GUEST_OBSERVATION
TELEMETRY_LINK TELEMETRY_RECEIPT SIM_OBSERVATION PLC_ADAPTER_HEALTH PLC_ADAPTER_EVENT MANAGER_COMMAND_EVENT MANAGER_PROTECTION_EVENT CONTROLLER_EVENT
FOUR_ARM_SNAPSHOT
""".split())

OBSERVER_PREFIXES = ("harness:", "target:", "test:", "replay:")

# QNX Hypervisor observation layers.  Host health != VM health != guest OS health != process health != actuator
# state != verified physical zero motion: each is a SEPARATE layer with its own event type and clock domain.
#   HV_HOST_OBSERVATION   Hypervisor host domain          clock.domain == "hv_host"
#   HV_VM_OBSERVATION     a qvm instance (VM) as seen by the host domain (e.g. qvm process launched/exited);
#                         clock.domain == "hv_host"; says NOTHING about the guest OS or PulseGuard processes
#   HV_GUEST_OBSERVATION  a guest OS as seen from inside that guest; clock.domain == "guest", clock.vm_id set
# Process-level facts inside a guest reuse the GUEST_* lifecycle types (domain "guest", clock.vm_id set).
HV_EVENT_TYPES = frozenset("HV_HOST_OBSERVATION HV_VM_OBSERVATION HV_GUEST_OBSERVATION".split())
HV_STATES = ("launched", "running", "failed", "stopped", "unknown")   # observed facts only; STALE is derived by consumers from age

def is_isolated_address(host):
    """True only for loopback / private (RFC1918, link-local, ULA) IP literals and 'localhost'. Names and public IPs: False."""
    if not isinstance(host, str) or not host: return False
    if host.lower() == "localhost": return True
    try: ip = ipaddress.ip_address(host)
    except ValueError: return False
    return bool(ip.is_loopback or ip.is_private or ip.is_link_local) and not ip.is_global

def _is_int(x): return isinstance(x, int) and not isinstance(x, bool)

def validate_event(e):
    """Return a list of problems for one schema-v2 event. Never raises, whatever the input is."""
    pr = []
    if not isinstance(e, dict): return ["event is not an object"]
    if e.get("schema_version") != SCHEMA_VERSION: pr.append("schema_version must be %d" % SCHEMA_VERSION)
    if not isinstance(e.get("run_id"), str) or not e.get("run_id"): pr.append("run_id missing")
    if not _is_int(e.get("seq")) or e.get("seq") < 1: pr.append("seq must be an integer >= 1")
    et = e.get("event_type")
    if not isinstance(et, str) or et not in EVENT_TYPES: pr.append("unknown event_type %r" % (et,))
    src = e.get("source")
    if not isinstance(src, dict): pr.append("source must be an object")
    else:
        if not isinstance(src.get("component"), str) or not src.get("component"): pr.append("source.component missing")
        if src.get("tier") not in TIERS: pr.append("source.tier invalid")
    clk = e.get("clock")
    # A timestamp is REQUIRED.  The single exception: a TARGET-domain event whose clock helper failed, which
    # must say so explicitly (clock.available == false) and carry t_mono_ns == null.  No other clock (host
    # wall/monotonic) may ever stand in for a missing target timestamp.
    _clk_unavail = (isinstance(clk, dict) and clk.get("available") is False and clk.get("domain") in ("target", "guest"))
    if _clk_unavail:
        if e.get("t_mono_ns") is not None: pr.append("t_mono_ns must be null when clock.available is false")
    elif not _is_int(e.get("t_mono_ns")) or e.get("t_mono_ns") < 0: pr.append("t_mono_ns must be an integer >= 0")
    if isinstance(clk, dict) and clk.get("available") is False and clk.get("domain") not in ("target", "guest"):
        pr.append("clock.available=false is only valid in the target or guest clock domain")
    if not isinstance(clk, dict): pr.append("clock must be an object")
    else:
        if not isinstance(clk.get("source"), str) or not clk.get("source"): pr.append("clock.source missing")
        if clk.get("domain") not in DOMAINS: pr.append("clock.domain must be host or target")
    if isinstance(clk, dict) and clk.get("domain") == "guest" and (not isinstance(clk.get("vm_id"), str) or not clk.get("vm_id")):
        pr.append("clock.domain=guest requires clock.vm_id (each guest VM has its own clock)")
    if et in HV_EVENT_TYPES:
        pl = e.get("payload") if isinstance(e.get("payload"), dict) else {}
        want = "guest" if et == "HV_GUEST_OBSERVATION" else "hv_host"
        if isinstance(clk, dict) and clk.get("domain") != want: pr.append("%s must use clock.domain=%s" % (et, want))
        if pl.get("state") not in HV_STATES: pr.append("%s payload.state must be one of %s" % (et, ", ".join(HV_STATES)))
        if et != "HV_HOST_OBSERVATION" and (not isinstance(pl.get("vm_id"), str) or not pl.get("vm_id")): pr.append("%s payload.vm_id required" % et)
        if et == "HV_GUEST_OBSERVATION" and isinstance(clk, dict) and pl.get("vm_id") != clk.get("vm_id"): pr.append("payload.vm_id must equal clock.vm_id")
    # Observation-layer events (guest lifecycle, Hypervisor, telemetry, simulation) are separate layers and must never
    # claim to establish a safety/protocol state.  A violation is a verification failure.
    if et in ("PLC_ADAPTER_HEALTH", "PLC_ADAPTER_EVENT"):
        _pl = e.get("payload") if isinstance(e.get("payload"), dict) else {}
        if _pl.get("provenance") not in ("SIMULATED", "PHYSICAL"): pr.append("%s payload.provenance must be SIMULATED or PHYSICAL" % et)
        if _pl.get("provenance") == "SIMULATED" and _pl.get("comm_supervision") not in (None, "INACTIVE"):
            pr.append("a SIMULATED PLC adapter cannot report communication supervision")
    if et in GUEST_LIFECYCLE_TYPES or et in HV_EVENT_TYPES or et in ("TELEMETRY_LINK", "TELEMETRY_RECEIPT", "SIM_OBSERVATION", "PLC_ADAPTER_HEALTH", "PLC_ADAPTER_EVENT", "MANAGER_COMMAND_EVENT", "MANAGER_PROTECTION_EVENT", "CONTROLLER_EVENT", "FOUR_ARM_SNAPSHOT"):
        _pl = e.get("payload") if isinstance(e.get("payload"), dict) else {}
        if _pl.get("implies_safety_state") is not False:
            pr.append("%s payload.implies_safety_state must be false (observation layers never establish safety state)" % et)
    if et == "FOUR_ARM_SNAPSHOT":
        # D13 four-arm observation: structure/ranges are validated by the one shared validator.  An INVALID-status record is a
        # legitimate RECORD of a rejected reply (it carries no values); a record that CLAIMS values must be fully valid.
        from . import four_arm as _fa
        for _p in _fa.validate_payload(e.get("payload")): pr.append("FOUR_ARM_SNAPSHOT: " + _p)
    if et == "TELEMETRY_RECEIPT":
        _pl = e.get("payload") if isinstance(e.get("payload"), dict) else {}
        _rc = _pl.get("reported_clock") if isinstance(_pl.get("reported_clock"), dict) else {}
        if _rc.get("comparable_with_host") is not False: pr.append("TELEMETRY_RECEIPT reported_clock.comparable_with_host must be false")
        if not isinstance(_pl.get("reported"), dict): pr.append("TELEMETRY_RECEIPT payload.reported must be an object")
        if not isinstance(_pl.get("link_session"), str) or not _pl.get("link_session"): pr.append("TELEMETRY_RECEIPT payload.link_session required")
    if et == "TELEMETRY_LINK":
        _pl = e.get("payload") if isinstance(e.get("payload"), dict) else {}
        if _pl.get("state") not in ("DISCONNECTED", "CONNECTING", "CONNECTED", "ERROR", "RECONNECTING"): pr.append("TELEMETRY_LINK payload.state invalid")
    if et == "GUEST_ENDPOINT":
        _pl = e.get("payload") if isinstance(e.get("payload"), dict) else {}
        if _pl.get("endpoint") not in ("prt_safe", "prt_ack", "prt_cell"): pr.append("GUEST_ENDPOINT payload.endpoint invalid")
        if _pl.get("result") not in ("present", "absent"): pr.append("GUEST_ENDPOINT payload.result invalid")
    if et == "ADVISORY_FINDING":
        # Offline rule output.  NOT an observation and NEVER a verified/safety event: it must say so, name its
        # rule, classify itself, state uncertainty, and reference the events it relied upon.
        pl = e.get("payload") if isinstance(e.get("payload"), dict) else {}
        if pl.get("advisory") is not True: pr.append("ADVISORY_FINDING payload.advisory must be true")
        if pl.get("verified") is not False: pr.append("ADVISORY_FINDING payload.verified must be false")
        if pl.get("authority") != "NONE": pr.append("ADVISORY_FINDING payload.authority must be NONE")
        if pl.get("kind") not in ("OBSERVATION", "INFERENCE", "RECOMMENDATION"): pr.append("ADVISORY_FINDING payload.kind invalid")
        if pl.get("confidence") not in ("LOW", "MEDIUM", "HIGH"): pr.append("ADVISORY_FINDING payload.confidence invalid")
        for k in ("rule_id", "title", "uncertainty", "fingerprint"):
            if not isinstance(pl.get(k), str) or not pl.get(k): pr.append("ADVISORY_FINDING payload.%s required" % k)
        if not isinstance(pl.get("source_refs"), list): pr.append("ADVISORY_FINDING payload.source_refs must be a list")
        comp = (e.get("source") or {}).get("component") if isinstance(e.get("source"), dict) else None
        if not (isinstance(comp, str) and comp.startswith("advisor:")): pr.append("ADVISORY_FINDING source.component must start with advisor:")
    if et == "SIM_OBSERVATION":
        # Simulated plant / actuator / twin output.  It must declare itself simulated and non-physical so it
        # can never be mistaken for a physical observation (ACKs, motion, zero-motion flags included).
        pl = e.get("payload") if isinstance(e.get("payload"), dict) else {}
        if pl.get("simulated") is not True: pr.append("SIM_OBSERVATION payload.simulated must be true")
        if pl.get("physical") is not False: pr.append("SIM_OBSERVATION payload.physical must be false")
        if not isinstance(pl.get("model"), str) or not pl.get("model"): pr.append("SIM_OBSERVATION payload.model (producer model id) required")
    sc = e.get("scenario")
    if sc is not None and not isinstance(sc, dict): pr.append("scenario must be an object or null")
    if not isinstance(e.get("payload"), dict): pr.append("payload must be an object")
    return pr
