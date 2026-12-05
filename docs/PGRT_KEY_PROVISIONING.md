# PGRT probe-binding key provisioning (component 8)

What the key does: it lets the verifier check that `target/probe.json` was produced by the trusted probe helper for THIS run/session
(HMAC-SHA256 over session id, single-use nonce, uname, target name). It proves association/authenticity of the probe. It does NOT prove
the processes behaved correctly, that anything was safe, or that physical motion stopped. Bundle integrity `VERIFIED` is a separate,
weaker statement and never implies authentication.

States (tool/pgrt/probe_binding.py): UNBOUND (no binding) · KEY_UNAVAILABLE · MISMATCH · VERIFIED_NO_REPLAY_CHECK · VERIFIED.
A missing key or signature is never reported as authenticated.

## Non-production workflow (safe to run anywhere; the key class is recorded)
    cd tool
    python -m pgrt.probe_binding keygen /secure/dir/test.key TEST          # 32 random bytes, mode 0600, sidecar test.key.meta.json (non_production=true)
    python -m pgrt.probe_binding challenge /secure/dir/ledger.jsonl        # prints a single-use nonce (only its hash is stored)
    python -m pgrt.probe_binding sign /secure/dir/test.key <session_id> <nonce> "<uname>" <target_name>
Verifier host: `PGRT_PROBE_KEY_FILE=/secure/dir/test.key PGRT_NONCE_LEDGER=/secure/dir/ledger.jsonl PGRT_REQUIRE_BOUND_TARGET=1`.
A bundle authenticated with a TEST key must not be presented as production evidence.

## Production procedure (owner action, cannot be done in code)
1. On the owner's key-custody host generate a PRODUCTION key: `keygen <path> PRODUCTION [rotates_kid]`. Never commit it, never copy it into a bundle.
2. Provision it out-of-band (file path only) to the target-side probe helper and to the verifier host; keep the ledger on the verifier host.
3. Rotation: generate a NEW key file naming the key it rotates (`rotates_kid`); keygen refuses to overwrite. Old bundles stay verifiable only with the old key; keep it archived.
4. Run campaigns with `PGRT_REQUIRE_BOUND_TARGET=1`: an unauthenticated QNX_TARGET claim then fails verification.
Until step 1-2 exist production authenticity is BLOCKED by key provisioning; the signing/verification workflow itself is implemented and tested (TestEvidenceNegativeCases).

## Key class is enforced at verification (2026-12-01, component 8)

- `probe_binding.load_key_class(keyfile, key)` reads the DECLARED class (`TEST` | `PRODUCTION`) from `<keyfile>.meta.json`. No sidecar, an unreadable sidecar, a `kid`
  that does not match the key, or any other class value yields `UNKNOWN` (never production).
- `evaluate_binding()` now also returns `key_class` and `production_authenticated` (true only for a valid binding made with a PRODUCTION-class key).
  `authenticated` keeps its meaning: "a key the verifier holds validated this probe".
- `verify_report()` returns `authentication_class` (`NONE` | `NON_PRODUCTION_KEY` | `PRODUCTION_KEY`) and `production_authenticated`.
  `require_production_key=True`, `PGRT_REQUIRE_PRODUCTION_KEY=1`, or a summary carrying `evidence_class: "PRODUCTION"` turns a TEST/UNKNOWN-key authentication into a
  verification failure (INVALID, `verified_tier` None).
- LIMIT: the class is a declaration made at keygen time on the verifier's side. It is not proof of key custody; PRODUCTION signing stays BLOCKED until an owner-controlled
  key custody exists. An HMAC proves possession of a key by the signer. It does not prove that a physical safety action occurred, and a hash manifest does not prove target execution.
- `tool/hil_gate.py` applies the same rule: a key declared TEST can never yield `HIL_PHYSICAL_PASS` (verdict `HIL_PHYSICAL_UNAUTHENTICATED`).
