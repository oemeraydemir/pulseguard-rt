"""Small, dependency-free file helpers (UTF-8, LF line endings, parent dirs created on write)."""
import json, os

def _mk(path):
    d = os.path.dirname(os.path.abspath(path))
    if d: os.makedirs(d, exist_ok=True)

def read_json(path):
    """Parse a JSON file. Raises ValueError (incl. JSONDecodeError/UnicodeDecodeError) or OSError."""
    with open(path, "r", encoding="utf-8") as f:
        return json.load(f)

def write_json(path, obj):
    _mk(path)
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        json.dump(obj, f, indent=1, ensure_ascii=False)
        f.write("\n")

def write_text(path, text):
    _mk(path)
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)

def read_lines(path):
    """Lines without line terminators. Splits on \\n only (JSON strings may contain U+2028/U+0085)."""
    with open(path, "r", encoding="utf-8") as f:
        text = f.read()
    lines = text.split("\n")
    if lines and lines[-1] == "": lines.pop()
    return [l[:-1] if l.endswith("\r") else l for l in lines]
