"""Loading and strict validation of config/pulseguard/{targets.json, scenarios/*.json, profiles/*.json}."""
import os, re
from .io import read_json
from .schema import ConfigError, KINDS, QNX_KINDS, VARIANT_CLASSES, EVENT_TYPES, is_isolated_address

PLACEHOLDERS = {"repo", "bin", "run_dir", "logs_dir", "raw_dir", "seed", "iterations", "run_id",
                "events_out", "latency_out", "deploy_dir", "out_dir"}
_ID = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]*$")
_BARE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]*$")

def _need(cond, msg):
    if not cond: raise ConfigError(msg)

def _strs(v): return isinstance(v, list) and all(isinstance(x, str) for x in v)

def _check_placeholders(s, where):
    for k in re.findall(r"\{(\w+)\}", s):
        _need(k in PLACEHOLDERS, "%s: unknown placeholder {%s}" % (where, k))

def validate_target(name, t):
    _need(isinstance(name, str) and _ID.match(name), "target name %r invalid" % (name,))
    _need(isinstance(t, dict), "target %s: must be an object" % name)
    kind = t.get("kind"); _need(kind in KINDS, "target %s: kind must be one of %s" % (name, ", ".join(KINDS)))
    if kind == "replay":
        _need(isinstance(t.get("source_bundle"), str) and t["source_bundle"], "target %s: replay needs source_bundle" % name)
    if kind in QNX_KINDS:
        _need(isinstance(t.get("authorized_isolated"), bool), "target %s: authorized_isolated (boolean) is mandatory for QNX targets" % name)
        c = t.get("connection"); _need(isinstance(c, dict), "target %s: connection{host,user} required" % name)
        _need(isinstance(c.get("host"), str) and c["host"] and isinstance(c.get("user"), str) and c["user"], "target %s: connection.host/user required" % name)
        if "port" in c: _need(isinstance(c["port"], int) and 0 < c["port"] < 65536, "target %s: connection.port invalid" % name)
        if "options" in c: _need(_strs(c["options"]), "target %s: connection.options must be a list of strings" % name)
        if t["authorized_isolated"]:
            _need(is_isolated_address(c["host"]), "target %s: authorized_isolated=true but %r is not a loopback/private address" % (name, c["host"]))
        b = t.get("build", {}); _need(isinstance(b, dict), "target %s: build must be an object" % name)
        if b:
            _need(b.get("mode", "cross") == "cross", "target %s: only build.mode=cross is implemented" % name)
            for k in ("cc_args", "cflags"): _need(k not in b or _strs(b[k]), "target %s: build.%s must be a list of strings" % (name, k))
        d = t.get("deploy", {}); _need(isinstance(d, dict), "target %s: deploy must be an object" % name)
        if "hash_command" in d: _need(isinstance(d["hash_command"], str) and "{path}" in d["hash_command"], "target %s: deploy.hash_command needs {path}" % name)
    return t

def load_targets(path):
    try: d = read_json(path)
    except (OSError, ValueError) as ex: raise ConfigError("cannot read %s: %s" % (path, ex))
    ts = d.get("targets") if isinstance(d, dict) else None
    _need(isinstance(ts, dict) and ts, "%s: targets{} missing or empty" % path)
    return {n: validate_target(n, t) for n, t in ts.items()}

def _validate_parse(p, step_type, where):
    _need(isinstance(p, dict) and isinstance(p.get("format"), str), "%s: parse.format required" % where)
    f = p["format"]
    if step_type == "measure":
        _need(f == "latency_json", "%s: a measure step must use parse.format latency_json (numbers can only come from a raw file)" % where)
        _need(isinstance(p.get("file"), str) and _BARE.match(p["file"]), "%s: parse.file must be a bare file name" % where)
        _need(isinstance(p.get("name"), str) and _ID.match(p["name"]), "%s: parse.name required" % where)
    else:
        _need(f in ("exit_code", "cases", "events_jsonl"), "%s: parse.format must be exit_code, cases or events_jsonl" % where)

def validate_scenario(s):
    _need(isinstance(s, dict), "scenario must be an object")
    sid = s.get("id"); _need(isinstance(sid, str) and _ID.match(sid), "scenario id invalid")
    _need(isinstance(s.get("title"), str) and s["title"], "scenario %s: title required" % sid)
    vs = s.get("variants"); _need(isinstance(vs, dict) and vs, "scenario %s: variants{} required" % sid)
    for cls, v in vs.items():
        w = "scenario %s/%s" % (sid, cls)
        _need(cls in VARIANT_CLASSES, "%s: variant must be one of %s" % (w, ", ".join(VARIANT_CLASSES)))
        _need(isinstance(v, dict) and isinstance(v.get("steps"), list) and v["steps"], "%s: steps[] required" % w)
        seen = set()
        for st in v["steps"]:
            _need(isinstance(st, dict) and isinstance(st.get("id"), str) and _ID.match(st["id"]), "%s: step id invalid" % w)
            _need(st["id"] not in seen, "%s: duplicate step id %s" % (w, st["id"])); seen.add(st["id"])
            t = st.get("type"); sw = "%s/%s" % (w, st["id"])
            _need(t in ("build", "exec", "measure"), "%s: type must be build, exec or measure" % sw)
            if t == "build":
                _need(_strs(st.get("sources")) and st["sources"], "%s: sources[] required" % sw)
                _need(isinstance(st.get("output"), str) and _BARE.match(st["output"]), "%s: output must be a bare file name" % sw)
                for k in ("include", "ldflags"): _need(k not in st or _strs(st[k]), "%s: %s must be a list of strings" % (sw, k))
            else:
                if t == "exec": _need(isinstance(st.get("command"), str) and st["command"], "%s: command required" % sw)
                elif "command" in st: _need(isinstance(st["command"], str), "%s: command must be a string" % sw)
                _need(isinstance(st.get("parse"), dict), "%s: parse required" % sw)
                _validate_parse(st["parse"], t, sw)
                for k in ("deploy_files", "outputs"): _need(k not in st or _strs(st[k]), "%s: %s must be a list of strings" % (sw, k))
                for o in st.get("outputs", []): _need(_BARE.match(o), "%s: outputs must be bare file names" % sw)
                _need(st.get("where", "target") in ("target", "host"), "%s: where must be target or host" % sw)
                if "timeout" in st: _need(isinstance(st["timeout"], int) and st["timeout"] > 0, "%s: timeout must be a positive integer" % sw)
            for k in ("command", "deploy_files"):
                v2 = st.get(k)
                for x in ([v2] if isinstance(v2, str) else (v2 or [])): _check_placeholders(x, sw)
        ex = v.get("expect", []); _need(isinstance(ex, list), "%s: expect must be a list" % w)
        ids = set()
        for e in ex:
            _need(isinstance(e, dict) and isinstance(e.get("id"), str) and _ID.match(e["id"]), "%s: expectation id invalid" % w)
            _need(e["id"] not in ids, "%s: duplicate expectation id %s" % (w, e["id"])); ids.add(e["id"])
            k = e.get("kind"); ew = "%s/expect:%s" % (w, e["id"])
            if k == "events_sequence":
                q = e.get("sequence"); _need(_strs(q) and q, "%s: sequence[] required" % ew)
                for x in q: _need(x in EVENT_TYPES, "%s: unknown event type %r" % (ew, x))
            elif k == "cases_match":
                _need(isinstance(e.get("regex"), str), "%s: regex required" % ew)
                try: re.compile(e["regex"])
                except re.error as ex2: raise ConfigError("%s: bad regex: %s" % (ew, ex2))
                _need("min" not in e or (isinstance(e["min"], int) and e["min"] >= 1), "%s: min must be an integer >= 1" % ew)
            else: raise ConfigError("%s: kind must be events_sequence or cases_match" % ew)
            if "optional_on" in e:
                _need(_strs(e["optional_on"]) and all(c in VARIANT_CLASSES for c in e["optional_on"]), "%s: optional_on must list variant classes" % ew)
    return s

def load_scenarios(dirpath):
    out = {}
    try: names = sorted(os.listdir(dirpath))
    except OSError as ex: raise ConfigError("cannot read %s: %s" % (dirpath, ex))
    for fn in names:
        if not fn.endswith(".json"): continue
        try: s = read_json(os.path.join(dirpath, fn))
        except (OSError, ValueError) as ex: raise ConfigError("cannot read scenario %s: %s" % (fn, ex))
        validate_scenario(s)
        _need(s["id"] == fn[:-5], "scenario file %s: id %r must equal the file name" % (fn, s["id"]))
        out[s["id"]] = s
    _need(out, "no scenarios found in %s" % dirpath)
    return out

def load_run_profile(path):
    try: p = read_json(path)
    except (OSError, ValueError) as ex: raise ConfigError("cannot read profile %s: %s" % (path, ex))
    _need(isinstance(p, dict), "profile %s: must be an object" % path)
    _need(isinstance(p.get("target"), str) and p["target"], "profile %s: target required" % path)
    _need(_strs(p.get("scenarios")) and p["scenarios"], "profile %s: scenarios[] required" % path)
    _need(isinstance(p.get("seed"), int) and not isinstance(p.get("seed"), bool), "profile %s: seed (integer) required" % path)
    _need(isinstance(p.get("iterations"), int) and p["iterations"] > 0, "profile %s: iterations (positive integer) required" % path)
    return p
