"""Message-envelope validation for observer channels between hypervisor guests (component 14).

SCOPE: this validates the ENVELOPE of a message that some inter-VM transport has already delivered (identity, version,
length, sequence/correlation, staleness).  It is NOT a transport.  No QNX Hypervisor channel (vdev/shmem/virtio) is
created or used here; which transport the installed product/BSP supports is an unresolved prerequisite.  A message
validated by this code is therefore never evidence that a hypervisor channel works.

Fail-closed: every problem yields a rejection with a reason; nothing is repaired or defaulted.
"""


class Rejected(Exception):
    pass


class ChannelValidator:
    """Per-channel receiver state.  `env` = channel envelope from hypervisor_deployment.json:
    {msg_id:int|str, version:int, max_len:int, stale_after_ms:int}.  Messages are dicts:
    {msg_id, version, seq, corr, sent_t_ns, payload(bytes|str)} where sent_t_ns is on the SENDER guest clock;
    staleness is judged only against a receiver-supplied age measured by the receiver itself (never by subtracting
    clocks of two domains: cross-domain latency is forbidden until a clock sync contract exists)."""

    def __init__(self, env):
        for k in ("msg_id", "version", "max_len", "stale_after_ms"):
            if env.get(k) in (None, ""):
                raise Rejected("envelope incomplete: %s" % k)
        self.env, self.last_seq, self.accepted, self.rejected = env, None, 0, []

    def check(self, msg, receive_age_ms):
        e = self.env
        try:
            if not isinstance(msg, dict): raise Rejected("message is not an object")
            if msg.get("msg_id") != e["msg_id"]: raise Rejected("unexpected msg_id %r" % (msg.get("msg_id"),))
            if msg.get("version") != e["version"]: raise Rejected("version %r != %r" % (msg.get("version"), e["version"]))
            pl = msg.get("payload")
            if not isinstance(pl, (bytes, str)): raise Rejected("payload missing")
            if len(pl) == 0 or len(pl) > e["max_len"]: raise Rejected("payload length %d outside 1..%d" % (len(pl), e["max_len"]))
            seq = msg.get("seq")
            if not isinstance(seq, int) or isinstance(seq, bool) or seq < 0: raise Rejected("seq invalid")
            if self.last_seq is not None and seq <= self.last_seq: raise Rejected("replayed/out-of-order seq %d <= %d" % (seq, self.last_seq))
            if not isinstance(msg.get("corr"), int) or isinstance(msg.get("corr"), bool): raise Rejected("corr missing")
            if not isinstance(receive_age_ms, (int, float)) or isinstance(receive_age_ms, bool) or receive_age_ms < 0: raise Rejected("receiver age unavailable")
            if receive_age_ms > e["stale_after_ms"]: raise Rejected("stale: %s ms > %s ms" % (receive_age_ms, e["stale_after_ms"]))
            gap = self.last_seq is not None and seq != self.last_seq + 1
        except Rejected as ex:
            self.rejected.append(str(ex)); raise
        self.last_seq = seq; self.accepted += 1
        return {"accepted": True, "gap": gap}
