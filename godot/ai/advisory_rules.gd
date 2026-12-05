class_name AdvisoryRules
extends RefCounted

## Loads the SHARED offline advisory rule definitions (config/pulseguard/advisory_rules.json), the same file
## tool/pgrt/advisor.py reads, so the Cockpit and the pgrt advisor cannot silently disagree.  If the file is
## missing or malformed, `load_rules()` returns {} and callers must report "advisory unavailable" (never "no
## findings").  Read-only data; no authority.

const REL := "../config/pulseguard/advisory_rules.json"
static var _cache: Dictionary = {}

static func load_rules() -> Dictionary:
	if not _cache.is_empty():
		return _cache
	var path := ProjectSettings.globalize_path("res://").path_join(REL).simplify_path()
	if not FileAccess.file_exists(path):
		return {}
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		return {}
	var d = JSON.parse_string(f.get_as_text())
	if typeof(d) != TYPE_DICTIONARY or str(d.get("schema", "")) != "pulseguard.advisory_rules/1" \
			or typeof(d.get("rules")) != TYPE_DICTIONARY or typeof(d.get("thresholds")) != TYPE_DICTIONARY:
		return {}
	_cache = d
	return _cache
