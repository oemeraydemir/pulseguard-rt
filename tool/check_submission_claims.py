#!/usr/bin/env python3
"""Claims-discipline check for the submission documents.

Fails (exit 1) when
  * the component status table / stage counts in submission/DEVPOST.md differ from the latest CIKAN/master_*/SUMMARY.md,
  * DEVPOST.md still cites an older master run than the latest one,
  * a document makes an over-claim (15/15, hard-real-time proof, physical acceptance, production authentication, SIL/IEC 61508 certification)
    that is not negated on the same line,
  * a required disclaimer is missing (Component 14 BLOCKED, SIMULATION scope, 'not on QNX', DEMO PKI, 'not claimed' section).
It checks wording and numbers; it does not judge whether the evidence behind them is sufficient.
Usage: python tool/check_submission_claims.py [repo_root]"""
import glob, json, os, re, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

DOCS = ["submission/DEVPOST.md", "submission/CHECKLIST.md", "docs/DEMO_SCRIPT.md", "README.md"]
OVERCLAIMS = [
    (r"\b15\s*/\s*15\b", "'15/15'"),
    (r"\ball\s+15\s+components\s+(are\s+|were\s+)?(complete|completed|done|working|verified|passing)", "'all 15 components complete'"),
    (r"hard[- ]real[- ]time\s+(guarantee|guaranteed|proof|proven|verified|certified)", "hard-real-time proof"),
    (r"physical(ly)?\s+(accepted|acceptance\s+(passed|complete)|verified|validated)", "physical acceptance"),
    (r"production[- ]authenticat(ed|ion)\s+(evidence|tier|bundle)", "production authentication"),
    (r"(SIL\s?[1-4]|IEC\s?61508|ISO\s?26262)\s+(certified|compliant|compliance achieved)", "safety certification"),
    (r"\b(is|are|was|were)\s+certified\b", "certification"),
]
NEG = re.compile(r"\b(no|not|never|nor|neither|without|isn't|doesn't|does not|cannot|can't|nothing|none)\b", re.I)
REQUIRED = [
    (r"Component 14", "Component 14 is named"),
    (r"BLOCKED", "the BLOCKED status appears"),
    (r"SIMULATION", "the SIMULATION scope appears"),
    (r"not on QNX", "the virtual factory is stated as 'not on QNX'"),
    (r"DEMO", "the DEMO class of the PKI appears"),
    (r"intentionally \*not\* claimed", "the 'intentionally not claimed' section exists"),
]


QNX_PLC_CLAIM = re.compile(r"virtual\s+plc[^.\n]{0,80}\b(runs|ran|running|executed|executes)\s+on\s+(the\s+)?(a\s+)?QNX", re.I)


def qnx_plc_evidence(root):
    """True when a VPLC or VPLC-cell guest result under evidence/, CIKAN/ or build/ is classified QNX_GUEST_OBSERVED."""
    genres = []
    try:
        import check_vplc_guest_result as cg
        genres.append(("vplc_guest_check.json", cg.classify))
    except ImportError:
        pass
    try:
        import check_vplc_cell_guest_result as cgcell
        genres.append(("vplc_cell_guest_check.json", cgcell.classify))
    except ImportError:
        pass
    if not genres:
        return False
    for base in ("evidence", "CIKAN", "build"):
        for pattern, classify in genres:
            for f in glob.glob(os.path.join(root, base, "**", pattern), recursive=True):
                try:
                    with open(f) as fh:
                        if classify(json.load(fh))[0] == "QNX_GUEST_OBSERVED":
                            return True
                except (OSError, ValueError):
                    continue
    return False


def latest_master(root):
    c = sorted(glob.glob(os.path.join(root, "CIKAN", "master_*", "SUMMARY.md")))
    return c[-1] if c else None


def parse_summary(path):
    with open(path, encoding="utf-8") as f:
        t = f.read()
    m = re.search(r"Counts \(denominator 15\):\s*(\{.*\})", t)
    counts = json.loads(m.group(1)) if m else None
    st = {}
    for row in re.finditer(r"^\|\s*(S\d+\w*)\s*\|\s*(PASS|BLOCKED|SKIPPED|FAIL|FAILED)\s*\|", t, re.M):
        st[row.group(2)] = st.get(row.group(2), 0) + 1
    return os.path.basename(os.path.dirname(path)), counts, st


def ids(text):
    return sorted(int(x) for x in re.findall(r"(?:^|,)\s*(\d+)(?=\s|,|$)", text.strip()))


def check(root):
    p = []
    texts = {}
    for d in DOCS:
        fp = os.path.join(root, d)
        if os.path.exists(fp):
            with open(fp, encoding="utf-8") as f:
                texts[d] = f.read()
    dev = texts.get("submission/DEVPOST.md")
    if dev is None:
        return ["submission/DEVPOST.md is missing"]
    for d, t in texts.items():
        for ln, line in enumerate(t.splitlines(), 1):
            for rx, name in OVERCLAIMS:
                for m in re.finditer(rx, line, re.I):
                    if not NEG.search(line[:m.start()]):
                        p.append("%s:%d over-claim (%s): %s" % (d, ln, name, line.strip()[:110]))
    for d, t in texts.items():
        for ln, line in enumerate(t.splitlines(), 1):
            m = QNX_PLC_CLAIM.search(line)
            if m and not NEG.search(line[:m.start()]) and not qnx_plc_evidence(root):
                p.append("%s:%d claims the virtual PLC runs on QNX but no vplc_guest_check.json classified QNX_GUEST_OBSERVED exists: %s" % (d, ln, line.strip()[:100]))
    for rx, what in REQUIRED:
        if not re.search(rx, dev):
            p.append("DEVPOST.md: required statement missing: " + what)
    sm = latest_master(root)
    if sm:
        mid, counts, st = parse_summary(sm)
        if counts is None:
            p.append("%s has no Counts line" % mid)
        else:
            mm = re.search(r"Source:\s*`CIKAN/(master_\w+)`", dev)
            if not mm:
                p.append("DEVPOST.md does not cite a master run (expected `CIKAN/%s`)" % mid)
            elif mm.group(1) != mid:
                p.append("DEVPOST.md cites %s but the latest master run is %s" % (mm.group(1), mid))
            for label, key in (("COMPLETE", "COMPLETE"), ("Software verified, held open", "INCOMPLETE"), ("BLOCKED", "BLOCKED")):
                m = re.search(r"\|\s*%s\s*\((\d+)\)\s*\|\s*([^|]*?)\s*\|" % re.escape(label), dev)
                if not m:
                    p.append("DEVPOST.md: status row '%s (N)' not found" % label)
                    continue
                want = sorted(counts.get(key, []))
                if int(m.group(1)) != len(want) or ids(re.sub(r"\s[A-Za-z].*?(?=,\s*\d|$)", "", m.group(2))) != want:
                    p.append("DEVPOST.md: %s says %s %s, master says %d %s" % (label, m.group(1), m.group(2)[:40], len(want), want))
            if counts.get("FAILED"):
                p.append("master run has FAILED components: %s" % counts["FAILED"])
            n = sum(st.values())
            m = re.search(r"(\d+)\s+stage records,\s*(\d+)\s+FAILED\s*\((\d+)\s+PASS,\s*(\d+)\s+BLOCKED,\s*(\d+)\s+SKIPPED\)", dev)
            if not m:
                p.append("DEVPOST.md: stage-count sentence '<N> stage records, <F> FAILED (<a> PASS, <b> BLOCKED, <c> SKIPPED)' not found")
            else:
                got = tuple(int(x) for x in m.groups())
                want = (n, st.get("FAILED", 0) + st.get("FAIL", 0), st.get("PASS", 0), st.get("BLOCKED", 0), st.get("SKIPPED", 0))
                if got != want:
                    p.append("DEVPOST.md stage counts %s differ from the master report %s" % (got, want))
    return p


if __name__ == "__main__":
    root = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
    probs = check(root)
    for x in probs:
        print("FAIL:", x)
    print("SUBMISSION_CLAIMS %s (%d problem%s)" % ("PASS" if not probs else "FAIL", len(probs), "" if len(probs) == 1 else "s"))
    sys.exit(1 if probs else 0)
