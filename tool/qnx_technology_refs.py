#!/usr/bin/env python3
"""Print the QNX API -> source reference table used in docs/QNX_TECHNOLOGY_EVIDENCE.md.

Comments are stripped before matching, so a reference is a real call/use, not a mention in a comment.
Usage: python tool/qnx_technology_refs.py [repo_root]
"""
import glob, os, re, sys

APIS = [
    ("Process discovery without a broker", "name_attach / name_open", r"\bname_attach\s*\(|\bname_open\s*\("),
    ("Synchronous message passing", "MsgSend / MsgReceive / MsgReply", r"\bMsgSend\s*\(|\bMsgReceive\s*\(|\bMsgReply\s*\("),
    ("Non-blocking pulses (heartbeat, ACK, PROTECT)", "MsgSendPulse", r"\bMsgSendPulse\s*\("),
    ("Kernel-enforced send/receive timeout", "TimerTimeout + SIGEV_UNBLOCK_INIT", r"\bTimerTimeout\s*\(|SIGEV_UNBLOCK_INIT"),
    ("Peer-death detection", "_PULSE_CODE_COIDDEATH", r"_PULSE_CODE_COIDDEATH"),
    ("Drift-free cycle timing", "clock_nanosleep + TIMER_ABSTIME", r"\bclock_nanosleep\s*\("),
    ("Real-time scheduling (opt-in PRT_RT=1)", "SCHED_FIFO + mlockall", r"\bSCHED_FIFO\b|\bmlockall\s*\("),
    ("Priority inheritance", "PTHREAD_PRIO_INHERIT", r"\bPTHREAD_PRIO_INHERIT\b"),
]


def strip_comments(src):
    out, inb = [], False
    for line in src.splitlines():
        res, i = "", 0
        while i < len(line):
            if inb:
                j = line.find("*/", i)
                if j < 0:
                    i = len(line)
                else:
                    inb, i = False, j + 2
            else:
                a, b = line.find("/*", i), line.find("//", i)
                if b >= 0 and (a < 0 or b < a):
                    res += line[i:b]; i = len(line)
                elif a >= 0:
                    res += line[i:a]; inb, i = True, a + 2
                else:
                    res += line[i:]; i = len(line)
        out.append(res)
    return out


def table(root):
    files = sorted(glob.glob(os.path.join(root, "src", "*.c")) + glob.glob(os.path.join(root, "src", "*.h")))
    cache = {f: strip_comments(open(f, errors="replace").read()) for f in files}
    rows = []
    for what, api, pat in APIS:
        rx, parts = re.compile(pat), []
        for f in files:
            ln = [i for i, l in enumerate(cache[f], 1) if rx.search(l)]
            if ln:
                parts.append("`%s:%s`" % (os.path.basename(f), ",".join(map(str, ln[:2]))))
        rows.append("| %s | `%s` | %s |" % (what, api, "; ".join(parts) or "—"))
    return rows


if __name__ == "__main__":
    root = sys.argv[1] if len(sys.argv) > 1 else os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    print("\n".join(table(root)))
