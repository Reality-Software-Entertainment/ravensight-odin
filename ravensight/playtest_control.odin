// playtest_control.odin - the playtest pause hook: lets the Ravensight
// playtest runner freeze, slow down or step the game's clock between the
// playtester's decisions. Contract: docs/playtest/PAUSE_HOOK_CONTRACT.md in
// the platform repository; vectors in testdata/pause-hook-vectors.json.
//
// Odin has no engine clock this package could stop, so it pauses nothing by
// itself. It answers the runner and hands the game the scale to run at
// (playtest_time_scale: 0 paused, 0 < s <= 1 slowed or normal). A game that
// registers a handler with set_playtest_time_handler says so in its hello
// and is paused between decisions; a game without one advertises no
// capabilities and is played in real time exactly as before.
//
// Off unless the runner launched the game: it starts only when
// RAVENSIGHT_PLAYTEST_CONTROL, RAVENSIGHT_PLAYTEST_TOKEN and
// RAVENSIGHT_PLAYTEST_RUN_ID are all set (read once, at create) on Windows,
// macOS or Linux. It needs no ingest key and never talks to the Ravensight
// API. The nonce in the control string is the handshake key: kept in
// memory, never sent, never logged, never written anywhere.
//
// The rules (control string, handshake, time core, line protocol) are the
// same as the Unreal plugin's and the C++ SDK's engine free core; the socket
// is non-blocking and polled from playtest_tick.

package ravensight

import "base:runtime"
import "core:crypto"
import "core:crypto/hash"
import "core:crypto/hmac"
import "core:encoding/json"
import "core:math"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import "core:unicode/utf8"

ENV_PLAYTEST_CONTROL :: "RAVENSIGHT_PLAYTEST_CONTROL"

PLAYTEST_PROTOCOL :: 1
PLAYTEST_MAX_LINE_BYTES :: 65536
PLAYTEST_CONNECT_ATTEMPTS :: 40
PLAYTEST_CONNECT_INTERVAL_MS :: 250
PLAYTEST_TIMEOUT_DEFAULT :: 30000
PLAYTEST_TIMEOUT_MIN :: 1000
PLAYTEST_TIMEOUT_MAX :: 300000
PLAYTEST_ADVANCE_MIN :: 1
PLAYTEST_ADVANCE_MAX :: 10000
PLAYTEST_GUARD_EXTRA_MS :: 5000.0

// The game's handler: called with the scale to run at (0 paused) each time
// it changes. Return true once applied, false to refuse (the runner gets an
// error and nothing changes).
Playtest_Time_Handler :: #type proc(scale: f64, user_data: rawptr) -> bool

// The tracked player body in a View3d.
View3d_Player :: struct {
	name:         string, // control characters dropped, cut to 64 characters; empty is sent as "player"
	position:     [3]f64,
	velocity:     [3]f64, // metres per second
	grounded:     bool, // it stands on a floor
	against_wall: bool, // a wall blocked it since the previous read (false when you cannot tell)
}

// The axis aligned bounds of the level's static solid geometry.
View3d_World :: struct {
	min: [3]f64,
	max: [3]f64,
}

// The game's 3D view for the playtest runner's 3D checks (contract section
// 9). Metres, Y up, the engine's own handedness. Read only by the local
// runner that launched the game; nothing is sent to Ravensight.
View3d :: struct {
	camera_position: [3]f64, // the camera the player sees through
	camera_forward:  [3]f64, // any length above 0.000001, sent as unit
	camera_up:       [3]f64,
	obstructed:      bool, // solid geometry within the camera's near plane distance
	obstructed_by:   string, // what is in the way, when obstructed (optional)
	player:          Maybe(View3d_Player), // nil when the game tracks no player body
	world:           Maybe(View3d_World), // nil when the level's bounds are not known
	game_paused:     bool, // the game's own pause (a pause menu), never the runner's
}

// The game's view provider: fills view (zeroed before each call) and
// returns true, or returns false when there is no 3D view right now (no
// camera, a loading screen) or it cannot be read. Strings it sets are only
// read during the call.
Playtest_View_Provider :: #type proc(view: ^View3d, user_data: rawptr) -> bool

// One rendered frame for the playtest runner (contract section 11): the
// whole drawable area of the game's window at its pixel size, as the player
// sees it, encoded as PNG. Read only by the local runner that launched the
// game; nothing is sent to Ravensight.
Playtest_Frame :: struct {
	width:  int, // the PNG's own size in pixels, 1 to 16384 each
	height: int,
	png:    []u8, // the PNG file's bytes, 1 to 16,777,216 of them; copied by the SDK, only read during the call
}

// The game's frame provider, answering at once: fills frame (zeroed before
// each call) and returns true, or returns false when there is no frame
// right now or it cannot be read.
Playtest_Frame_Provider :: #type proc(frame: ^Playtest_Frame, user_data: rawptr) -> bool

// What a deferred frame provider is handed: pass it back once to
// playtest_deliver_frame when the frame is ready. A later delivery, a second
// one, or one after the 2,000 ms capture guard has run out is ignored.
Playtest_Frame_Delivery :: struct {
	core:   ^Playtest_Core,
	ticket: i64,
}

// The game's frame provider for a game that can only read its screen later
// in its frame loop (after drawing): keep delivery and call
// playtest_deliver_frame with it, on the game thread, once the frame is
// drawn. Delivering inside the call answers at once.
Playtest_Deferred_Frame_Provider :: #type proc(delivery: Playtest_Frame_Delivery, user_data: rawptr)

// --- Control string, activation, handshake -----------------------------------

// True for exactly 64 lower case hex characters.
playtest_is_hex64 :: proc(s: string) -> bool {
	if len(s) != 64 {
		return false
	}
	for i in 0 ..< len(s) {
		c := s[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {
			return false
		}
	}
	return true
}

// Exactly tcp://127.0.0.1:<1..65535, no leading zero>/<64 lower case hex>.
// The nonce is a slice of value.
playtest_parse_control :: proc(value: string) -> (port: int, nonce: string, ok: bool) {
	PREFIX :: "tcp://127.0.0.1:"
	if !strings.has_prefix(value, PREFIX) {
		return
	}
	rest := value[len(PREFIX):]
	slash := strings.index_byte(rest, '/')
	if slash < 1 || slash > 5 || rest[0] == '0' {
		return
	}
	n := 0
	for i in 0 ..< slash {
		c := rest[i]
		if c < '0' || c > '9' {
			return
		}
		n = n * 10 + int(c - '0')
	}
	if n < 1 || n > 65535 {
		return
	}
	hex := rest[slash + 1:]
	if !playtest_is_hex64(hex) {
		return
	}
	return n, hex, true
}

// Whether the hook starts: a valid control string, a token and a run id, a
// desktop platform, and not switched off by the game.
playtest_should_activate :: proc(control, token, run_id, platform: string, switched_off: bool) -> bool {
	if switched_off || platform != "desktop" {
		return false
	}
	if len(token) == 0 || len(run_id) == 0 {
		return false
	}
	_, _, ok := playtest_parse_control(control)
	return ok
}

// "desktop" on Windows, macOS and Linux, else "other".
playtest_platform :: proc() -> string {
	when ODIN_OS == .Windows || ODIN_OS == .Linux {
		return "desktop"
	} else when ODIN_OS == .Darwin {
		when ODIN_PLATFORM_SUBTARGET == .Default {
			return "desktop"
		} else {
			return "other"
		}
	} else {
		return "other"
	}
}

@(private = "file")
hex_value :: proc(c: u8) -> u8 {
	switch c {
	case '0' ..= '9':
		return c - '0'
	case 'a' ..= 'f':
		return c - 'a' + 10
	}
	return 0
}

@(private = "file")
HEX_DIGITS := "0123456789abcdef"

// proof(label, challenge): HMAC-SHA256 keyed with the nonce's 32 bytes over
// "label|challenge", as 64 lower case hex characters.
playtest_proof :: proc(nonce_hex, label, challenge: string, allocator := context.allocator) -> string {
	key: [32]u8
	for i in 0 ..< min(32, len(nonce_hex) / 2) {
		key[i] = hex_value(nonce_hex[2 * i]) << 4 | hex_value(nonce_hex[2 * i + 1])
	}
	message := strings.concatenate({label, "|", challenge}, context.temp_allocator)
	digest: [32]u8
	hmac.sum(hash.Algorithm.SHA256, digest[:], transmute([]u8)message, key[:])
	out := make([]u8, 64, allocator)
	for b, i in digest {
		out[2 * i] = HEX_DIGITS[b >> 4]
		out[2 * i + 1] = HEX_DIGITS[b & 0xF]
	}
	crypto.zero_explicit(&key, size_of(key))
	return string(out)
}

// Constant time comparison of two well formed hex strings (shape first).
playtest_same_hex :: proc(a, b: string) -> bool {
	if !playtest_is_hex64(a) || !playtest_is_hex64(b) || len(a) != len(b) {
		return false
	}
	return crypto.compare_constant_time(transmute([]u8)a, transmute([]u8)b) == 1
}

// A fresh challenge: 32 bytes from the system's cryptographic generator
// (core:crypto rand_bytes: BCryptGenRandom on Windows, arc4random_buf on
// macOS, the getrandom system call on Linux; a failure panics, never a
// weaker source).
playtest_new_challenge :: proc(allocator := context.allocator) -> string {
	raw: [32]u8
	crypto.rand_bytes(raw[:])
	out := make([]u8, 64, allocator)
	for b, i in raw {
		out[2 * i] = HEX_DIGITS[b >> 4]
		out[2 * i + 1] = HEX_DIGITS[b & 0xF]
	}
	return string(out)
}

// One line as strict JSON: valid UTF-8, nothing after the value.
playtest_parse_line :: proc(line: string, allocator := context.allocator) -> (value: json.Value, ok: bool) {
	if !utf8.valid_string(line) {
		return
	}
	p := json.make_parser_from_string(line, .JSON, false, allocator)
	v, err := json.parse_value(&p)
	if err != nil || p.curr_token.kind != .EOF {
		json.destroy_value(v, allocator)
		return
	}
	return v, true
}

@(private = "file")
get :: proc(v: json.Value, key: string) -> (json.Value, bool) {
	obj, is_obj := v.(json.Object)
	if !is_obj {
		return nil, false
	}
	return obj[key]
}

@(private = "file")
get_string :: proc(v: json.Value, key: string) -> (string, bool) {
	x, has := get(v, key)
	if !has {
		return "", false
	}
	s, is_string := x.(json.String)
	return string(s), is_string
}

// An integral JSON number (an integral float counts), else false.
playtest_int_of :: proc(v: json.Value) -> (i64, bool) {
	#partial switch x in v {
	case json.Float:
		f := f64(x)
		if math.is_nan(f) || math.is_inf(f) || math.floor(f) != f || abs(f) > 9e15 {
			return 0, false
		}
		return i64(f), true
	case json.Integer:
		return i64(x), true
	}
	return 0, false
}

// Step 3: the game's check of the runner's answer to its hello. The
// game_proof to send, or false to close and resume.
playtest_verify_runner_answer :: proc(m: json.Value, nonce, game_challenge: string, allocator := context.allocator) -> (game_proof: string, ok: bool) {
	if _, is_obj := m.(json.Object); !is_obj {
		return
	}
	if v, has := get_string(m, "jsonrpc"); !has || v != "2.0" {
		return
	}
	if _, has := get(m, "method"); has {
		return
	}
	id_value, has_id := get(m, "id")
	id, int_id := playtest_int_of(id_value)
	if !has_id || !int_id || id != 0 {
		return
	}
	r, has_result := get(m, "result")
	if _, is_obj := r.(json.Object); !has_result || !is_obj {
		return
	}
	pv, _ := get(r, "protocol")
	protocol, int_protocol := playtest_int_of(pv)
	if !int_protocol || protocol != PLAYTEST_PROTOCOL {
		return
	}
	runner_proof, _ := get_string(r, "runner_proof")
	expected := playtest_proof(nonce, "runner", game_challenge, context.temp_allocator)
	if !playtest_same_hex(runner_proof, expected) {
		return
	}
	runner_challenge, _ := get_string(r, "runner_challenge")
	if !playtest_is_hex64(runner_challenge) || runner_challenge == game_challenge {
		return
	}
	return playtest_proof(nonce, "game", runner_challenge, allocator), true
}

// --- JSON writing -------------------------------------------------------------

@(private = "file")
write_number :: proc(b: ^strings.Builder, f: f64) {
	if math.is_nan(f) || math.is_inf(f) {
		strings.write_string(b, "null") // JSON has no NaN or infinity
		return
	}
	if math.floor(f) == f && abs(f) < 9e15 {
		strings.write_i64(b, i64(f))
		return
	}
	buf: [64]u8
	text := strconv.write_float(buf[:], f, 'g', -1, 64)
	// write_float signs positive numbers ("+0.25"), which JSON does not allow.
	if len(text) > 0 && text[0] == '+' {
		text = text[1:]
	}
	strings.write_string(b, text)
}

@(private = "file")
write_escaped :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		c := s[i]
		switch {
		case c == '"':
			strings.write_string(b, `\"`)
		case c == '\\':
			strings.write_string(b, `\\`)
		case c < 0x20:
			strings.write_string(b, `\u00`)
			strings.write_byte(b, HEX_DIGITS[c >> 4])
			strings.write_byte(b, HEX_DIGITS[c & 0xF])
		case:
			strings.write_byte(b, c)
		}
	}
	strings.write_byte(b, '"')
}

@(private = "file")
write_value :: proc(b: ^strings.Builder, v: json.Value) {
	switch x in v {
	case json.Null:
		strings.write_string(b, "null")
	case json.Boolean:
		strings.write_string(b, x ? "true" : "false")
	case json.Integer:
		strings.write_i64(b, i64(x))
	case json.Float:
		write_number(b, f64(x))
	case json.String:
		write_escaped(b, string(x))
	case json.Array:
		strings.write_byte(b, '[')
		for item, i in x {
			if i > 0 {
				strings.write_byte(b, ',')
			}
			write_value(b, item)
		}
		strings.write_byte(b, ']')
	case json.Object:
		strings.write_byte(b, '{')
		first := true
		for k, item in x {
			if !first {
				strings.write_byte(b, ',')
			}
			first = false
			write_escaped(b, k)
			strings.write_byte(b, ':')
			write_value(b, item)
		}
		strings.write_byte(b, '}')
	case:
		strings.write_string(b, "null")
	}
}

// --- The 3D view (contract section 9) ------------------------------------------

PLAYTEST_VIEW3D_MAX_BYTES :: 4096
PLAYTEST_VIEW3D_MAX_NAME_CHARS :: 64
PLAYTEST_VIEW3D_MAX_ABS :: 1000000.0
PLAYTEST_VIEW3D_MIN_DIRECTION :: 0.000001
PLAYTEST_VIEW3D_DECIMALS :: 3

// Rounded to 3 decimals, half away from zero, never -0.
playtest_round3 :: proc(v: f64) -> f64 {
	r := math.round(v * 1000) / 1000
	return r == 0 ? 0 : r
}

// A name without control characters (below U+0020, and U+007F), cut to 64
// code points. UTF-8 in and out: a sequence is never split, and a byte that
// is not part of a well formed sequence is dropped.
playtest_clean_name :: proc(s: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	count := 0
	i := 0
	for i < len(s) && count < PLAYTEST_VIEW3D_MAX_NAME_CHARS {
		c := s[i]
		n := 0
		switch {
		case c < 0x80:
			n = 1
		case c >> 5 == 0x6:
			n = 2
		case c >> 4 == 0xE:
			n = 3
		case c >> 3 == 0x1E:
			n = 4
		}
		whole := n > 0 && i + n <= len(s)
		for k := 1; whole && k < n; k += 1 {
			whole = s[i + k] >> 6 == 0x2
		}
		if !whole {
			i += 1
			continue
		}
		if !(n == 1 && (c < 0x20 || c == 0x7f)) {
			strings.write_string(&b, s[i:i + n])
			count += 1
		}
		i += n
	}
	return strings.to_string(b)
}

@(private = "file")
view3d_vec_ok :: proc(v: [3]f64) -> bool {
	for n in v {
		if math.is_nan(n) || math.is_inf(n) || abs(n) > PLAYTEST_VIEW3D_MAX_ABS {
			return false
		}
	}
	return true
}

@(private = "file")
view3d_round :: proc(v: [3]f64) -> [3]f64 {
	return {playtest_round3(v[0]), playtest_round3(v[1]), playtest_round3(v[2])}
}

// A unit direction, rounded; false when it is shorter than 0.000001.
@(private = "file")
view3d_unit :: proc(v: [3]f64) -> ([3]f64, bool) {
	l := math.sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2])
	if !(l >= PLAYTEST_VIEW3D_MIN_DIRECTION) {
		return {}, false
	}
	return view3d_round(v / l), true
}

@(private = "file")
write_vec3 :: proc(b: ^strings.Builder, v: [3]f64) {
	strings.write_byte(b, '[')
	for n, i in v {
		if i > 0 {
			strings.write_byte(b, ',')
		}
		write_number(b, n)
	}
	strings.write_byte(b, ']')
}

// The view3d object the SDK answers (vectors view3d.encode) as JSON text,
// or ok = false for no view (JSON null).
playtest_encode_view3d :: proc(view: View3d, allocator := context.allocator) -> (text: string, ok: bool) {
	if !view3d_vec_ok(view.camera_position) || !view3d_vec_ok(view.camera_forward) || !view3d_vec_ok(view.camera_up) {
		return "", false
	}
	forward, forward_ok := view3d_unit(view.camera_forward)
	up, up_ok := view3d_unit(view.camera_up)
	if !forward_ok || !up_ok {
		return "", false
	}
	player, has_player := view.player.?
	if has_player && (!view3d_vec_ok(player.position) || !view3d_vec_ok(player.velocity)) {
		return "", false
	}
	world, has_world := view.world.?
	if has_world && (!view3d_vec_ok(world.min) || !view3d_vec_ok(world.max)) {
		return "", false
	}
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"camera":{"position":`)
	write_vec3(&b, view3d_round(view.camera_position))
	strings.write_string(&b, `,"forward":`)
	write_vec3(&b, forward)
	strings.write_string(&b, `,"up":`)
	write_vec3(&b, up)
	strings.write_string(&b, `,"obstructed":`)
	strings.write_string(&b, view.obstructed ? "true" : "false")
	if view.obstructed {
		by := playtest_clean_name(view.obstructed_by, allocator)
		defer delete(by, allocator)
		if len(by) > 0 {
			strings.write_string(&b, `,"obstructed_by":`)
			write_escaped(&b, by)
		}
	}
	strings.write_byte(&b, '}')
	if has_player {
		name := playtest_clean_name(player.name, allocator)
		defer delete(name, allocator)
		strings.write_string(&b, `,"player":{"name":`)
		write_escaped(&b, len(name) > 0 ? name : "player")
		strings.write_string(&b, `,"position":`)
		write_vec3(&b, view3d_round(player.position))
		strings.write_string(&b, `,"velocity":`)
		write_vec3(&b, view3d_round(player.velocity))
		strings.write_string(&b, `,"grounded":`)
		strings.write_string(&b, player.grounded ? "true" : "false")
		strings.write_string(&b, `,"against_wall":`)
		strings.write_string(&b, player.against_wall ? "true" : "false")
		strings.write_byte(&b, '}')
	}
	if has_world {
		lo, hi := view3d_round(world.min), view3d_round(world.max)
		if lo[0] <= hi[0] && lo[1] <= hi[1] && lo[2] <= hi[2] {
			strings.write_string(&b, `,"world":{"min":`)
			write_vec3(&b, lo)
			strings.write_string(&b, `,"max":`)
			write_vec3(&b, hi)
			strings.write_byte(&b, '}')
		}
	}
	strings.write_string(&b, `,"game_paused":`)
	strings.write_string(&b, view.game_paused ? "true" : "false")
	strings.write_byte(&b, '}')
	if strings.builder_len(b) > PLAYTEST_VIEW3D_MAX_BYTES {
		strings.builder_destroy(&b)
		return "", false
	}
	return strings.to_string(b), true
}

// --- Game frames (contract section 11) ------------------------------------------

PLAYTEST_FRAME_CHUNK_BYTES :: 36864
PLAYTEST_FRAME_MAX_BYTES :: 16777216
PLAYTEST_FRAME_MAX_SIDE :: 16384
PLAYTEST_FRAME_CAPTURE_GUARD_MS :: 2000.0

@(private = "file")
BASE64_DIGITS := "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

// Standard base64 (RFC 4648, "+" and "/", padded), written to b.
playtest_write_base64 :: proc(b: ^strings.Builder, data: []u8) {
	i := 0
	for ; i + 3 <= len(data); i += 3 {
		v := u32(data[i]) << 16 | u32(data[i + 1]) << 8 | u32(data[i + 2])
		strings.write_byte(b, BASE64_DIGITS[v >> 18 & 63])
		strings.write_byte(b, BASE64_DIGITS[v >> 12 & 63])
		strings.write_byte(b, BASE64_DIGITS[v >> 6 & 63])
		strings.write_byte(b, BASE64_DIGITS[v & 63])
	}
	switch len(data) - i {
	case 1:
		v := u32(data[i]) << 16
		strings.write_byte(b, BASE64_DIGITS[v >> 18 & 63])
		strings.write_byte(b, BASE64_DIGITS[v >> 12 & 63])
		strings.write_string(b, "==")
	case 2:
		v := u32(data[i]) << 16 | u32(data[i + 1]) << 8
		strings.write_byte(b, BASE64_DIGITS[v >> 18 & 63])
		strings.write_byte(b, BASE64_DIGITS[v >> 12 & 63])
		strings.write_byte(b, BASE64_DIGITS[v >> 6 & 63])
		strings.write_byte(b, '=')
	}
}

// A frame the SDK may keep: sides 1 to 16,384, 1 to 16,777,216 bytes.
playtest_frame_in_limits :: proc(f: Playtest_Frame) -> bool {
	return(
		f.width >= 1 &&
		f.width <= PLAYTEST_FRAME_MAX_SIDE &&
		f.height >= 1 &&
		f.height <= PLAYTEST_FRAME_MAX_SIDE &&
		len(f.png) >= 1 &&
		len(f.png) <= PLAYTEST_FRAME_MAX_BYTES \
	)
}

// --- The time core --------------------------------------------------------------

@(private = "file")
Playtest_Advance :: struct {
	id:          i64,
	ms:          f64,
	timeout:     i64,
	start_clock: f64,
	start_real:  f64,
	guard:       f64,
}

// The engine neutral state machine. apply (when set) is asked before every
// change of the scale the game runs at, and may refuse it.
Playtest_Core :: struct {
	paused:      bool,
	scale:       f64,
	initial:     f64,
	clock_ms:    f64,
	frames:      i64,
	apply:       Playtest_Time_Handler,
	apply_data:  rawptr,
	out:         [dynamic]string,
	real_now:    f64,
	watchdog_at: f64,
	timeout_ms:  i64,
	advancing:   bool,
	adv:         Playtest_Advance,
	// The game's 3D view for state with view3d true (contract section 9);
	// nil when the game offers none.
	view_provider: Playtest_View_Provider,
	view_data:     rawptr,
	// The game's frames (contract section 11): an immediate provider answers
	// inside the request, a deferred one later through playtest_deliver_frame.
	// At most one is set; with neither, frame is an unknown method.
	frame_provider:          Playtest_Frame_Provider,
	deferred_frame_provider: Playtest_Deferred_Frame_Provider,
	frame_data:              rawptr,
	capturing:               bool, // a capture waits for its frame
	capture_id:              i64, // the request id it answers
	capture_start:           f64, // real ms when it was asked
	capture_ticket:          i64, // the delivery it waits for; bumped on every capture and when it ends
	frame_id:                i64, // the current frame's id, 0 before the first one
	frame_width:             int,
	frame_height:            int,
	frame_png:               [dynamic]u8,
}

playtest_core_init :: proc(c: ^Playtest_Core, initial_scale := 1.0, apply: Playtest_Time_Handler = nil, apply_data: rawptr = nil, allocator := context.allocator) {
	c^ = Playtest_Core {
		scale       = initial_scale,
		initial     = initial_scale,
		apply       = apply,
		apply_data  = apply_data,
		out         = make([dynamic]string, allocator),
		frame_png   = make([dynamic]u8, allocator),
		watchdog_at = -1,
		timeout_ms  = PLAYTEST_TIMEOUT_DEFAULT,
	}
}

playtest_core_destroy :: proc(c: ^Playtest_Core) {
	for s in c.out {
		delete(s, c.out.allocator)
	}
	delete(c.out)
	delete(c.frame_png)
}

playtest_core_engine_scale :: proc(c: ^Playtest_Core) -> f64 {
	return c.paused ? 0 : c.scale
}

playtest_core_busy :: proc(c: ^Playtest_Core) -> bool {
	return c.advancing || c.capturing
}

// Whether the game offers frames: a frame provider of either form.
playtest_core_offers_frame :: proc(c: ^Playtest_Core) -> bool {
	return c.frame_provider != nil || c.deferred_frame_provider != nil
}

// The state's keys; with_frame_count false leaves out "frame" (a frame
// answer puts the frame object there instead).
@(private = "file")
write_state :: proc(b: ^strings.Builder, c: ^Playtest_Core, with_frame_count := true) {
	strings.write_string(b, `"paused":`)
	strings.write_string(b, c.paused ? "true" : "false")
	strings.write_string(b, `,"scale":`)
	write_number(b, c.scale)
	strings.write_string(b, `,"clock_ms":`)
	write_number(b, c.clock_ms)
	if with_frame_count {
		strings.write_string(b, `,"frame":`)
		strings.write_i64(b, c.frames)
	}
}

// {id, offset, data} of the current frame from offset (with width, height
// and bytes for a capture), as the value of the answer's "frame".
@(private = "file")
write_frame_chunk :: proc(b: ^strings.Builder, c: ^Playtest_Core, offset: int, with_size: bool) {
	strings.write_string(b, `{"id":`)
	strings.write_i64(b, c.frame_id)
	if with_size {
		strings.write_string(b, `,"width":`)
		strings.write_int(b, c.frame_width)
		strings.write_string(b, `,"height":`)
		strings.write_int(b, c.frame_height)
		strings.write_string(b, `,"bytes":`)
		strings.write_int(b, len(c.frame_png))
	}
	strings.write_string(b, `,"offset":`)
	strings.write_int(b, offset)
	strings.write_string(b, `,"data":"`)
	count := min(PLAYTEST_FRAME_CHUNK_BYTES, len(c.frame_png) - offset)
	playtest_write_base64(b, c.frame_png[offset:offset + count])
	strings.write_string(b, `"}`)
}

// A capture's answer: a frame in limits becomes the current one (a new id),
// anything else answers null and keeps the current frame.
@(private = "file")
capture_answer :: proc(c: ^Playtest_Core, id: i64, frame: Playtest_Frame, has_frame: bool, allocator: runtime.Allocator) -> string {
	kept := has_frame && playtest_frame_in_limits(frame)
	if kept {
		resize(&c.frame_png, len(frame.png))
		copy(c.frame_png[:], frame.png)
		c.frame_width = frame.width
		c.frame_height = frame.height
		c.frame_id += 1
	}
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"jsonrpc":"2.0","id":`)
	strings.write_i64(&b, id)
	strings.write_string(&b, `,"result":{`)
	write_state(&b, c, false)
	strings.write_string(&b, `,"frame":`)
	if kept {
		write_frame_chunk(&b, c, 0, true)
	} else {
		strings.write_string(&b, "null")
	}
	strings.write_string(&b, "}}")
	return strings.to_string(b)
}

// Ends the waiting capture with this frame (or none): its answer joins the
// lines waiting to be sent, and any later delivery is ignored.
@(private = "file")
finish_capture :: proc(c: ^Playtest_Core, frame: Playtest_Frame, has_frame: bool) {
	c.capturing = false
	c.capture_ticket += 1
	append(&c.out, capture_answer(c, c.capture_id, frame, has_frame, c.out.allocator))
}

// Hands a deferred frame provider's frame back (has_frame false: no frame).
// Call it once, on the game thread, with the delivery the provider was
// given; frame.png is copied before it returns. A second call, a call after
// the 2,000 ms capture guard, or after the runner went away is ignored.
playtest_deliver_frame :: proc(delivery: Playtest_Frame_Delivery, frame: Playtest_Frame, has_frame := true) {
	c := delivery.core
	if c == nil || !c.capturing || delivery.ticket != c.capture_ticket {
		return
	}
	finish_capture(c, frame, has_frame)
}

// frame: a capture (no id and no offset) or a chunk of the current frame.
@(private = "file")
handle_frame :: proc(c: ^Playtest_Core, id: i64, id_value, params: json.Value, allocator: runtime.Allocator) -> (answer: string, deferred: bool) {
	id_param, has_id := get(params, "id")
	offset_param, has_offset := get(params, "offset")
	if has_id || has_offset {
		fid, int_fid := playtest_int_of(id_param)
		offset, int_offset := playtest_int_of(offset_param)
		if !has_id || !has_offset || !int_fid || !int_offset || c.frame_id == 0 || fid != c.frame_id || offset < 0 || offset >= i64(len(c.frame_png)) {
			return answer_error(id_value, -32602, "id must be the current frame and offset inside it", allocator), false
		}
		if c.paused && c.watchdog_at >= 0 {
			arm(c, c.timeout_ms)
		}
		b := strings.builder_make(allocator)
		strings.write_string(&b, `{"jsonrpc":"2.0","id":`)
		strings.write_i64(&b, id)
		strings.write_string(&b, `,"result":{`)
		write_state(&b, c, false)
		strings.write_string(&b, `,"frame":`)
		write_frame_chunk(&b, c, int(offset), false)
		strings.write_string(&b, "}}")
		return strings.to_string(b), false
	}
	if c.paused && c.watchdog_at >= 0 {
		arm(c, c.timeout_ms)
	}
	if c.frame_provider != nil {
		// A provider that fails, or a frame out of limits, answers null.
		frame: Playtest_Frame
		ok := c.frame_provider(&frame, c.frame_data)
		return capture_answer(c, id, frame, ok, allocator), false
	}
	c.capturing = true
	c.capture_id = id
	c.capture_start = c.real_now
	c.capture_ticket += 1
	c.deferred_frame_provider(Playtest_Frame_Delivery{c, c.capture_ticket}, c.frame_data)
	if !c.capturing {
		// Delivered inside the call: answer now, not from a frame.
		line := pop(&c.out)
		defer delete(line, c.out.allocator)
		return strings.clone(line, allocator), false
	}
	return "", true
}

// The state as a JSON object.
playtest_core_state :: proc(c: ^Playtest_Core, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_byte(&b, '{')
	write_state(&b, c)
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

@(private = "file")
answer_ok :: proc(c: ^Playtest_Core, id: i64, allocator: runtime.Allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"jsonrpc":"2.0","id":`)
	strings.write_i64(&b, id)
	strings.write_string(&b, `,"result":{`)
	write_state(&b, c)
	strings.write_string(&b, "}}")
	return strings.to_string(b)
}

@(private = "file")
answer_error :: proc(id: json.Value, code: int, message: string, allocator: runtime.Allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"jsonrpc":"2.0","id":`)
	write_value(&b, id)
	strings.write_string(&b, `,"error":{"code":`)
	strings.write_int(&b, code)
	strings.write_string(&b, `,"message":`)
	write_escaped(&b, message)
	strings.write_string(&b, "}}")
	return strings.to_string(b)
}

@(private = "file")
arm :: proc(c: ^Playtest_Core, t: i64) {
	c.timeout_ms = t
	c.watchdog_at = c.real_now + f64(t)
}

// Asks the game's handler, when the scale the game runs at changes; false
// when it refused.
@(private = "file")
ask :: proc(c: ^Playtest_Core, target: f64) -> bool {
	if c.apply == nil || abs(target - playtest_core_engine_scale(c)) <= 1e-9 {
		return true
	}
	return c.apply(target, c.apply_data)
}

// A runner's request: a refusal leaves the state as it was.
@(private = "file")
move :: proc(c: ^Playtest_Core, paused: bool, scale: f64) -> bool {
	if !ask(c, paused ? 0 : scale) {
		return false
	}
	c.paused = paused
	c.scale = scale
	return true
}

// The watchdog or a lost runner (contract section 4, rules 1 and 2): the
// handler is asked once and the game runs at scale whatever it answers.
// true when the handler refused.
@(private = "file")
force_run :: proc(c: ^Playtest_Core, scale: f64) -> (refused: bool) {
	refused = !ask(c, scale)
	c.paused = false
	c.scale = scale
	return
}

@(private = "file")
timeout_param :: proc(params: json.Value) -> (t: i64, ok: bool) {
	v, has := get(params, "timeout_ms")
	if !has {
		return PLAYTEST_TIMEOUT_DEFAULT, true
	}
	n, is_int := playtest_int_of(v)
	if !is_int || n < PLAYTEST_TIMEOUT_MIN || n > PLAYTEST_TIMEOUT_MAX {
		return 0, false
	}
	return n, true
}

// Handles one request. The answer (owned by the caller), or deferred = true
// when it comes later (advance, a deferred frame capture) through the lines
// waiting to be sent.
playtest_core_handle :: proc(c: ^Playtest_Core, request: json.Value, allocator := context.allocator) -> (answer: string, deferred: bool) {
	raw_id, has_id := get(request, "id")
	id, int_id := playtest_int_of(raw_id)
	method, has_method := get_string(request, "method")
	if !int_id || !has_method {
		return answer_error(has_id ? raw_id : nil, -32600, "invalid request", allocator), false
	}
	id_value := json.Value(json.Float(f64(id)))
	params := json.Value(json.Object{})
	if p, has_params := get(request, "params"); has_params {
		if _, is_obj := p.(json.Object); !is_obj {
			return answer_error(id_value, -32602, "params must be an object", allocator), false
		}
		params = p
	}
	switch method {
	case "pause":
		t, ok := timeout_param(params)
		if !ok {
			return answer_error(id_value, -32602, "timeout_ms out of range", allocator), false
		}
		if !move(c, true, c.scale) {
			return answer_error(id_value, -32000, "the game refused to pause", allocator), false
		}
		arm(c, t)
		return answer_ok(c, id, allocator), false
	case "resume":
		if !move(c, false, c.scale) {
			return answer_error(id_value, -32000, "the game refused to resume", allocator), false
		}
		c.watchdog_at = -1
		return answer_ok(c, id, allocator), false
	case "time_scale":
		sv, _ := get(params, "scale")
		s: f64
		is_num := false
		#partial switch x in sv {
		case json.Float:
			s, is_num = f64(x), true
		case json.Integer:
			s, is_num = f64(x), true
		}
		if !is_num || !(s > 0) || s > 1 {
			return answer_error(id_value, -32602, "scale must be above 0 and at most 1", allocator), false
		}
		if !move(c, c.paused, s) {
			return answer_error(id_value, -32000, "the game refused the scale", allocator), false
		}
		return answer_ok(c, id, allocator), false
	case "advance":
		mv, _ := get(params, "ms")
		ms, int_ms := playtest_int_of(mv)
		if !int_ms || ms < PLAYTEST_ADVANCE_MIN || ms > PLAYTEST_ADVANCE_MAX {
			return answer_error(id_value, -32602, "ms out of range", allocator), false
		}
		t, ok := timeout_param(params)
		if !ok {
			return answer_error(id_value, -32602, "timeout_ms out of range", allocator), false
		}
		if !move(c, false, c.scale) {
			return answer_error(id_value, -32000, "the game refused to run", allocator), false
		}
		c.watchdog_at = -1
		c.advancing = true
		c.adv = Playtest_Advance{id, f64(ms), t, c.clock_ms, c.real_now, f64(ms) / c.scale + PLAYTEST_GUARD_EXTRA_MS}
		return "", true
	case "state":
		want := false
		if wv, has_want := get(params, "view3d"); has_want {
			wb, is_bool := wv.(json.Boolean)
			if !is_bool {
				return answer_error(id_value, -32602, "view3d must be true or false", allocator), false
			}
			want = bool(wb)
		}
		if c.paused && c.watchdog_at >= 0 {
			arm(c, c.timeout_ms)
		}
		if !want || c.view_provider == nil {
			return answer_ok(c, id, allocator), false
		}
		// A provider that fails, or a view that does not encode, answers null.
		view: View3d
		encoded := "null"
		owned := false
		if c.view_provider(&view, c.view_data) {
			if text, ok := playtest_encode_view3d(view, allocator); ok {
				encoded, owned = text, true
			}
		}
		defer if owned {
			delete(encoded, allocator)
		}
		b := strings.builder_make(allocator)
		strings.write_string(&b, `{"jsonrpc":"2.0","id":`)
		strings.write_i64(&b, id)
		strings.write_string(&b, `,"result":{`)
		write_state(&b, c)
		strings.write_string(&b, `,"view3d":`)
		strings.write_string(&b, encoded)
		strings.write_string(&b, "}}")
		return strings.to_string(b), false
	case "frame":
		if playtest_core_offers_frame(c) {
			return handle_frame(c, id, id_value, params, allocator)
		}
	}
	return answer_error(id_value, -32601, "unknown method", allocator), false
}

@(private = "file")
finish_advance :: proc(c: ^Playtest_Core, cut_short: bool) {
	done := c.adv
	c.advancing = false
	move(c, true, c.scale)
	arm(c, done.timeout)
	b := strings.builder_make(c.out.allocator)
	strings.write_string(&b, `{"jsonrpc":"2.0","id":`)
	strings.write_i64(&b, done.id)
	strings.write_string(&b, `,"result":{`)
	write_state(&b, c)
	strings.write_string(&b, `,"advanced_ms":`)
	write_number(&b, c.clock_ms - done.start_clock)
	if cut_short {
		strings.write_string(&b, `,"cut_short":true`)
	}
	strings.write_string(&b, "}}")
	append(&c.out, strings.to_string(b))
}

// One frame: real ms, and the game ms the frame ran when the game knows it
// (negative: real ms times the running scale, 0 while paused).
playtest_core_frame :: proc(c: ^Playtest_Core, real_ms: f64, scaled_ms: f64 = -1) {
	c.real_now += real_ms
	c.frames += 1
	if scaled_ms >= 0 {
		c.clock_ms += scaled_ms
	} else if !c.paused {
		c.clock_ms += real_ms * c.scale
	}
	if c.advancing {
		if c.clock_ms - c.adv.start_clock >= c.adv.ms {
			finish_advance(c, false)
		} else if c.real_now - c.adv.start_real >= c.adv.guard {
			finish_advance(c, true)
		}
		return
	}
	if c.capturing && c.real_now - c.capture_start >= PLAYTEST_FRAME_CAPTURE_GUARD_MS {
		finish_capture(c, {}, false) // the capture guard: no frame in time
	}
	if c.paused && c.watchdog_at >= 0 && c.real_now >= c.watchdog_at {
		refused := force_run(c, c.scale)
		c.watchdog_at = -1
		b := strings.builder_make(c.out.allocator)
		strings.write_string(&b, `{"jsonrpc":"2.0","method":"auto_resumed","params":{"reason":"timeout","clock_ms":`)
		write_number(&b, c.clock_ms)
		strings.write_string(&b, `,"handler_refused":`)
		strings.write_string(&b, refused ? "true" : "false")
		strings.write_string(&b, "}}")
		append(&c.out, strings.to_string(b))
	}
}

// The lines waiting to be sent (answers to an advance, auto_resumed); the
// caller owns them and the core forgets them.
playtest_core_take :: proc(c: ^Playtest_Core, allocator := context.allocator) -> []string {
	taken := make([]string, len(c.out), allocator)
	copy(taken, c.out[:])
	clear(&c.out)
	return taken
}

// The runner is gone: the game's own clock comes back, whatever the
// handler answers.
playtest_core_disconnect :: proc(c: ^Playtest_Core) {
	c.advancing = false
	c.capturing = false
	c.capture_ticket += 1 // a late delivery is ignored
	c.watchdog_at = -1
	force_run(c, c.initial)
}

// --- What the hello says ----------------------------------------------------------

Playtest_Hello_Mode :: struct {
	pause_mode:    string, // "engine", "callback" or "none"
	unscaled_time: string, // "keeps_running", "stops" or "unknown"
	capable:       bool, // true: the five capabilities, false: []
	offer_view3d:  bool, // true: "view3d" after "state" (contract section 9)
	offer_frame:   bool, // true: "frame" last (contract section 11)
}

// pause_mode, unscaled_time and capabilities for the hello (contract
// section 3, vectors hello_modes.cases). Odin has no engine clock
// (engine_clock false): without a handler the hello says "none", "unknown"
// and [] whatever the game declared.
// A "none" hello lists nothing, so it never offers the 3D view or frames
// (vectors view3d.hello, frame.hello).
playtest_hello_mode :: proc(engine_clock, handler, unscaled_time_stops: bool, view_provider := false, frame_provider := false) -> Playtest_Hello_Mode {
	if !engine_clock && !handler {
		return {"none", "unknown", false, false, false}
	}
	return {handler ? "callback" : "engine", handler && unscaled_time_stops ? "stops" : "keeps_running", true, view_provider, frame_provider}
}

// --- The line protocol (no sockets) --------------------------------------------

// Feed it the runner's bytes with playtest_channel_receive and call
// playtest_channel_tick every frame; send gets each line to write. closed
// becomes true when the channel must close (the socket is then dropped).
Playtest_Channel :: struct {
	core:           ^Playtest_Core,
	authenticated:  bool,
	closed:         bool,
	nonce:          string,
	run_id:         string,
	game_challenge: string,
	buffer:         [dynamic]u8,
	queue:          [dynamic]json.Value,
	send:           proc(line: string, user_data: rawptr),
	send_data:      rawptr,
	allocator:      runtime.Allocator,
}

playtest_channel_init :: proc(ch: ^Playtest_Channel, nonce, run_id, game_challenge: string, core: ^Playtest_Core, send: proc(line: string, user_data: rawptr), send_data: rawptr = nil, allocator := context.allocator) {
	ch^ = Playtest_Channel {
		core           = core,
		nonce          = strings.clone(nonce, allocator),
		run_id         = strings.clone(run_id, allocator),
		game_challenge = strings.clone(game_challenge, allocator),
		buffer         = make([dynamic]u8, allocator),
		queue          = make([dynamic]json.Value, allocator),
		send           = send,
		send_data      = send_data,
		allocator      = allocator,
	}
}

playtest_channel_destroy :: proc(ch: ^Playtest_Channel) {
	crypto.zero_explicit(raw_data(ch.nonce), len(ch.nonce))
	delete(ch.nonce, ch.allocator)
	delete(ch.run_id, ch.allocator)
	delete(ch.game_challenge, ch.allocator)
	delete(ch.buffer)
	for v in ch.queue {
		json.destroy_value(v, ch.allocator)
	}
	delete(ch.queue)
}

@(private = "file")
channel_send :: proc(ch: ^Playtest_Channel, line: string) {
	if ch.closed {
		return
	}
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, line)
	strings.write_byte(&b, '\n')
	ch.send(strings.to_string(b), ch.send_data)
}

// Step 1, once connected. capable: the game registered a time handler.
// offer_view3d: it registered a view provider too. offer_frame: and a frame
// provider ("frame" goes last).
playtest_channel_say_hello :: proc(ch: ^Playtest_Channel, sdk, sdk_version, engine, pause_mode, unscaled_time: string, capable: bool, offer_view3d := false, offer_frame := false) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"jsonrpc":"2.0","id":0,"method":"hello","params":{"protocol":1,"game_challenge":`)
	write_escaped(&b, ch.game_challenge)
	strings.write_string(&b, `,"run_id":`)
	write_escaped(&b, ch.run_id)
	strings.write_string(&b, `,"sdk":`)
	write_escaped(&b, sdk)
	strings.write_string(&b, `,"sdk_version":`)
	write_escaped(&b, sdk_version)
	strings.write_string(&b, `,"engine":`)
	write_escaped(&b, engine)
	strings.write_string(&b, `,"capabilities":`)
	if !capable {
		strings.write_string(&b, "[]")
	} else {
		strings.write_string(&b, `["pause","resume","time_scale","advance","state"`)
		if offer_view3d {
			strings.write_string(&b, `,"view3d"`)
		}
		if offer_frame {
			strings.write_string(&b, `,"frame"`)
		}
		strings.write_byte(&b, ']')
	}
	strings.write_string(&b, `,"pause_mode":`)
	write_escaped(&b, pause_mode)
	strings.write_string(&b, `,"unscaled_time":`)
	write_escaped(&b, unscaled_time)
	strings.write_string(&b, `,"clock_ms":`)
	write_number(&b, ch.core.clock_ms)
	strings.write_string(&b, `,"frame":`)
	strings.write_i64(&b, ch.core.frames)
	strings.write_string(&b, "}}")
	channel_send(ch, strings.to_string(b))
}

playtest_channel_receive :: proc(ch: ^Playtest_Channel, bytes: []u8) {
	if ch.closed {
		return
	}
	append(&ch.buffer, ..bytes)
	for !ch.closed {
		end := -1
		for b, i in ch.buffer {
			if b == '\n' {
				end = i
				break
			}
		}
		if end < 0 {
			break
		}
		if end > PLAYTEST_MAX_LINE_BYTES {
			playtest_channel_close(ch)
			return
		}
		line := strings.clone(string(ch.buffer[:end]), context.temp_allocator)
		remove_range(&ch.buffer, 0, end + 1)
		m, ok := playtest_parse_line(line, ch.allocator)
		if !ok {
			playtest_channel_close(ch)
			return
		}
		if _, is_obj := m.(json.Object); !is_obj {
			json.destroy_value(m, ch.allocator)
			playtest_channel_close(ch)
			return
		}
		if !ch.authenticated {
			proof, verified := playtest_verify_runner_answer(m, ch.nonce, ch.game_challenge, context.temp_allocator)
			json.destroy_value(m, ch.allocator)
			if !verified {
				playtest_channel_close(ch)
				return
			}
			b := strings.builder_make(context.temp_allocator)
			strings.write_string(&b, `{"jsonrpc":"2.0","method":"hello_proof","params":{"game_proof":`)
			write_escaped(&b, proof)
			strings.write_string(&b, "}}")
			channel_send(ch, strings.to_string(b))
			ch.authenticated = true
			continue
		}
		append(&ch.queue, m)
	}
	if len(ch.buffer) > PLAYTEST_MAX_LINE_BYTES {
		playtest_channel_close(ch)
	}
}

playtest_channel_tick :: proc(ch: ^Playtest_Channel, real_ms: f64, scaled_ms: f64 = -1) {
	if ch.closed {
		return
	}
	playtest_core_frame(ch.core, real_ms, scaled_ms)
	for line in ch.core.out {
		channel_send(ch, line)
		delete(line, ch.core.out.allocator)
	}
	clear(&ch.core.out)
	for ch.authenticated && !ch.closed && !playtest_core_busy(ch.core) && len(ch.queue) > 0 {
		r := ch.queue[0]
		ordered_remove(&ch.queue, 0)
		answer, deferred := playtest_core_handle(ch.core, r, context.temp_allocator)
		json.destroy_value(r, ch.allocator)
		if !deferred {
			channel_send(ch, answer)
		}
	}
}

// Ends the channel for good and gives the game its own clock back.
playtest_channel_close :: proc(ch: ^Playtest_Channel) {
	if ch.closed {
		return
	}
	ch.closed = true
	playtest_core_disconnect(ch.core)
}

// --- The game's end: a non-blocking loopback socket ----------------------------

Playtest_Control :: struct {
	active:              bool,
	ended:               bool,
	port:                int,
	engine:              string,
	handler:             Playtest_Time_Handler,
	handler_data:        rawptr,
	unscaled_time_stops: bool,
	core:                Playtest_Core,
	channel:             Playtest_Channel,
	sock:                net.TCP_Socket,
	connecting:          bool,
	connected:           bool,
	attempts:            int,
	next_attempt:        time.Tick,
	outgoing:            [dynamic]u8,
	allocator:           runtime.Allocator,
}

@(private = "file")
control_apply :: proc(scale: f64, user_data: rawptr) -> bool {
	pc := (^Playtest_Control)(user_data)
	if pc.handler == nil {
		return true
	}
	return pc.handler(scale, pc.handler_data)
}

@(private = "file")
control_send :: proc(line: string, user_data: rawptr) {
	pc := (^Playtest_Control)(user_data)
	append(&pc.outgoing, ..transmute([]u8)line)
}

// Creates the pause hook, reading the environment once. Not active (a
// player's build): every call is a no-op and playtest_time_scale is 1.
// playtest_control = false switches it off even during a playtest run.
// engine is shown in the hello, for the run's report only.
create_playtest_control :: proc(playtest_control := true, engine := "Odin", allocator := context.allocator) -> ^Playtest_Control {
	control := os.get_env(ENV_PLAYTEST_CONTROL, context.temp_allocator)
	token := os.get_env(ENV_PLAYTEST_TOKEN, context.temp_allocator)
	run_id := os.get_env(ENV_PLAYTEST_RUN_ID, context.temp_allocator)
	pc := playtest_control_from_values(control, token, run_id, playtest_platform(), !playtest_control, engine, allocator)
	// The temp copy of the control string holds the nonce: wipe it.
	if len(control) > 0 {
		crypto.zero_explicit(raw_data(control), len(control))
	}
	return pc
}

// create_playtest_control with the environment's values given (tests, or an
// engine that reads its own environment).
playtest_control_from_values :: proc(control, token, run_id, platform: string, switched_off: bool, engine := "Odin", allocator := context.allocator) -> ^Playtest_Control {
	pc := new(Playtest_Control, allocator)
	pc.allocator = allocator
	pc.engine = strings.clone(engine, allocator)
	pc.outgoing = make([dynamic]u8, allocator)
	playtest_core_init(&pc.core, 1.0, control_apply, pc, allocator)
	if !playtest_should_activate(control, token, run_id, platform, switched_off) {
		return pc
	}
	port, nonce, _ := playtest_parse_control(control)
	pc.port = port
	pc.active = true
	challenge := playtest_new_challenge(context.temp_allocator)
	playtest_channel_init(&pc.channel, nonce, run_id, challenge, &pc.core, control_send, pc, allocator)
	return pc
}

// Ends the channel (the game gets its own clock back) and frees everything.
destroy_playtest_control :: proc(pc: ^Playtest_Control) {
	if pc == nil {
		return
	}
	playtest_control_close(pc)
	if pc.active {
		playtest_channel_destroy(&pc.channel)
	}
	playtest_core_destroy(&pc.core)
	delete(pc.outgoing)
	delete(pc.engine, pc.allocator)
	free(pc, pc.allocator)
}

// The game's handler. Register it right after create, before the first
// playtest_tick: the hello goes out on the tick that connects, and only a
// game with a handler says it can be paused. unscaled_time_stops: true when
// nothing driven by real time moves while the game is paused. Returning
// false refuses a runner's request; a pause that times out or a runner that
// goes away resumes the game whatever the handler returns (it is called
// once with the running scale).
set_playtest_time_handler :: proc(pc: ^Playtest_Control, handler: Playtest_Time_Handler, user_data: rawptr = nil, unscaled_time_stops := false) {
	pc.handler = handler
	pc.handler_data = user_data
	pc.unscaled_time_stops = unscaled_time_stops
}

// Opts in to the runner's 3D checks (contract section 9). provider fills
// the current view and returns true, or returns false when there is none
// right now. Called on the game thread from playtest_tick, only when the
// runner asks for the view. Register it before the first playtest_tick,
// with a time handler: a game the runner cannot pause offers no view. A nil
// provider switches the view off.
set_playtest_view_provider :: proc(pc: ^Playtest_Control, provider: Playtest_View_Provider, user_data: rawptr = nil) {
	pc.core.view_provider = provider
	pc.core.view_data = provider == nil ? nil : user_data
}

// Opts in to game frames (contract section 11): the runner sees the game
// through PNGs the game takes itself, with no screen capture permission.
// provider fills the frame now and returns true, or returns false when there
// is none. Called on the game thread from playtest_tick, only when the
// runner asks for a frame. Register it before the first playtest_tick, with
// a time handler: a game the runner cannot pause offers no frames. A nil
// provider switches frames off. Replaces a deferred provider.
set_playtest_frame_provider :: proc(pc: ^Playtest_Control, provider: Playtest_Frame_Provider, user_data: rawptr = nil) {
	pc.core.deferred_frame_provider = nil
	pc.core.frame_provider = provider
	pc.core.frame_data = provider == nil ? nil : user_data
}

// The same, for a game that can only read its frame later in its frame loop
// (after drawing): provider is called from playtest_tick with a delivery,
// and the game passes that delivery to playtest_deliver_frame once, on the
// game thread, when it has the PNG. The runner's answer goes out on the
// next playtest_tick, or with no frame when 2,000 ms of real time (as
// passed to playtest_tick) go by without one. Do not deliver after
// destroy_playtest_control. Replaces an immediate provider; nil switches
// frames off.
set_playtest_deferred_frame_provider :: proc(pc: ^Playtest_Control, provider: Playtest_Deferred_Frame_Provider, user_data: rawptr = nil) {
	pc.core.frame_provider = nil
	pc.core.deferred_frame_provider = provider
	pc.core.frame_data = provider == nil ? nil : user_data
}

// The scale the game should run at this frame: 0 paused, else the running
// scale (1 unless the runner asked for slow motion).
playtest_time_scale :: proc(pc: ^Playtest_Control) -> f64 {
	return playtest_core_engine_scale(&pc.core)
}

// True once both sides proved they hold the launch's secret.
playtest_authenticated :: proc(pc: ^Playtest_Control) -> bool {
	return pc.active && !pc.ended && pc.channel.authenticated
}

// True when the hook is off or has ended for good.
playtest_closed :: proc(pc: ^Playtest_Control) -> bool {
	return !pc.active || pc.ended
}

@(private = "file")
drop_socket :: proc(pc: ^Playtest_Control) {
	if pc.connecting || pc.connected {
		net.close(pc.sock)
	}
	pc.connecting = false
	pc.connected = false
}

// Ends the channel for good: the game gets its own clock back.
playtest_control_close :: proc(pc: ^Playtest_Control) {
	if !pc.active || pc.ended {
		return
	}
	pc.ended = true
	drop_socket(pc)
	clear(&pc.outgoing)
	playtest_channel_close(&pc.channel)
}

@(private = "file")
on_connected :: proc(pc: ^Playtest_Control) {
	pc.connecting = false
	pc.connected = true
	// Odin has no engine clock: "callback" with a handler, else "none".
	// The 3D view and frames are offered only with a provider registered now, and never by a "none" hello.
	mode := playtest_hello_mode(false, pc.handler != nil, pc.unscaled_time_stops, pc.core.view_provider != nil, playtest_core_offers_frame(&pc.core))
	playtest_channel_say_hello(&pc.channel, "odin", VERSION, pc.engine, mode.pause_mode, mode.unscaled_time, mode.capable, mode.offer_view3d, mode.offer_frame)
}

@(private = "file")
start_attempt :: proc(pc: ^Playtest_Control) {
	pc.attempts += 1
	pc.next_attempt = time.tick_add(time.tick_now(), PLAYTEST_CONNECT_INTERVAL_MS * time.Millisecond)
	sock, status := _playtest_connect_start(pc.port)
	switch status {
	case .Connected:
		pc.sock = sock
		on_connected(pc)
	case .Pending:
		pc.sock = sock
		pc.connecting = true
	case .Failed:
	}
}

@(private = "file")
read_all :: proc(pc: ^Playtest_Control) -> bool {
	buf: [8192]u8
	for {
		n, err := net.recv_tcp(pc.sock, buf[:])
		if err == .Would_Block || err == .Interrupted {
			return true
		}
		if err != nil || n == 0 {
			return false
		}
		playtest_channel_receive(&pc.channel, buf[:n])
		if pc.channel.closed {
			return false
		}
	}
}

@(private = "file")
write_all :: proc(pc: ^Playtest_Control) -> bool {
	for len(pc.outgoing) > 0 {
		n, err := net.send_tcp(pc.sock, pc.outgoing[:])
		if n > 0 {
			remove_range(&pc.outgoing, 0, n)
		}
		if err == .Would_Block || err == .Interrupted {
			return true
		}
		if err != nil {
			return false
		}
	}
	return true
}

// Call once a frame on the game thread with the real milliseconds since the
// last frame. scaled_ms is the game time the frame ran when the game knows
// it; by default real_ms times playtest_time_scale. Never blocks.
playtest_tick :: proc(pc: ^Playtest_Control, real_ms: f64, scaled_ms: f64 = -1) {
	if pc == nil || !pc.active || pc.ended {
		return
	}
	if !pc.connected {
		if pc.connecting {
			switch _playtest_connect_poll(pc.sock) {
			case .Connected:
				on_connected(pc)
			case .Failed:
				drop_socket(pc)
			case .Pending:
				if time.tick_diff(pc.next_attempt, time.tick_now()) >= 0 {
					drop_socket(pc) // give this attempt up
				}
			}
		}
		if !pc.connected && !pc.connecting {
			if pc.attempts >= PLAYTEST_CONNECT_ATTEMPTS {
				playtest_control_close(pc)
				return
			}
			if pc.attempts == 0 || time.tick_diff(pc.next_attempt, time.tick_now()) >= 0 {
				start_attempt(pc)
			}
		}
	}
	if pc.connected && !read_all(pc) {
		playtest_control_close(pc)
		return
	}
	playtest_channel_tick(&pc.channel, real_ms, scaled_ms)
	if pc.channel.closed {
		playtest_control_close(pc)
		return
	}
	if pc.connected && !write_all(pc) {
		playtest_control_close(pc)
	}
}

Playtest_Connect_Status :: enum {
	Failed,
	Pending,
	Connected,
}
