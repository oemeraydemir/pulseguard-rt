# Binding evidence to the exact sources

**Problem.** An evidence run records a git commit when it can. The development tree is not always a
git checkout and the public repository is produced by a copy step, so a bare `git.commit` can be
empty. A reviewer then cannot tell which sources a result belongs to.

**Mechanism.** `tool/source_manifest.py` hashes every source file (path + SHA-256, text files with
CRLF normalised to LF) and derives one `tree_sha256` from the sorted list. Both evidence runners
(`tool/pg_evidence_run.py`, `tool/pg_guest_evidence.py`) now embed it:

- `summary.json` -> `source_tree` = `{{tree_sha256, file_count, git}}`
- `source_manifest.json` next to the summary (full per-file list)

**Covered:** `src/`, `tool/`, `config/`, `godot/` (scripts, scenes, project), `codelab/`, `.github/`,
`README.md`, `LICENSE`, `CODELAB.md`. **Excluded:** build output, binaries, `evidence/`, `CIKAN/`,
caches, `.git`, `.godot`, files over 2 MB.

## Verify that the public repository equals the tested tree

```sh
# in the development tree, at the time of the evidence run
python tool/source_manifest.py --write evidence/SOURCE_MANIFEST.json

# in a fresh clone of the public repository
python tool/source_manifest.py --verify evidence/SOURCE_MANIFEST.json     # SOURCE_BOUND / SOURCE_MISMATCH

# or compare two checkouts directly
python tool/source_manifest.py --compare ../dev-tree ../pulseguard-rt-public
```

A run's own `source_manifest.json` can be checked the same way:
`python tool/source_manifest.py --verify <run_dir>/source_manifest.json`.

## What this does and does not say

It says the sources in the repository are byte-for-byte (modulo line endings) the sources the run
was made from. It does **not** say the sources are correct, that a run passed, or anything about
hardware. Runs made before this mechanism existed have an empty `git` block and no `source_tree`;
they are not retro-bound.
