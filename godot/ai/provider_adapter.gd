class_name ProviderAdapter
extends RefCounted

## ML / AI provider adapter — readiness contract, NOT a fake provider.
## ============================================================================
## This module is the single place where an external model/provider would be
## registered. None is configured in this build: no model artifact, no trained
## weights, no inference endpoint, no API credential, no provider consent.
## Therefore status is NOT_CONFIGURED and evaluate() stays offline-rule based.
##
## Boundaries (unchanged):
##  - ProductionStats (Welford / z-score / rate) is STATISTICAL, not ML.
##  - AnomalyDetector (EWMA / z-score) is a heuristic baseline, not ML.
##  - Findings from OpsAdvisor are ADVISORY ONLY and carry source/uncertainty.
##  - No method here sends a safety, PLC, robot or AMR command.

const ML_STATE := "NOT_CONFIGURED"
const AI_STATE := "NOT_CONFIGURED"
const AI_MODE := "OFFLINE_RULES"
const BANNER := "ADVISORY ONLY — NO SAFETY CONTROL AUTHORITY"

static func ml_status() -> Dictionary:
	return {
		"state": ML_STATE,
		"model_id": "NOT_AVAILABLE", "model_version": "NOT_AVAILABLE",
		"artifact": "NOT_AVAILABLE", "inference_path": "NOT_AVAILABLE",
		"feature_source": "NOT_AVAILABLE", "evaluation_evidence": "NOT_AVAILABLE",
		"limitations": "No trained model or evaluation evidence in this build.",
		"statistics_note": "Welford/z-score/EWMA are statistical or heuristic methods, NOT machine learning.",
	}

static func ai_status() -> Dictionary:
	return {
		"provider": AI_STATE, "mode": AI_MODE,
		"external_data_sharing": "DISABLED (no provider configured; no consent given)",
		"live_ai_model": false,
		"inference_endpoint": "NOT_AVAILABLE", "credential": "NOT_CONFIGURED",
		"banner": BANNER,
		"authority": "NONE — advisory findings only; no safety/PLC/robot/AMR commands",
	}

## Offline advisory evaluation. Delegates to the evidence-bound rule engine;
## no network call is made and no provider result is invented.
static func evaluate_advisory(ctx: Dictionary) -> Array:
	return OpsAdvisor.evaluate(ctx)
