class_name BridgeClient
extends Node

## Read-only observer over the QNX telemetry bridge TCP stream.
## Driven from the main thread via the Godot-idiomatic non-blocking pattern:
##   - peer.poll() every frame refreshes socket state (closure detection).
##   - data is read only when peer.get_available_bytes() > 0, so nothing ever blocks.
##   - a small state machine handles connect, streaming, and exponential reconnect
##     backoff (1s -> 5s). No data is ever written to the socket.

signal status_changed(new_status: int, detail: String)
signal snapshot_received(snap: Dictionary)
## Emitted for every complete line BEFORE interpretation (raw text + whether it parsed), for observer-only recording.
signal raw_line_received(line: String, parsed_ok: bool)

## Status describes the ACTUAL TCP link state, never the snapshot count.
## CONNECTED is only emitted after peer.poll() reports STATUS_CONNECTED —
## connect_to_host() returning OK merely starts a non-blocking handshake.
enum Status { DISCONNECTED, CONNECTING, CONNECTED, ERROR, RECONNECTING }
enum Mode { IDLE, CONNECTING, CONNECTED, BACKOFF }

const MAX_LINE_BYTES := 8192
const BUFFER_OVERFLOW := MAX_LINE_BYTES * 4
const RECONNECT_MIN := 1.0
const RECONNECT_MAX := 5.0
const READ_CHUNK := 2048

var host := ""
var port := 0
var _status := Status.DISCONNECTED

var _mode := Mode.IDLE
var _peer: StreamPeerTCP = null
var _buf := PackedByteArray()
var _backoff := RECONNECT_MIN
var _backoff_until := 0
var _last_message_msec := -1
var _lines_received := 0
var _parse_errors := 0

func get_status() -> int:
	return _status

func is_connected_to_bridge() -> bool:
	return _status == Status.CONNECTED

func lines_received() -> int:
	return _lines_received

func parse_errors() -> int:
	return _parse_errors

func last_message_age_msec() -> int:
	if _last_message_msec < 0:
		return -1
	return Time.get_ticks_msec() - _last_message_msec

func start(p_host: String, p_port: int):
	stop()
	host = p_host
	port = p_port
	_backoff = RECONNECT_MIN
	_mode = Mode.CONNECTING
	_set_status(Status.CONNECTING, "Connecting to %s:%d" % [host, port])

func stop():
	_mode = Mode.IDLE
	if _peer:
		_peer.disconnect_from_host()
		_peer = null
	_buf = PackedByteArray()
	_set_status(Status.DISCONNECTED, "Stopped")

func _process(_dt: float):
	match _mode:
		Mode.CONNECTING:
			_poll_connecting()
		Mode.CONNECTED:
			_poll_connected()
		Mode.BACKOFF:
			if Time.get_ticks_msec() >= _backoff_until:
				_mode = Mode.CONNECTING
				_set_status(Status.RECONNECTING, "Reconnecting to %s:%d" % [host, port])
		_:
			pass

## Non-blocking handshake. StreamPeerTCP.connect_to_host() returns OK as soon as
## the attempt is *started*, so we must poll until the kernel confirms the TCP
## connection. Reporting CONNECTED earlier would make a DISCONNECTED header
## coexist with a growing snapshot stream (and vice versa).
func _poll_connecting():
	if _peer == null:
		_peer = StreamPeerTCP.new()
		var err := _peer.connect_to_host(host, port)
		if err != OK:
			_peer.disconnect_from_host()
			_peer = null
			_enter_reconnect()
			return
	_peer.poll()
	var st: int = _peer.get_status()
	match st:
		StreamPeerTCP.STATUS_CONNECTED:
			_mode = Mode.CONNECTED
			_set_status(Status.CONNECTED, "Connected to %s:%d" % [host, port])
		StreamPeerTCP.STATUS_ERROR, StreamPeerTCP.STATUS_NONE:
			_enter_reconnect()
		_:
			pass  # STATUS_CONNECTING: handshake still in flight, keep polling

func _poll_connected():
	_peer.poll()
	if _peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
		_enter_reconnect()
		return
	var avail := _peer.get_available_bytes()
	if avail > 0:
		var chunk = _peer.get_data(min(avail, READ_CHUNK))
		if chunk[0] == OK:
			_buf.append_array(chunk[1])
			_drain()
		else:
			_enter_reconnect()

func _drain():
	var start := 0
	while true:
		var nl := -1
		for i in range(start, _buf.size()):
			if _buf[i] == 10:  # '\n'
				nl = i
				break
		if nl == -1:
			break
		var line_bytes := _buf.slice(start, nl)
		start = nl + 1
		if line_bytes.size() > MAX_LINE_BYTES:
			_parse_errors += 1
			continue
		var line_text := line_bytes.get_string_from_utf8()
		var snap = BridgeSnapshot.parse_line(line_text)
		emit_signal("raw_line_received", line_text, snap != null)
		if snap == null:
			_parse_errors += 1
		else:
			_lines_received += 1
			_last_message_msec = Time.get_ticks_msec()
			_backoff = RECONNECT_MIN
			emit_signal("snapshot_received", snap)
	if start > 0:
		_buf = _buf.slice(start)
	if _buf.size() > BUFFER_OVERFLOW:
		_buf = PackedByteArray()
		_parse_errors += 1

func _enter_reconnect():
	_buf = PackedByteArray()
	if _peer:
		_peer.disconnect_from_host()
		_peer = null
	_mode = Mode.BACKOFF
	_set_status(Status.ERROR, "disconnected")
	_schedule_backoff()

func _schedule_backoff():
	_backoff_until = Time.get_ticks_msec() + int(_backoff * 1000.0)
	_backoff = min(_backoff * 2.0, RECONNECT_MAX)

func _set_status(s: int, detail: String):
	_status = s
	emit_signal("status_changed", s, detail)
