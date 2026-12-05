class_name IndustrialAdapter
extends RefCounted

## Extensible INDUSTRIAL SYSTEM adapter registry — observer-only by default.
## ============================================================================
## Covers OPC UA, MQTT, Modbus, MES, WMS, ERP, SCADA, Historian and edge gateways.
## This build has NO verified endpoint, credential, permission or client library
## for any of them. Every adapter therefore reports NOT_CONFIGURED and exposes
## no live data, no write path and no control command.
##
## Extension contract (future):
##   A real adapter subclass must supply an observer endpoint that was verified
##   by its owner, declare its source/provenance and read-only scope, and expose
##   only normalized observations. Control writes / safety commands are OUT OF
##   SCOPE and must never be added to this interface.

const STATUS_NOT_CONFIGURED := "NOT_CONFIGURED"
const STATUS_UNAVAILABLE := "UNAVAILABLE"
const ACCESS_READ_ONLY := "READ_ONLY"
const NO_ENDPOINT := "NOT_AVAILABLE"
const NO_CREDENTIAL := "NOT_CONFIGURED"

const REGISTRY := [
	{"id": "opcua", "name": "OPC UA", "note": "No OPC UA client/server adapter."},
	{"id": "mqtt", "name": "MQTT", "note": "No MQTT broker/client configured."},
	{"id": "modbus", "name": "Modbus", "note": "No Modbus TCP/RTU channel configured."},
	{"id": "mes", "name": "MES", "note": "No MES integration adapter."},
	{"id": "wms", "name": "WMS", "note": "No WMS integration adapter."},
	{"id": "erp", "name": "ERP", "note": "No ERP connector built."},
	{"id": "scada", "name": "SCADA", "note": "Cockpit is a read-only observer, not a SCADA system."},
	{"id": "historian", "name": "Historian / Time-Series", "note": "No data export configured."},
	{"id": "edge_gateway", "name": "Edge Gateway", "note": "No industrial edge gateway adapter."},
	{"id": "plc_physical", "name": "Physical PLC", "provenance": "PHYSICAL", "note": "Adapter boundary exists (src/plc_adapter.h) but the physical adapter is an explicit stub: NOT IMPLEMENTED, never connects. No physical PLC is claimed."},
	{"id": "robot_hil", "name": "Robot / HIL (physical)", "provenance": "PHYSICAL", "note": "No robot or hardware-in-the-loop feed (TwinProvenance.hardware_feed is unset). The four-arm view shows a SIMULATED plant only."},
]

## Provenance of what an adapter would deliver.  The in-process simulated PLC (virtual_cell, reached through the
## simulated PLC adapter) is SIMULATED and is NOT an endpoint listed here; nothing in this registry is verified
## physical hardware.
const PROV_NONE := "NONE"

static func statuses() -> Array:
	var out: Array = []
	for a in REGISTRY:
		out.append({
			"id": str(a["id"]), "name": str(a["name"]),
			"status": STATUS_NOT_CONFIGURED, "endpoint": NO_ENDPOINT,
			"credential": NO_CREDENTIAL, "access": ACCESS_READ_ONLY,
			"live_data": false, "reason": str(a["note"]),
			"provenance": str(a.get("provenance", PROV_NONE)),
		})
	return out

## Read-only observation entry point. No configured adapter -> no data.
static func observe(_adapter_id: String) -> Dictionary:
	return {
		"status": STATUS_UNAVAILABLE, "data": {},
		"reason": "No configured adapter/endpoint; no live integration is claimed."
	}
