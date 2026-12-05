"""Message envelope for the observation channel(s) of the QNX Hypervisor deployment model (software side only).

This module defines and validates the BYTES that would cross an inter-guest channel.  It is TRANSPORT-AGNOSTIC and performs no
I/O: which mechanism carries the bytes (shared memory, a virtual device, ...) must come from the installed QNX Hypervisor
documentation and the BSP, is recorded in the deployment model (`channels[].transport` + `transport_evidence_ref`), and is NOT
chosen here.  Nothing in this file is hypervisor evidence by itself.

Layout (little-endian), header 20 bytes + payload + 4 byte trailer:
    magic    4s   b"HVE1"
    version  H    envelope/message version (must equal the channel's configured message.version)
    reserved H    must be 0
    chan     I    crc32 of the channel id string (identity: a message for another channel is rejected)
    seq      I    per-channel sequence number, increments by 1 per message, wraps at 2**32
    clock    B    producer clock-domain code (identifies the domain only; no timestamp is carried and none is ever compared
                  with the receiver's clock)
    mtype    B    message type, must be one of the channel's configured types
    plen     H    payload length, <= configured max_len
    payload  plen bytes
    crc      I    crc32 over header+payload

Direction: observation flows OUT of the safety guest.  The receiver has NO reply API (no control path); `EnvelopeReceiver` only
classifies what it was given.  Staleness is judged ONLY with the receiver's own monotonic clock (silence since the last accepted
message), never by comparing producer and receiver clocks.
"""
import struct, zlib

MAGIC = b"HVE1"
_HDR = struct.Struct("<4sHHIIBBH")
HEADER_LEN = _HDR.size            # 20
TRAILER_LEN = 4
ACCEPTED = ("OK", "GAP_ACCEPTED")


def channel_tag(channel_id):
    return zlib.crc32(channel_id.encode("utf-8")) & 0xFFFFFFFF


def encode(channel_id, version, seq, clock_id, mtype, payload=b""):
    if not isinstance(payload, (bytes, bytearray)) or len(payload) > 0xFFFF:
        raise ValueError("payload must be bytes <= 65535")
    for name, v, hi in (("version", version, 0xFFFF), ("seq", seq, 0xFFFFFFFF), ("clock_id", clock_id, 255), ("mtype", mtype, 255)):
        if not isinstance(v, int) or isinstance(v, bool) or not 0 <= v <= hi:
            raise ValueError("%s out of range" % name)
    head = _HDR.pack(MAGIC, version, 0, channel_tag(channel_id), seq, clock_id, mtype, len(payload))
    body = head + bytes(payload)
    return body + struct.pack("<I", zlib.crc32(body) & 0xFFFFFFFF)


def _after(a, b):
    """True if sequence a is strictly newer than b in 32-bit wrap-around order."""
    return a != b and ((a - b) & 0xFFFFFFFF) < 0x80000000


class EnvelopeReceiver:
    """Classifies received envelopes.  All state is local; nothing is sent back."""

    def __init__(self, channel_id, version, max_len, allowed_types, stale_after_ms=None):
        if not (isinstance(max_len, int) and 1 <= max_len <= 65535):
            raise ValueError("max_len must be 1..65535")
        self.channel_id, self.version, self.max_len = channel_id, version, max_len
        self.allowed_types, self.stale_after_ms = frozenset(allowed_types), stale_after_ms
        self.tag = channel_tag(channel_id)
        self.last_seq = None
        self.last_ok_ms = None
        self.counts = {}
        self.gaps = 0              # number of messages known to be missing (from accepted sequence jumps)

    def _r(self, status, **kw):
        self.counts[status] = self.counts.get(status, 0) + 1
        out = {"status": status}
        out.update(kw)
        return out

    def feed(self, data, rx_mono_ms):
        """rx_mono_ms: the RECEIVER's own monotonic clock reading when the bytes arrived."""
        if not isinstance(data, (bytes, bytearray)) or len(data) < HEADER_LEN + TRAILER_LEN:
            return self._r("TRUNCATED")
        magic, ver, res, chan, seq, clock, mtype, plen = _HDR.unpack_from(data, 0)
        if magic != MAGIC or res != 0:
            return self._r("BAD_MAGIC")
        if ver != self.version:
            return self._r("BAD_VERSION", got=ver)
        if chan != self.tag:
            return self._r("BAD_CHANNEL")
        if plen > self.max_len:
            return self._r("OVERLONG", plen=plen)
        if len(data) != HEADER_LEN + plen + TRAILER_LEN:
            return self._r("BAD_LENGTH")
        (crc,) = struct.unpack_from("<I", data, HEADER_LEN + plen)
        if crc != (zlib.crc32(bytes(data[:HEADER_LEN + plen])) & 0xFFFFFFFF):
            return self._r("BAD_CRC")
        if mtype not in self.allowed_types:
            return self._r("BAD_TYPE", mtype=mtype)
        payload = bytes(data[HEADER_LEN:HEADER_LEN + plen])
        if self.last_seq is None:
            self.last_seq, self.last_ok_ms = seq, rx_mono_ms
            return self._r("OK", seq=seq, clock_id=clock, mtype=mtype, payload=payload)
        if seq == self.last_seq:
            return self._r("DUPLICATE", seq=seq)
        if not _after(seq, self.last_seq):
            return self._r("STALE_SEQ", seq=seq, last=self.last_seq)       # older than something already accepted: replay/reorder
        missing = (seq - self.last_seq - 1) & 0xFFFFFFFF
        self.last_seq, self.last_ok_ms = seq, rx_mono_ms
        if missing:
            self.gaps += missing
            return self._r("GAP_ACCEPTED", seq=seq, missing=missing, clock_id=clock, mtype=mtype, payload=payload)
        return self._r("OK", seq=seq, clock_id=clock, mtype=mtype, payload=payload)

    def silent(self, rx_mono_ms):
        """Staleness of the CHANNEL: no accepted message for stale_after_ms of the receiver's own clock.
        Returns None if never configured/never received (unknown is not 'fresh')."""
        if self.stale_after_ms is None or self.last_ok_ms is None:
            return None
        return (rx_mono_ms - self.last_ok_ms) >= self.stale_after_ms
