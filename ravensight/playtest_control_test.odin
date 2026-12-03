// playtest_control_test.odin - the playtest pause hook against
// testdata/pause-hook-vectors.json, a byte for byte copy of the platform's
// docs/playtest/pause-hook-vectors.json: control strings, activation,
// requests, sessions, limits, the handshake proofs and every answer the
// game must refuse. Then the real hook over a loopback socket against a
// small fake runner.

package ravensight

import "core:crypto/hash"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"

PAUSE_HOOK_VECTORS :: #load("testdata/pause-hook-vectors.json", string)

@(private = "file")
PAUSE :: `{"jsonrpc":"2.0","id":1,"method":"pause"}`

@(private = "file")
vectors :: proc(t: ^testing.T) -> json.Object {
	parsed, err := json.parse_string(PAUSE_HOOK_VECTORS, .JSON, allocator = context.temp_allocator)
	testing.expect_value(t, err, json.Error.None)
	root, _ := parsed.(json.Object)
	return root
}

@(private = "file")
num :: proc(v: json.Value) -> f64 {
	#partial switch x in v {
	case json.Float:
		return f64(x)
	case json.Integer:
		return f64(x)
	}
	return math.nan_f64()
}

@(private = "file")
str :: proc(v: json.Value) -> string {
	s, _ := v.(json.String)
	return string(s)
}

@(private = "file")
obj :: proc(v: json.Value) -> json.Object {
	o, _ := v.(json.Object)
	return o
}

@(private = "file")
arr :: proc(v: json.Value) -> json.Array {
	a, _ := v.(json.Array)
	return a
}

@(private = "file")
parse :: proc(s: string) -> json.Value {
	v, _ := json.parse_string(s, .JSON, allocator = context.temp_allocator)
	return v
}

@(private = "file")
to_json :: proc(v: json.Value) -> string {
	data, _ := json.marshal(v, allocator = context.temp_allocator)
	return string(data)
}

@(private = "file")
same :: proc(a, b: json.Value) -> bool {
	_, a_num := a.(json.Float)
	_, b_num := b.(json.Float)
	if a_num && b_num {
		return abs(num(a) - num(b)) < 0.001
	}
	return to_json(a) == to_json(b)
}

// Every key of expected is in actual with the same value.
@(private = "file")
subset :: proc(actual, expected: json.Value) -> bool {
	a := obj(actual)
	for k, v in obj(expected) {
		got, has := a[k]
		if !has || !same(got, v) {
			return false
		}
	}
	return true
}

@(private = "file")
core_state :: proc(c: ^Playtest_Core) -> json.Value {
	return parse(playtest_core_state(c, context.temp_allocator))
}

@(test)
test_pause_hook_limits :: proc(t: ^testing.T) {
	root := vectors(t)
	testing.expect_value(t, num(root["version"]), 1)
	l := obj(root["limits"])
	testing.expect_value(t, num(l["protocol"]), PLAYTEST_PROTOCOL)
	testing.expect_value(t, num(l["max_line_bytes"]), PLAYTEST_MAX_LINE_BYTES)
	testing.expect_value(t, num(l["connect_attempts"]), PLAYTEST_CONNECT_ATTEMPTS)
	testing.expect_value(t, num(l["connect_interval_ms"]), PLAYTEST_CONNECT_INTERVAL_MS)
	testing.expect_value(t, num(l["timeout_ms_default"]), PLAYTEST_TIMEOUT_DEFAULT)
	testing.expect_value(t, num(l["timeout_ms_min"]), PLAYTEST_TIMEOUT_MIN)
	testing.expect_value(t, num(l["timeout_ms_max"]), PLAYTEST_TIMEOUT_MAX)
	testing.expect_value(t, num(l["advance_ms_min"]), PLAYTEST_ADVANCE_MIN)
	testing.expect_value(t, num(l["advance_ms_max"]), PLAYTEST_ADVANCE_MAX)
	testing.expect_value(t, num(l["advance_guard_extra_ms"]), PLAYTEST_GUARD_EXTRA_MS)
}

@(test)
test_pause_hook_control_strings :: proc(t: ^testing.T) {
	root := vectors(t)
	cases := arr(root["control_strings"])
	testing.expect(t, len(cases) > 10)
	for c in cases {
		o := obj(c)
		port, nonce, ok := playtest_parse_control(str(o["value"]))
		valid, _ := o["valid"].(json.Boolean)
		testing.expectf(t, ok == bool(valid), "control %q", str(o["value"]))
		if ok {
			testing.expect_value(t, f64(port), num(o["port"]))
			testing.expect_value(t, nonce, str(o["nonce"]))
		}
	}
}

@(test)
test_pause_hook_activation :: proc(t: ^testing.T) {
	root := vectors(t)
	cases := arr(root["activation"])
	testing.expect(t, len(cases) >= 8)
	for c in cases {
		o := obj(c)
		env := obj(o["env"])
		off, _ := o["switched_off"].(json.Boolean)
		want, _ := o["active"].(json.Boolean)
		got := playtest_should_activate(
			str(env[ENV_PLAYTEST_CONTROL]),
			str(env[ENV_PLAYTEST_TOKEN]),
			str(env[ENV_PLAYTEST_RUN_ID]),
			str(o["platform"]),
			bool(off),
		)
		testing.expectf(t, got == bool(want), "activation %s", str(o["name"]))
	}
	testing.expect_value(t, playtest_platform(), "desktop")
}

@(test)
test_pause_hook_requests :: proc(t: ^testing.T) {
	root := vectors(t)
	cases := arr(root["requests"])
	testing.expect(t, len(cases) > 20)
	for c in cases {
		o := obj(c)
		core: Playtest_Core
		playtest_core_init(&core)
		defer playtest_core_destroy(&core)
		if str(o["start"]) == "paused" {
			playtest_core_handle(&core, parse(PAUSE), context.temp_allocator)
		}
		answer, deferred := playtest_core_handle(&core, o["request"], context.temp_allocator)
		expect := obj(o["expect"])
		ok: bool
		a := parse(answer)
		if e, has := expect["error"]; has {
			err := obj(obj(a)["error"])
			ok = !deferred && same(err["code"], e) && subset(core_state(&core), expect["after"])
		} else {
			ok = !deferred && subset(obj(a)["result"], expect["result"])
		}
		testing.expectf(t, ok, "request %s: %s", str(o["name"]), answer)
	}
}

@(test)
test_pause_hook_sessions :: proc(t: ^testing.T) {
	root := vectors(t)
	sessions := arr(root["sessions"])
	testing.expect(t, len(sessions) >= 8)
	with_handler := 0
	for s in sessions {
		so := obj(s)
		// "handler": true runs with a recording game handler that accepts
		// until a handler_refuses step says otherwise.
		h, _ := so["handler"].(json.Boolean)
		recording := bool(h)
		rec := Recorder{last = -1}
		core: Playtest_Core
		if recording {
			with_handler += 1
			playtest_core_init(&core, 1, record_apply, &rec)
		} else {
			playtest_core_init(&core)
		}
		defer playtest_core_destroy(&core)
		held := make([dynamic]json.Value, context.temp_allocator)
		for step in arr(so["steps"]) {
			st := obj(step)
			ok := true
			if hr, has_refuses := st["handler_refuses"]; has_refuses {
				b, _ := hr.(json.Boolean)
				rec.refuses = bool(b)
				ok = recording
			} else if hs, has_hs := st["expect_handler_scale"]; has_hs {
				ok = recording && abs(rec.last - num(hs)) < 1e-9
			} else if f, has := st["frame"]; has {
				fo := obj(f)
				scaled := -1.0
				if sm, has_scaled := fo["scaled_ms"]; has_scaled {
					scaled = num(sm)
				}
				playtest_core_frame(&core, num(fo["real_ms"]), scaled)
				for line in playtest_core_take(&core, context.temp_allocator) {
					append(&held, parse(line))
					delete(line, core.out.allocator)
				}
			} else if r, has_request := st["request"]; has_request {
				answer, deferred := playtest_core_handle(&core, r, context.temp_allocator)
				if _, is_text := st["expect"].(json.String); is_text {
					ok = deferred
				} else if code, is_error := obj(st["expect"])["error"]; is_error {
					ok = !deferred && same(obj(obj(parse(answer))["error"])["code"], code)
				} else {
					ok = !deferred && subset(obj(parse(answer))["result"], obj(st["expect"])["result"])
				}
			} else if es, has_state := st["expect_state"]; has_state {
				ok = subset(core_state(&core), es)
			} else if _, has_none := st["expect_no_answer"]; has_none {
				ok = len(held) == 0
			} else if _, has_dc := st["disconnect"]; has_dc {
				playtest_core_disconnect(&core)
			} else if es, has_scale := st["expect_engine_scale"]; has_scale {
				ok = abs(playtest_core_engine_scale(&core) - num(es)) < 1e-9
			} else {
				want, is_answer := st["expect_answer"]
				if !is_answer {
					want = st["expect_notification"]
				}
				wo := obj(want)
				ok = false
				for m, i in held {
					mo := obj(m)
					match := is_answer ? same(mo["id"], wo["id"]) : str(mo["method"]) == str(wo["method"])
					if !match {
						continue
					}
					ok = subset(mo[is_answer ? "result" : "params"], wo[is_answer ? "result" : "params"])
					ordered_remove(&held, i)
					break
				}
			}
			testing.expectf(t, ok, "session %s, step %s", str(so["name"]), to_json(step))
		}
	}
	testing.expect(t, with_handler >= 3)
}

@(private = "file")
Recorder :: struct {
	refuses: bool,
	last:    f64,
}

// The recording game handler of the "handler": true sessions.
@(private = "file")
record_apply :: proc(scale: f64, user_data: rawptr) -> bool {
	r := (^Recorder)(user_data)
	r.last = scale
	return !r.refuses
}

@(test)
test_pause_hook_hello_modes :: proc(t: ^testing.T) {
	root := vectors(t)
	checked := 0
	for c in arr(obj(root["hello_modes"])["cases"]) {
		co := obj(c)
		engine_clock, _ := co["engine_clock"].(json.Boolean)
		if engine_clock {
			continue // Odin has no engine clock
		}
		checked += 1
		handler, _ := co["handler"].(json.Boolean)
		stops, _ := co["unscaled_time_stops"].(json.Boolean)
		mode := playtest_hello_mode(false, bool(handler), bool(stops))
		// The hello the channel sends for this mode.
		core: Playtest_Core
		playtest_core_init(&core)
		ch: Playtest_Channel
		sent := Sent{make([dynamic]string, context.temp_allocator)}
		playtest_channel_init(&ch, strings.repeat("a", 64, context.temp_allocator), "run_1", strings.repeat("b", 64, context.temp_allocator), &core, record_line, &sent)
		playtest_channel_say_hello(&ch, "odin", "test", "host", mode.pause_mode, mode.unscaled_time, mode.capable)
		params := obj(obj(parse(sent.lines[len(sent.lines) - 1]))["params"])
		expect := obj(co["expect"])
		ok :=
			str(params["pause_mode"]) == str(expect["pause_mode"]) &&
			str(params["unscaled_time"]) == str(expect["unscaled_time"]) &&
			same(params["capabilities"], expect["capabilities"])
		testing.expectf(t, ok, "case %s", str(co["name"]))
		playtest_channel_destroy(&ch)
		playtest_core_destroy(&core)
	}
	testing.expect_value(t, checked, 4)
}

@(test)
test_pause_hook_watchdog_without_handler_says_not_refused :: proc(t: ^testing.T) {
	core: Playtest_Core
	playtest_core_init(&core)
	defer playtest_core_destroy(&core)
	playtest_core_handle(&core, parse(`{"jsonrpc":"2.0","id":1,"method":"pause","params":{"timeout_ms":1000}}`), context.temp_allocator)
	playtest_core_frame(&core, 1000)
	lines := playtest_core_take(&core, context.temp_allocator)
	testing.expect_value(t, len(lines), 1)
	if len(lines) == 1 {
		refused, is_bool := obj(obj(parse(lines[0]))["params"])["handler_refused"].(json.Boolean)
		testing.expect(t, is_bool && !bool(refused))
		delete(lines[0], core.out.allocator)
	}
	testing.expect(t, !core.paused)
}

@(test)
test_pause_hook_watchdog_asks_a_refusing_handler_once :: proc(t: ^testing.T) {
	rec := Recorder{last = -1}
	calls := 0
	core: Playtest_Core
	playtest_core_init(&core, 1, record_apply, &rec)
	defer playtest_core_destroy(&core)
	playtest_core_handle(&core, parse(`{"jsonrpc":"2.0","id":1,"method":"pause","params":{"timeout_ms":1000}}`), context.temp_allocator)
	rec.refuses = true
	rec.last = -1
	playtest_core_frame(&core, 1000)
	testing.expect_value(t, rec.last, 1.0)
	testing.expect(t, !core.paused && playtest_core_engine_scale(&core) == 1)
	rec.last = -1
	playtest_core_frame(&core, 5000)
	testing.expect_value(t, rec.last, -1.0) // no retry
	for line in playtest_core_take(&core, context.temp_allocator) {
		testing.expect(t, strings.contains(line, `"handler_refused":true`))
		calls += 1
		delete(line, core.out.allocator)
	}
	testing.expect_value(t, calls, 1)
}

@(private = "file")
Engine :: struct {
	scale:   f64,
	allow:   bool,
	applied: [dynamic]f64,
}

@(private = "file")
engine_apply :: proc(scale: f64, user_data: rawptr) -> bool {
	e := (^Engine)(user_data)
	if !e.allow {
		return false
	}
	e.scale = scale
	append(&e.applied, scale)
	return true
}

@(test)
test_pause_hook_handler_refusal_changes_nothing :: proc(t: ^testing.T) {
	e := Engine{scale = 1, applied = make([dynamic]f64, context.temp_allocator)}
	core: Playtest_Core
	playtest_core_init(&core, 1, engine_apply, &e)
	defer playtest_core_destroy(&core)
	answer, _ := playtest_core_handle(&core, parse(PAUSE), context.temp_allocator)
	testing.expect_value(t, num(obj(obj(parse(answer))["error"])["code"]), -32000)
	testing.expect(t, !core.paused)
	e.allow = true
	answer, _ = playtest_core_handle(&core, parse(PAUSE), context.temp_allocator)
	testing.expect(t, core.paused && e.scale == 0)
	// Integral floats are integers.
	answer, _ = playtest_core_handle(&core, parse(`{"jsonrpc":"2.0","id":2.0,"method":"pause","params":{"timeout_ms":1000.0}}`), context.temp_allocator)
	testing.expect(t, strings.contains(answer, `"result"`) && strings.contains(answer, `"id":2,`))
}

@(test)
test_pause_hook_handshake_proofs :: proc(t: ^testing.T) {
	root := vectors(t)
	proofs := arr(obj(root["handshake"])["proofs"])
	testing.expect(t, len(proofs) > 0)
	for p in proofs {
		o := obj(p)
		got := playtest_proof(str(o["nonce"]), str(o["label"]), str(o["challenge"]), context.temp_allocator)
		testing.expect_value(t, got, str(o["proof"]))
	}
	a := playtest_new_challenge(context.temp_allocator)
	b := playtest_new_challenge(context.temp_allocator)
	testing.expect(t, a != b && playtest_is_hex64(a) && playtest_is_hex64(b))
	upper := strings.repeat("A", 64, context.temp_allocator)
	testing.expect(t, !playtest_same_hex(upper, upper))
}

@(private = "file")
Sent :: struct {
	lines: [dynamic]string,
}

@(private = "file")
record_line :: proc(line: string, user_data: rawptr) {
	s := (^Sent)(user_data)
	append(&s.lines, strings.clone(line, context.temp_allocator))
}

@(test)
test_pause_hook_handshake_game_side :: proc(t: ^testing.T) {
	root := vectors(t)
	g := obj(obj(root["handshake"])["game"])
	nonce, gc := str(g["nonce"]), str(g["game_challenge"])
	accept := obj(g["accept"])
	proof, ok := playtest_verify_runner_answer(accept["answer"], nonce, gc, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, proof, str(accept["game_proof"]))

	{
		// The whole line protocol, with a capable game.
		e := Engine{scale = 1, allow = true, applied = make([dynamic]f64, context.temp_allocator)}
		sent := Sent{make([dynamic]string, context.temp_allocator)}
		core: Playtest_Core
		playtest_core_init(&core, 1, engine_apply, &e)
		defer playtest_core_destroy(&core)
		ch: Playtest_Channel
		playtest_channel_init(&ch, nonce, str(g["run_id"]), gc, &core, record_line, &sent)
		defer playtest_channel_destroy(&ch)
		playtest_channel_say_hello(&ch, "odin", "test", "host", "callback", "keeps_running", true)
		hello := sent.lines[len(sent.lines) - 1]
		testing.expect(t, !strings.contains(hello, nonce))
		hp := obj(obj(parse(hello))["params"])
		testing.expect_value(t, str(hp["game_challenge"]), gc)
		testing.expect_value(t, len(arr(hp["capabilities"])), 5)
		answer := strings.concatenate({to_json(accept["answer"]), "\n"}, context.temp_allocator)
		playtest_channel_receive(&ch, transmute([]u8)answer)
		testing.expect(t, ch.authenticated)
		last := sent.lines[len(sent.lines) - 1]
		testing.expect(t, strings.contains(last, `"hello_proof"`) && strings.contains(last, str(accept["game_proof"])))
		playtest_channel_receive(&ch, transmute([]u8)string(PAUSE + "\n"))
		playtest_channel_tick(&ch, 16, 16)
		testing.expect(t, e.scale == 0 && core.paused)
		playtest_channel_receive(&ch, transmute([]u8)string(`{"jsonrpc":"2.0","id":2,"method":"advance","params":{"ms":50}}` + "\n"))
		for _ in 0 ..< 5 {
			playtest_channel_tick(&ch, 20, 20 * e.scale)
		}
		testing.expect(t, e.scale == 0 && core.clock_ms >= 50)
		big := strings.repeat(" ", PLAYTEST_MAX_LINE_BYTES + 1, context.temp_allocator)
		playtest_channel_receive(&ch, transmute([]u8)big)
		testing.expect(t, ch.closed && e.scale == 1 && !core.paused)
	}
	{
		// A hello without a handler advertises nothing.
		sent := Sent{make([dynamic]string, context.temp_allocator)}
		core: Playtest_Core
		playtest_core_init(&core)
		defer playtest_core_destroy(&core)
		ch: Playtest_Channel
		playtest_channel_init(&ch, nonce, "run_1", gc, &core, record_line, &sent)
		defer playtest_channel_destroy(&ch)
		playtest_channel_say_hello(&ch, "odin", "test", "host", "none", "unknown", false)
		hp := obj(obj(parse(sent.lines[0]))["params"])
		testing.expect_value(t, len(arr(hp["capabilities"])), 0)
	}

	// Every refused answer closes, resumes and obeys nothing after it.
	refused := make([dynamic]string, context.temp_allocator)
	for r in arr(g["rejects"]) {
		append(&refused, str(obj(r)["line"]))
	}
	testing.expect(t, len(refused) >= 10)
	replay := strings.concatenate(
		{
			`{"jsonrpc":"2.0","id":0,"result":{"protocol":1,"runner_proof":"`,
			str(obj(accept["answer"])["result"].(json.Object)["runner_proof"]),
			`","runner_challenge":"`,
			gc,
			`"}}`,
		},
		context.temp_allocator,
	)
	append(&refused, replay, PAUSE, "\xff\xfe")
	for line in refused {
		e := Engine{scale = 1, allow = true, applied = make([dynamic]f64, context.temp_allocator)}
		core: Playtest_Core
		playtest_core_init(&core, 1, engine_apply, &e)
		ch: Playtest_Channel
		sent := Sent{make([dynamic]string, context.temp_allocator)}
		playtest_channel_init(&ch, nonce, "run_1", gc, &core, record_line, &sent)
		playtest_channel_say_hello(&ch, "odin", "test", "host", "callback", "keeps_running", true)
		input := strings.concatenate({line, "\n", PAUSE, "\n"}, context.temp_allocator)
		playtest_channel_receive(&ch, transmute([]u8)input)
		playtest_channel_tick(&ch, 16, 16)
		testing.expectf(
			t,
			ch.closed && !ch.authenticated && e.scale == 1 && !core.paused && len(e.applied) == 0 && len(sent.lines) == 1,
			"refused line obeyed: %.60s",
			line,
		)
		playtest_channel_destroy(&ch)
		playtest_core_destroy(&core)
	}
}

// --- The 3D view (contract section 9, vectors view3d) ---------------------------

// The same keys, the same array items in order, numbers within 0.001.
@(private = "file")
deep_same :: proc(a, b: json.Value) -> bool {
	#partial switch x in a {
	case json.Float, json.Integer:
		#partial switch y in b {
		case json.Float, json.Integer:
			return abs(num(a) - num(b)) < 0.001
		}
		return false
	case json.Array:
		y, is_arr := b.(json.Array)
		if !is_arr || len(x) != len(y) {
			return false
		}
		for item, i in x {
			if !deep_same(item, y[i]) {
				return false
			}
		}
		return true
	case json.Object:
		y, is_obj := b.(json.Object)
		if !is_obj || len(x) != len(y) {
			return false
		}
		for k, item in x {
			other, has := y[k]
			if !has || !deep_same(item, other) {
				return false
			}
		}
		return true
	}
	return to_json(a) == to_json(b)
}

// A vectors number: "NaN", "Infinity" and "-Infinity" stand for those numbers.
@(private = "file")
number_of :: proc(v: json.Value) -> (f64, bool) {
	#partial switch x in v {
	case json.Float:
		return f64(x), true
	case json.Integer:
		return f64(x), true
	case json.String:
		switch string(x) {
		case "NaN":
			return math.nan_f64(), true
		case "Infinity":
			return math.inf_f64(1), true
		case "-Infinity":
			return math.inf_f64(-1), true
		}
	}
	return 0, false
}

@(private = "file")
vec_of :: proc(v: json.Value, out: ^[3]f64) -> bool {
	a, is_arr := v.(json.Array)
	if !is_arr || len(a) != 3 {
		return false
	}
	for item, i in a {
		n, ok := number_of(item)
		if !ok {
			return false
		}
		out[i] = n
	}
	return true
}

// The vectors' view as the game's provider would fill it. has_view false:
// no camera, the provider reports no view. representable false: the input
// cannot be built at all (a vector of two numbers), which the [3]f64 type
// rules out; such a row must expect no view.
@(private = "file")
view_of :: proc(v: json.Value) -> (view: View3d, has_view: bool, representable: bool) {
	representable = true
	root, is_obj := v.(json.Object)
	if !is_obj {
		return
	}
	cam, has_cam := root["camera"].(json.Object)
	if !has_cam {
		return
	}
	if !vec_of(cam["position"], &view.camera_position) || !vec_of(cam["forward"], &view.camera_forward) || !vec_of(cam["up"], &view.camera_up) {
		representable = false
		return
	}
	obstructed, _ := cam["obstructed"].(json.Boolean)
	view.obstructed = bool(obstructed)
	view.obstructed_by = str(cam["obstructed_by"])
	if p, has_player := root["player"].(json.Object); has_player {
		player: View3d_Player
		player.name = str(p["name"])
		if !vec_of(p["position"], &player.position) || !vec_of(p["velocity"], &player.velocity) {
			representable = false
			return
		}
		grounded, _ := p["grounded"].(json.Boolean)
		against, _ := p["against_wall"].(json.Boolean)
		player.grounded = bool(grounded)
		player.against_wall = bool(against)
		view.player = player
	}
	if w, has_world := root["world"].(json.Object); has_world {
		world: View3d_World
		if !vec_of(w["min"], &world.min) || !vec_of(w["max"], &world.max) {
			representable = false
			return
		}
		view.world = world
	}
	paused, _ := root["game_paused"].(json.Boolean)
	view.game_paused = bool(paused)
	has_view = true
	return
}

@(private = "file")
View_Source :: struct {
	kind:  string, // "view", "no_view", "throws"
	view:  View3d,
	calls: int,
}

// Odin has no exceptions: "throws" is a provider that reports failure.
@(private = "file")
view_source :: proc(view: ^View3d, user_data: rawptr) -> bool {
	src := (^View_Source)(user_data)
	src.calls += 1
	if src.kind != "view" {
		return false
	}
	view^ = src.view
	return true
}

@(test)
test_pause_hook_view3d_limits :: proc(t: ^testing.T) {
	root := vectors(t)
	l := obj(obj(root["view3d"])["limits"])
	testing.expect_value(t, num(l["max_bytes"]), PLAYTEST_VIEW3D_MAX_BYTES)
	testing.expect_value(t, num(l["max_name_chars"]), PLAYTEST_VIEW3D_MAX_NAME_CHARS)
	testing.expect_value(t, num(l["max_abs"]), PLAYTEST_VIEW3D_MAX_ABS)
	testing.expect_value(t, num(l["min_direction_length"]), PLAYTEST_VIEW3D_MIN_DIRECTION)
	testing.expect_value(t, num(l["decimals"]), PLAYTEST_VIEW3D_DECIMALS)
}

@(test)
test_pause_hook_view3d_encode :: proc(t: ^testing.T) {
	root := vectors(t)
	cases := arr(obj(root["view3d"])["encode"])
	testing.expect(t, len(cases) >= 20)
	for c in cases {
		o := obj(c)
		expect := o["expect"]
		_, expect_null := expect.(json.Null)
		view, has_view, representable := view_of(o["view"])
		ok: bool
		text: string
		if !representable {
			ok = expect_null // the type cannot carry it; the row must be no view
		} else {
			encoded := false
			if has_view {
				text, encoded = playtest_encode_view3d(view, context.temp_allocator)
			}
			if expect_null {
				ok = !encoded
			} else {
				got, err := json.parse_string(text, .JSON, allocator = context.temp_allocator)
				ok =
					encoded &&
					err == .None &&
					deep_same(got, expect) &&
					!strings.contains(text, "-0,") &&
					!strings.contains(text, "-0]") &&
					!strings.contains(text, "NaN") &&
					!strings.contains(text, "Inf")
			}
		}
		testing.expectf(t, ok, "encode %s: %s", str(o["name"]), text)
	}
}

@(test)
test_pause_hook_view3d_requests :: proc(t: ^testing.T) {
	root := vectors(t)
	cases := arr(obj(root["view3d"])["requests"])
	testing.expect(t, len(cases) >= 10)
	for c in cases {
		o := obj(c)
		core: Playtest_Core
		playtest_core_init(&core)
		defer playtest_core_destroy(&core)
		src := View_Source{kind = str(o["provider"])}
		view, _, representable := view_of(o["view"])
		testing.expect(t, representable)
		src.view = view
		if src.kind != "none" {
			core.view_provider = view_source
			core.view_data = &src
		}
		if str(o["start"]) == "paused" {
			playtest_core_handle(&core, parse(`{"jsonrpc":"2.0","id":9,"method":"pause","params":{"timeout_ms":1000}}`), context.temp_allocator)
		}
		before_paused, before_scale := core.paused, core.scale
		// A state request re-arms the watchdog: 900 ms, the request, 900 ms more stays paused.
		playtest_core_frame(&core, 900)
		answer, deferred := playtest_core_handle(&core, o["request"], context.temp_allocator)
		a := parse(answer)
		expect := obj(o["expect"])
		ok: bool
		if e, has := expect["error"]; has {
			err := obj(obj(a)["error"])
			ok =
				!deferred &&
				same(err["code"], e) &&
				subset(core_state(&core), expect["after"]) &&
				core.paused == before_paused &&
				core.scale == before_scale &&
				src.calls == 0
		} else {
			result := obj(obj(a)["result"])
			ok = !deferred && subset(result, expect["result"])
			got, has_view3d := result["view3d"]
			if _, no_view := expect["no_view3d"]; no_view {
				ok = ok && !has_view3d
			}
			if want, has_want := expect["view3d"]; has_want {
				ok = ok && has_view3d && deep_same(got, want)
			}
			if ok && core.paused {
				playtest_core_frame(&core, 900)
				lines := playtest_core_take(&core, context.temp_allocator)
				ok = core.paused && len(lines) == 0
			}
		}
		testing.expectf(t, ok, "request %s: %s", str(o["name"]), answer)
	}
}

@(test)
test_pause_hook_view3d_hello :: proc(t: ^testing.T) {
	root := vectors(t)
	checked := 0
	for c in arr(obj(root["view3d"])["hello"]) {
		co := obj(c)
		engine_clock, _ := co["engine_clock"].(json.Boolean)
		if engine_clock {
			continue // Odin has no engine clock
		}
		checked += 1
		handler, _ := co["handler"].(json.Boolean)
		offered, _ := co["view3d"].(json.Boolean)
		mode := playtest_hello_mode(false, bool(handler), false, bool(offered))
		core: Playtest_Core
		playtest_core_init(&core)
		ch: Playtest_Channel
		sent := Sent{make([dynamic]string, context.temp_allocator)}
		playtest_channel_init(&ch, strings.repeat("a", 64, context.temp_allocator), "run_1", strings.repeat("b", 64, context.temp_allocator), &core, record_line, &sent)
		playtest_channel_say_hello(&ch, "odin", "test", "host", mode.pause_mode, mode.unscaled_time, mode.capable, mode.offer_view3d)
		params := obj(obj(parse(sent.lines[len(sent.lines) - 1]))["params"])
		testing.expectf(t, deep_same(params["capabilities"], obj(co["expect"])["capabilities"]), "case %s", str(co["name"]))
		playtest_channel_destroy(&ch)
		playtest_core_destroy(&core)
	}
	testing.expect_value(t, checked, 3)
}

@(test)
test_pause_hook_view3d_names_and_numbers :: proc(t: ^testing.T) {
	// 70 two-byte characters are cut to 64 whole ones; a stray byte and DEL are dropped.
	testing.expect_value(t, len(playtest_clean_name(strings.repeat("\u00e9", 70, context.temp_allocator), context.temp_allocator)), 128)
	testing.expect_value(t, playtest_clean_name("Wa\x7fll\xff_3\xe2\x82", context.temp_allocator), "Wall_3")
	testing.expect_value(t, playtest_clean_name(strings.repeat("\x01", 100, context.temp_allocator), context.temp_allocator), "")
	// A four-byte character at the limit stays whole.
	x63 := strings.repeat("x", 63, context.temp_allocator)
	testing.expect_value(t, playtest_clean_name(strings.concatenate({x63, "\U0001F426", "yy"}, context.temp_allocator), context.temp_allocator), strings.concatenate({x63, "\U0001F426"}, context.temp_allocator))

	view := View3d {
		camera_position = {-0.0004, 1.7, 1.0005},
		camera_forward  = {0, 0, -1},
		camera_up       = {0, 1, 0},
		obstructed      = true,
		obstructed_by   = "\t",
	}
	text, ok := playtest_encode_view3d(view, context.temp_allocator)
	testing.expect(t, ok)
	testing.expectf(t, strings.contains(text, `"position":[0,1.7,`), "no -0, 1.7 written short: %s", text)
	testing.expect(t, !strings.contains(text, "obstructed_by"))
	testing.expect(t, !strings.contains(text, "player") && !strings.contains(text, "world"))
	testing.expect(t, strings.contains(text, `"game_paused":false`))
	// Exactly the limit is still a view.
	view.camera_position = {1000000, -1000000, 0}
	_, ok = playtest_encode_view3d(view, context.temp_allocator)
	testing.expect(t, ok)
	view.camera_up = {0, 0.0000009, 0}
	_, ok = playtest_encode_view3d(view, context.temp_allocator)
	testing.expect(t, !ok)
	testing.expect_value(t, playtest_round3(-0.0004), 0)
	testing.expect_value(t, playtest_round3(2.0005), 2.001)
	testing.expect_value(t, playtest_round3(-2.0005), -2.001)
}

@(test)
test_pause_hook_view3d_public_api :: proc(t: ^testing.T) {
	control := "tcp://127.0.0.1:47123/0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	off := playtest_control_from_values(control, "pt_x", "run_1", "desktop", true)
	defer destroy_playtest_control(off)
	src := View_Source{kind = "view"}
	set_playtest_view_provider(off, view_source, &src)
	testing.expect(t, off.core.view_provider != nil && off.core.view_data == &src)
	set_playtest_view_provider(off, nil, &src)
	testing.expect(t, off.core.view_provider == nil && off.core.view_data == nil)
	playtest_tick(off, 16)
	testing.expect(t, playtest_closed(off))
}

@(test)
test_pause_hook_inactive_without_environment :: proc(t: ^testing.T) {
	// The test process has no playtest variables.
	pc := create_playtest_control()
	defer destroy_playtest_control(pc)
	testing.expect(t, !pc.active)
	playtest_tick(pc, 16)
	testing.expect_value(t, playtest_time_scale(pc), 1)
	testing.expect(t, playtest_closed(pc))

	control := "tcp://127.0.0.1:47123/0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	off := playtest_control_from_values(control, "pt_x", "run_1", "desktop", true)
	defer destroy_playtest_control(off)
	testing.expect(t, !off.active)
	web := playtest_control_from_values(control, "pt_x", "run_1", "web", false)
	defer destroy_playtest_control(web)
	testing.expect(t, !web.active)
}

// --- Game frames (contract section 11, vectors frame) ---------------------------

@(private = "file")
hex_of :: proc(data: []u8) -> string {
	b := strings.builder_make(context.temp_allocator)
	for x in data {
		fmt.sbprintf(&b, "%02x", x)
	}
	return strings.to_string(b)
}

@(private = "file")
Frame_Source :: struct {
	kind:     string, // "image", "nothing", "throws", "never"
	deferred: bool, // the deferred form
	delivery: string, // "immediate" or "after_frame" (deferred form only)
	width:    int,
	height:   int,
	png:      []u8,
	calls:    int,
	pending:  Maybe(Playtest_Frame_Delivery),
}

// Odin has no exceptions: "throws" is a provider that reports failure.
@(private = "file")
frame_now :: proc(frame: ^Playtest_Frame, user_data: rawptr) -> bool {
	src := (^Frame_Source)(user_data)
	src.calls += 1
	if src.kind != "image" {
		return false
	}
	frame^ = Playtest_Frame{src.width, src.height, src.png}
	return true
}

@(private = "file")
src_deliver :: proc(src: ^Frame_Source, delivery: Playtest_Frame_Delivery) {
	playtest_deliver_frame(delivery, Playtest_Frame{src.width, src.height, src.png}, src.kind == "image")
}

@(private = "file")
frame_later :: proc(delivery: Playtest_Frame_Delivery, user_data: rawptr) {
	src := (^Frame_Source)(user_data)
	src.calls += 1
	switch {
	case src.kind == "never":
	case src.delivery == "after_frame" && src.kind != "throws":
		src.pending = delivery
	case:
		src_deliver(src, delivery)
	}
}

// One frame of 16 ms, then the game draws and hands over a frame it owes.
@(private = "file")
frame_tick :: proc(core: ^Playtest_Core, src: ^Frame_Source) {
	playtest_core_frame(core, 16)
	if d, has := src.pending.?; has {
		src.pending = nil
		src_deliver(src, d)
	}
}

@(test)
test_pause_hook_frame_limits :: proc(t: ^testing.T) {
	root := vectors(t)
	l := obj(obj(root["frame"])["limits"])
	testing.expect_value(t, num(l["chunk_bytes"]), PLAYTEST_FRAME_CHUNK_BYTES)
	testing.expect_value(t, num(l["max_bytes"]), PLAYTEST_FRAME_MAX_BYTES)
	testing.expect_value(t, num(l["max_side"]), PLAYTEST_FRAME_MAX_SIDE)
	testing.expect_value(t, num(l["capture_guard_ms"]), PLAYTEST_FRAME_CAPTURE_GUARD_MS)
}

@(test)
test_pause_hook_frame_base64 :: proc(t: ^testing.T) {
	root := vectors(t)
	cases := arr(obj(root["frame"])["base64"])
	testing.expect(t, len(cases) >= 7)
	for c in cases {
		o := obj(c)
		h := str(o["bytes_hex"])
		data := make([]u8, len(h) / 2, context.temp_allocator)
		for i in 0 ..< len(data) {
			v, _ := strconv.parse_uint(h[2 * i:2 * i + 2], 16)
			data[i] = u8(v)
		}
		b := strings.builder_make(context.temp_allocator)
		playtest_write_base64(&b, data)
		testing.expectf(t, strings.to_string(b) == str(o["base64"]), "base64 of %s: %s", h, strings.to_string(b))
	}
}

@(test)
test_pause_hook_frame_hello :: proc(t: ^testing.T) {
	root := vectors(t)
	checked := 0
	for c in arr(obj(root["frame"])["hello"]) {
		co := obj(c)
		engine_clock, _ := co["engine_clock"].(json.Boolean)
		if engine_clock {
			continue // Odin has no engine clock
		}
		checked += 1
		handler, _ := co["handler"].(json.Boolean)
		view, _ := co["view3d"].(json.Boolean)
		frame, _ := co["frame"].(json.Boolean)
		mode := playtest_hello_mode(false, bool(handler), false, bool(view), bool(frame))
		core: Playtest_Core
		playtest_core_init(&core)
		ch: Playtest_Channel
		sent := Sent{make([dynamic]string, context.temp_allocator)}
		playtest_channel_init(&ch, strings.repeat("a", 64, context.temp_allocator), "run_1", strings.repeat("b", 64, context.temp_allocator), &core, record_line, &sent)
		playtest_channel_say_hello(&ch, "odin", "test", "host", mode.pause_mode, mode.unscaled_time, mode.capable, mode.offer_view3d, mode.offer_frame)
		params := obj(obj(parse(sent.lines[len(sent.lines) - 1]))["params"])
		testing.expectf(t, deep_same(params["capabilities"], obj(co["expect"])["capabilities"]), "case %s", str(co["name"]))
		playtest_channel_destroy(&ch)
		playtest_core_destroy(&core)
	}
	testing.expect_value(t, checked, 4)
}

// Runs one frame.requests case with one provider form; true when every step
// answered as expected.
@(private = "file")
run_frame_case :: proc(t: ^testing.T, o: json.Object, deferred: bool) -> bool {
	core: Playtest_Core
	playtest_core_init(&core)
	defer playtest_core_destroy(&core)
	src := Frame_Source {
		kind     = str(o["provider"]),
		deferred = deferred,
		delivery = str(o["delivery"]),
	}
	if img, has_img := o["image"]; has_img {
		io := obj(img)
		src.width = int(num(io["width"]))
		src.height = int(num(io["height"]))
		src.png = make([]u8, int(num(io["length"])), context.temp_allocator)
		for i in 0 ..< len(src.png) {
			src.png[i] = u8((i * 7 + 3) % 256)
		}
	}
	switch {
	case src.kind == "none":
	case deferred:
		core.deferred_frame_provider = frame_later
		core.frame_data = &src
	case:
		core.frame_provider = frame_now
		core.frame_data = &src
	}
	if str(o["start"]) == "paused" {
		answer, _ := playtest_core_handle(&core, parse(`{"jsonrpc":"2.0","id":99,"method":"pause"}`), context.temp_allocator)
		testing.expect(t, strings.contains(answer, `"paused":true`))
	}
	all_ok := true
	for st, n in arr(o["steps"]) {
		so := obj(st)
		rq := obj(so["request"])
		line := fmt.tprintf(`{{"jsonrpc":"2.0","id":%d,"method":%s}}`, n + 1, to_json(rq["method"]))
		if p, has_p := rq["params"]; has_p {
			line = fmt.tprintf(`{{"jsonrpc":"2.0","id":%d,"method":%s,"params":%s}}`, n + 1, to_json(rq["method"]), to_json(p))
		}
		before_paused, before_scale, before_clock, before_id := core.paused, core.scale, core.clock_ms, core.frame_id
		watchdog_before := core.watchdog_at
		answer, waits := playtest_core_handle(&core, parse(line), context.temp_allocator)
		if waits {
			// Frames of 16 ms until the answer is out, at most 2,100 ms.
			for elapsed := 0; len(core.out) == 0 && elapsed < 2100; elapsed += 16 {
				frame_tick(&core, &src)
			}
			lines := playtest_core_take(&core, context.temp_allocator)
			if len(lines) != 1 {
				testing.expectf(t, false, "%s step %d: %d lines", str(o["name"]), n, len(lines))
				return false
			}
			answer = strings.clone(lines[0], context.temp_allocator)
			delete(lines[0], core.out.allocator)
			testing.expect(t, !playtest_core_busy(&core))
		}
		a := obj(parse(answer))
		expect := obj(so["expect"])
		ok := same(a["id"], json.Float(f64(n + 1)))
		if e, has := expect["error"]; has {
			ok = ok && !waits && same(obj(a["error"])["code"], e) && core.frame_id == before_id && core.watchdog_at == watchdog_before
		} else {
			result := obj(a["result"])
			if want, has_result := expect["result"]; has_result {
				ok = ok && subset(result, want)
			}
			got, has_frame := result["frame"]
			want := expect["frame"]
			if _, want_null := want.(json.Null); want_null {
				_, got_null := got.(json.Null)
				ok = ok && has_frame && got_null && core.frame_id == before_id
			} else {
				fo, wo := obj(got), obj(want)
				for k, v in wo {
					if k == "chunk_length" || k == "chunk_sha256" {
						continue
					}
					ok = ok && same(fo[k], v)
				}
				// Only a capture carries the size.
				_, has_width := fo["width"]
				_, is_chunk := rq["params"]
				ok = ok && has_width == !is_chunk
				data, err := base64.decode(str(fo["data"]), allocator = context.temp_allocator)
				ok = ok && err == nil && same(json.Float(f64(len(data))), wo["chunk_length"])
				ok = ok && hex_of(hash.hash_bytes(.SHA256, data, context.temp_allocator)) == str(wo["chunk_sha256"])
			}
			// The pause and the clock do not move; a paused watchdog is re-armed.
			ok = ok && core.paused == before_paused && core.scale == before_scale && core.clock_ms == before_clock
			if core.paused {
				ok = ok && core.watchdog_at >= watchdog_before
			}
		}
		if !ok {
			testing.expectf(t, false, "%s (%s) step %d: %.250s", str(o["name"]), deferred ? "deferred" : "immediate", n, answer)
			all_ok = false
		}
	}
	return all_ok
}

@(test)
test_pause_hook_frame_requests :: proc(t: ^testing.T) {
	root := vectors(t)
	cases := arr(obj(root["frame"])["requests"])
	testing.expect(t, len(cases) >= 13)
	runs := 0
	for c in cases {
		o := obj(c)
		delivery := str(o["delivery"])
		// An immediate provider answers inside the call; the deferred form
		// runs every case (inside the call, after a frame, or never).
		if delivery == "immediate" {
			run_frame_case(t, o, false)
			runs += 1
		}
		run_frame_case(t, o, true)
		runs += 1
	}
	testing.expect(t, runs > len(cases))
}

@(test)
test_pause_hook_frame_late_and_twice :: proc(t: ^testing.T) {
	core: Playtest_Core
	playtest_core_init(&core)
	defer playtest_core_destroy(&core)
	src := Frame_Source{kind = "image", delivery = "after_frame", width = 2, height = 2, png = {1, 2, 3}}
	core.deferred_frame_provider = frame_later
	core.frame_data = &src
	// Held: a capture defers later requests until it answers.
	_, waits := playtest_core_handle(&core, parse(`{"jsonrpc":"2.0","id":1,"method":"frame"}`), context.temp_allocator)
	testing.expect(t, waits && playtest_core_busy(&core))
	held, _ := src.pending.?
	src.pending = nil
	for _ in 0 ..< 125 {
		playtest_core_frame(&core, 16) // 2,000 ms: the guard answers null
	}
	lines := playtest_core_take(&core, context.temp_allocator)
	testing.expect_value(t, len(lines), 1)
	testing.expect(t, strings.contains(lines[0], `"frame":null`))
	delete(lines[0], core.out.allocator)
	// A delivery after the guard is ignored, and so is a second one.
	src_deliver(&src, held)
	testing.expect_value(t, len(core.out), 0)
	testing.expect_value(t, core.frame_id, 0)
	_, waits = playtest_core_handle(&core, parse(`{"jsonrpc":"2.0","id":2,"method":"frame"}`), context.temp_allocator)
	testing.expect(t, waits)
	again, _ := src.pending.?
	src_deliver(&src, again)
	src_deliver(&src, again)
	lines = playtest_core_take(&core, context.temp_allocator)
	testing.expect_value(t, len(lines), 1)
	testing.expect(t, strings.contains(lines[0], `"frame":{"id":1,"width":2,"height":2,"bytes":3,"offset":0,"data":"AQID"}`))
	delete(lines[0], core.out.allocator)
	// The runner goes away mid capture: a late delivery is dropped.
	playtest_core_handle(&core, parse(`{"jsonrpc":"2.0","id":3,"method":"frame"}`), context.temp_allocator)
	last, _ := src.pending.?
	playtest_core_disconnect(&core)
	src_deliver(&src, last)
	testing.expect_value(t, len(core.out), 0)
	testing.expect(t, !playtest_core_busy(&core))
}

@(test)
test_pause_hook_frame_public_api :: proc(t: ^testing.T) {
	control := "tcp://127.0.0.1:47123/0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	off := playtest_control_from_values(control, "pt_x", "run_1", "desktop", true)
	defer destroy_playtest_control(off)
	src := Frame_Source{kind = "image"}
	set_playtest_frame_provider(off, frame_now, &src)
	testing.expect(t, off.core.frame_provider != nil && off.core.frame_data == &src)
	set_playtest_deferred_frame_provider(off, frame_later, &src)
	testing.expect(t, off.core.frame_provider == nil && off.core.deferred_frame_provider != nil)
	set_playtest_deferred_frame_provider(off, nil, &src)
	testing.expect(t, !playtest_core_offers_frame(&off.core) && off.core.frame_data == nil)
	// Without a provider frame is an unknown method.
	answer, _ := playtest_core_handle(&off.core, parse(`{"jsonrpc":"2.0","id":4,"method":"frame"}`), context.temp_allocator)
	testing.expect(t, strings.contains(answer, `"code":-32601`))
}

// --- Loopback: the real hook against a small fake runner -----------------------

@(private = "file")
Fake_Runner :: struct {
	listener: net.TCP_Socket,
	conn:     net.TCP_Socket,
	has_conn: bool,
	closed:   bool,
	port:     int,
	nonce:    string,
	buf:      [dynamic]u8,
}

@(private = "file")
runner_start :: proc(t: ^testing.T) -> (r: Fake_Runner, ok: bool) {
	listener, err := net.listen_tcp(net.Endpoint{net.IP4_Loopback, 0})
	if err != nil {
		testing.fail(t)
		return
	}
	net.set_blocking(listener, false)
	ep, _ := net.bound_endpoint(listener)
	r.listener = listener
	r.port = ep.port
	r.nonce = playtest_new_challenge(context.temp_allocator)
	r.buf = make([dynamic]u8, context.temp_allocator)
	return r, true
}

@(private = "file")
runner_stop :: proc(r: ^Fake_Runner) {
	if r.has_conn && !r.closed {
		net.close(r.conn)
	}
	net.close(r.listener)
}

@(private = "file")
runner_control :: proc(r: ^Fake_Runner) -> string {
	return fmt.tprintf("tcp://127.0.0.1:%d/%s", r.port, r.nonce)
}

// Accepts and reads without blocking; a whole line when one has arrived.
@(private = "file")
runner_poll :: proc(r: ^Fake_Runner) -> (line: string, got: bool) {
	if !r.has_conn {
		conn, _, err := net.accept_tcp(r.listener)
		if err != nil {
			return
		}
		net.set_blocking(conn, false)
		r.conn = conn
		r.has_conn = true
	}
	if r.closed {
		return
	}
	chunk: [4096]u8
	n, err := net.recv_tcp(r.conn, chunk[:])
	if err == nil && n == 0 {
		r.closed = true
	} else if err == .Connection_Closed {
		r.closed = true
	} else if n > 0 {
		append(&r.buf, ..chunk[:n])
	}
	for b, i in r.buf {
		if b == '\n' {
			line = strings.clone(string(r.buf[:i]), context.temp_allocator)
			remove_range(&r.buf, 0, i + 1)
			return line, true
		}
	}
	return
}

@(private = "file")
runner_send :: proc(r: ^Fake_Runner, line: string) {
	out := strings.concatenate({line, "\n"}, context.temp_allocator)
	net.send_tcp(r.conn, transmute([]u8)out)
}

@(private = "file")
step :: proc(pc: ^Playtest_Control) {
	playtest_tick(pc, 10)
	time.sleep(2 * time.Millisecond)
}

// Ticks the game until the runner has a line, for at most 5 seconds.
@(private = "file")
wait_line :: proc(pc: ^Playtest_Control, r: ^Fake_Runner) -> (string, bool) {
	deadline := time.tick_add(time.tick_now(), 5 * time.Second)
	for time.tick_diff(time.tick_now(), deadline) > 0 {
		step(pc)
		if line, got := runner_poll(r); got {
			return line, true
		}
	}
	return "", false
}

@(private = "file")
wait_closed :: proc(pc: ^Playtest_Control, limit: time.Duration) -> bool {
	deadline := time.tick_add(time.tick_now(), limit)
	for time.tick_diff(time.tick_now(), deadline) > 0 {
		step(pc)
		if playtest_closed(pc) {
			return true
		}
	}
	return false
}

@(test)
test_pause_hook_loopback_pause_and_advance :: proc(t: ^testing.T) {
	r, ok := runner_start(t)
	if !ok {
		return
	}
	defer runner_stop(&r)
	pc := playtest_control_from_values(runner_control(&r), "pt_test", "run_loop", "desktop", false)
	defer destroy_playtest_control(pc)
	testing.expect(t, pc.active)
	e := Engine{scale = 1, allow = true, applied = make([dynamic]f64, context.temp_allocator)}
	set_playtest_time_handler(pc, engine_apply, &e)
	src := View_Source {
		kind = "view",
		view = View3d {
			camera_position = {0, 1.7, 4},
			camera_forward = {0, 0, -2},
			camera_up = {0, 1, 0},
			player = View3d_Player{name = "Player", position = {0, 0.9, 4}, velocity = {0, 0, -3.5}, grounded = true},
		},
	}
	set_playtest_view_provider(pc, view_source, &src)
	frames := Frame_Source{kind = "image", width = 4, height = 3, png = make([]u8, 40000, context.temp_allocator)}
	set_playtest_frame_provider(pc, frame_now, &frames)

	hello, got := wait_line(pc, &r)
	testing.expect(t, got)
	testing.expect(t, !strings.contains(hello, r.nonce))
	hp := obj(obj(parse(hello))["params"])
	testing.expect_value(t, str(hp["pause_mode"]), "callback")
	testing.expect_value(t, str(hp["run_id"]), "run_loop")
	testing.expect_value(t, len(arr(hp["capabilities"])), 7)
	testing.expect(t, strings.contains(hello, `"state","view3d","frame"]`))
	gc := str(hp["game_challenge"])
	rc := playtest_new_challenge(context.temp_allocator)
	runner_send(
		&r,
		fmt.tprintf(
			`{{"jsonrpc":"2.0","id":0,"result":{{"protocol":1,"runner_proof":"%s","runner_challenge":"%s"}}}}`,
			playtest_proof(r.nonce, "runner", gc, context.temp_allocator),
			rc,
		),
	)
	proof_line, got_proof := wait_line(pc, &r)
	testing.expect(t, got_proof)
	game_proof := str(obj(obj(parse(proof_line))["params"])["game_proof"])
	testing.expect_value(t, game_proof, playtest_proof(r.nonce, "game", rc, context.temp_allocator))
	testing.expect(t, playtest_authenticated(pc))

	runner_send(&r, PAUSE)
	answer, _ := wait_line(pc, &r)
	testing.expect(t, strings.contains(answer, `"paused":true`))
	testing.expect_value(t, playtest_time_scale(pc), 0)

	runner_send(&r, `{"jsonrpc":"2.0","id":2,"method":"advance","params":{"ms":100}}`)
	advanced, _ := wait_line(pc, &r)
	result := obj(obj(parse(advanced))["result"])
	testing.expectf(t, num(result["advanced_ms"]) >= 100, "advance answered %s", advanced)
	testing.expect_value(t, playtest_time_scale(pc), 0) // parked again

	runner_send(&r, `{"jsonrpc":"2.0","id":3,"method":"state","params":{"view3d":true}}`)
	state_line, _ := wait_line(pc, &r)
	v3 := obj(obj(obj(parse(state_line))["result"])["view3d"])
	testing.expectf(t, num(arr(obj(v3["camera"])["forward"])[2]) == -1 && str(obj(v3["player"])["name"]) == "Player", "state answered %s", state_line)
	_, has_world := v3["world"]
	testing.expect(t, !has_world)

	// A frame in two pieces, while paused.
	runner_send(&r, `{"jsonrpc":"2.0","id":4,"method":"frame"}`)
	frame_line, _ := wait_line(pc, &r)
	f1 := obj(obj(obj(parse(frame_line))["result"])["frame"])
	testing.expectf(t, num(f1["id"]) == 1 && num(f1["bytes"]) == 40000 && len(str(f1["data"])) == 49152, "frame answered %.200s", frame_line)
	runner_send(&r, `{"jsonrpc":"2.0","id":5,"method":"frame","params":{"id":1,"offset":36864}}`)
	chunk_line, _ := wait_line(pc, &r)
	f2 := obj(obj(obj(parse(chunk_line))["result"])["frame"])
	testing.expectf(t, num(f2["offset"]) == 36864 && len(str(f2["data"])) == 4184, "chunk answered %.200s", chunk_line)
	testing.expect_value(t, playtest_time_scale(pc), 0)

	// The runner goes away: the game gets its own clock back.
	net.close(r.conn)
	r.closed = true
	testing.expect(t, wait_closed(pc, 5 * time.Second))
	testing.expect_value(t, playtest_time_scale(pc), 1)
	testing.expect(t, len(e.applied) >= 2 && e.applied[0] == 0 && e.applied[len(e.applied) - 1] == 1)
}

@(test)
test_pause_hook_loopback_bad_proof_closes :: proc(t: ^testing.T) {
	r, ok := runner_start(t)
	if !ok {
		return
	}
	defer runner_stop(&r)
	pc := playtest_control_from_values(runner_control(&r), "pt_test", "run_loop", "desktop", false)
	defer destroy_playtest_control(pc)
	e := Engine{scale = 1, allow = true, applied = make([dynamic]f64, context.temp_allocator)}
	set_playtest_time_handler(pc, engine_apply, &e)
	_, got := wait_line(pc, &r)
	testing.expect(t, got)
	// A process that does not hold the nonce guesses a proof, then commands.
	runner_send(
		&r,
		fmt.tprintf(
			`{{"jsonrpc":"2.0","id":0,"result":{{"protocol":1,"runner_proof":"%s","runner_challenge":"%s"}}}}`,
			strings.repeat("0", 64, context.temp_allocator),
			playtest_new_challenge(context.temp_allocator),
		),
	)
	runner_send(&r, PAUSE)
	testing.expect(t, wait_closed(pc, 5 * time.Second))
	testing.expect(t, !playtest_authenticated(pc))
	testing.expect_value(t, len(e.applied), 0)
	testing.expect_value(t, playtest_time_scale(pc), 1)
	// The runner sees the close and nothing more.
	deadline := time.tick_add(time.tick_now(), 2 * time.Second)
	for !r.closed && time.tick_diff(time.tick_now(), deadline) > 0 {
		line, more := runner_poll(&r)
		testing.expectf(t, !more, "the game sent %s after a bad proof", line)
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, r.closed)
}

@(test)
test_pause_hook_no_runner_gives_up :: proc(t: ^testing.T) {
	// Nothing listens: 40 attempts 250 ms apart, then never again.
	r, ok := runner_start(t)
	if !ok {
		return
	}
	control := runner_control(&r)
	net.close(r.listener)
	pc := playtest_control_from_values(control, "pt_test", "run_loop", "desktop", false)
	defer destroy_playtest_control(pc)
	start := time.tick_now()
	testing.expect(t, wait_closed(pc, 15 * time.Second))
	took := time.duration_milliseconds(time.tick_since(start))
	testing.expectf(t, took >= 9000, "gave up after %v ms", took)
	testing.expect_value(t, pc.attempts, PLAYTEST_CONNECT_ATTEMPTS)
	testing.expect_value(t, playtest_time_scale(pc), 1)
}
