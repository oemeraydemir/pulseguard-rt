# ADVISORY_AI_BOUNDARY — PulseGuard RT offline/rule-based AI advisory boundary

Status: authoritative AI advisory contract (2026-11-21). Owner decision D2: AI remains offline/rule-based and advisory-only; no provider, model, external sharing, or safety authority.

---

## 1. Rule-based operation

- `godot/ai/ops_advisor.gd` (`OpsAdvisor`) is a deterministic, offline, rule-based, evidence-grounded diagnostic.
- It never sends, submits, or executes anything; it only returns findings and schema-validated DRAFT proposals for operator review/export.
- `ADVISORY ONLY — NO SAFETY CONTROL AUTHORITY` banner.

## 2. Input provenance

- `OpsAdvisor.evaluate(ctx)` consumes a context dict (state, source_label, age_ms, now_ms, protective_state, stats).
- Source must be `ProductionAdapter.SRC_LIVE` or `SRC_FIXTURE`; otherwise it warns "not fresh live data" and does not proceed.
- No network calls; no provider result is invented.

## 3. Missing-data handling

- Empty state / no valid sorting step ⇒ INFO "Insufficient evidence".
- `protective_stop=true` ⇒ CRITICAL finding (cause not in production telemetry; QNX protective core owns it).
- Absence of findings is not proof of health; many channels are NOT_AVAILABLE.

## 4. Advisory output

- Findings carry severity, title, evidence array, source, timestamp_ms, uncertainty, inspect hints.
- `draft_job(...)` builds a DRAFT production-job proposal; status `DRAFT_NOT_SUBMITTED`, submission_interface `NOT_AVAILABLE`; never submitted or executed.

## 5. Explanation and traceability

- Every finding carries source and uncertainty; outputs are JSON-serializable and traceable to input evidence.

## 6. Statistical anomaly detection

- `AnomalyDetector` (`godot/diagnostics/anomaly_detector.gd`) is an online **statistical / unsupervised** baseline (Welford warm-up, EWMA mean/variance, z-scores, EWMA trend test) plus rule-based observations.
- **It is NOT ML** — no neural network, no trained model. Findings carry `method` = "statistical" or "rule". No confidence percentage produced.
- `ProductionStats` uses Welford/z-score/rate counting — statistical, not ML.

## 7. Provider status

- `ProviderAdapter.ml_status()`/`ai_status()`: state = `NOT_CONFIGURED`; mode = `OFFLINE_RULES`; `external_data_sharing` = `DISABLED (no provider configured; no consent given)`; `live_ai_model=false`.

## 8. Model status

- model_id / model_version / artifact / inference_path / feature_source / evaluation_evidence all = `NOT_AVAILABLE`. No trained model or evaluation evidence in this build.

## 9. External data-sharing restrictions

- No telemetry leaves the process; no provider consent; external sharing disabled.

## 10. Safety-authority boundary

- AI is advisory only: no protective decisions, no auto-clearing latches, no actuator control. It never overrides the QNX protective core.
- Provider/ML addition is blocked by D2 until owner approves and provides consent/credentials.

## 11. Acceptance (AI)

| Item | Status |
|---|---|
| Offline rule-based advisor source | SOURCE-PRESENT |
| Provider NOT_CONFIGURED | confirmed |
| Model inference | NOT_AVAILABLE (absent) |
| External sharing | DISABLED |
| Safety authority | none |
