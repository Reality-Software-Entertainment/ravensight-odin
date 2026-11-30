// positions_test.odin - sampled positions through a fake transport: the
// interval from the settings and session answers, tick() driving the getter
// on the caller's thread, the caps and the gates. The same contract as
// ravensight-js.

package ravensight

import "core:encoding/json"
import "core:math"
import "core:strings"
import "core:testing"

Getter_State :: struct {
	calls: int,
	pos:   Position,
	ok:    bool,
}

counting_getter :: proc(user: rawptr) -> (Position, bool) {
	g := (^Getter_State)(user)
	g.calls += 1
	return g.pos, g.ok
}

forest_getter :: proc() -> Getter_State {
	return Getter_State{pos = Position{x = 12.5, y = -3, level = "forest_1"}, ok = true}
}

// Settings then session with the given bodies, to a ready client.
position_boot :: proc(t: ^testing.T, f: ^Fake, cl: ^Client, settings_body: string, session_body: string, loc := #caller_location) {
	tick(cl)
	answer_next(t, f, "/settings", 200, settings_body, loc = loc)
	tick(cl)
	answer_next(t, f, "/session", 201, session_body, loc = loc)
	idx := open_request(f)
	if idx >= 0 && strings.has_prefix(f.requests[idx].path, "/ingest/config?") {
		answer(f, idx, 0)
	}
}

SETTINGS_EVERY_2 :: `{"trackingEnabled":true,"positionSampling":{"intervalSeconds":2}}`
SESSION_EVERY_2 :: `{"token":"tok_1","expiresIn":86400,"positionSampling":{"intervalSeconds":2}}`

// The queued rs_position events' data, oldest first.
queued_positions :: proc(cl: ^Client) -> []json.Object {
	out := make([dynamic]json.Object, context.temp_allocator)
	for evt in cl.core.queue {
		if evt.name != "rs_position" {
			continue
		}
		val, err := json.parse(transmute([]u8)evt.data_json, allocator = context.temp_allocator)
		if err != nil {
			continue
		}
		if o, ok := val.(json.Object); ok {
			append(&out, o)
		}
	}
	return out[:]
}

// Answers every open request with 202.
answer_open :: proc(f: ^Fake) {
	for i := 0; i < len(f.requests); i += 1 {
		if !f.requests[i].answered {
			answer(f, i, 202, `{}`)
		}
	}
}

// Advances the fake clock by `seconds` and ticks once.
advance :: proc(f: ^Fake, cl: ^Client, seconds: f64) {
	f.now += i64(seconds * 1000)
	tick(cl)
}

@(test)
test_positions_off_by_default :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	cl := fake_client(t, &f, Config{})
	boot_client(t, &f, cl)
	g := forest_getter()
	testing.expect(t, sample_positions(cl, counting_getter, &g))
	testing.expect_value(t, position_sample_interval(cl), 0)
	testing.expect(t, !is_sampling_positions(cl))
	for _ in 0 ..< 20 {
		advance(&f, cl, 5)
	}
	testing.expect_value(t, g.calls, 0)
	testing.expect_value(t, len(queued_positions(cl)), 0)
	close_client(cl)
}

@(test)
test_positions_on_from_the_session_answer_with_the_exact_event :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	cl := fake_client(t, &f, Config{})
	position_boot(t, &f, cl, `{"trackingEnabled":true}`, `{"token":"tok_1","expiresIn":86400,"positionSampling":{"intervalSeconds":5}}`)
	testing.expect_value(t, position_sample_interval(cl), 5)
	g := forest_getter()
	sample_positions(cl, counting_getter, &g)
	testing.expect(t, is_sampling_positions(cl))
	advance(&f, cl, 4.9)
	testing.expect_value(t, g.calls, 0)
	advance(&f, cl, 0.1)
	testing.expect_value(t, g.calls, 1)
	advance(&f, cl, 30) // one long frame: one sample, no catch up
	testing.expect_value(t, g.calls, 2)
	advance(&f, cl, 1)
	testing.expect_value(t, g.calls, 2)

	samples := queued_positions(cl)
	testing.expect_value(t, len(samples), 2)
	if len(samples) > 0 {
		s := samples[0]
		testing.expect_value(t, str_of(s, "rs_kind"), "position")
		testing.expect_value(t, str_of(s, "level"), "forest_1")
		testing.expect_value(t, json_number_f64(s["rs_x"]), 12.5)
		testing.expect_value(t, json_number_f64(s["rs_y"]), -3.0)
		testing.expect(t, len(str_of(s, "rs_event_id")) > 0)
		testing.expect_value(t, len(s), 5) // the contract's keys plus the event id
	}
	close_client(cl)
}

json_number_f64 :: proc(v: json.Value) -> f64 {
	#partial switch n in v {
	case json.Integer:
		return f64(n)
	case json.Float:
		return f64(n)
	}
	return math.nan_f64()
}

@(test)
test_positions_on_from_the_settings_answer :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	cl := fake_client(t, &f, Config{})
	tick(cl)
	answer_next(t, &f, "/settings", 200, SETTINGS_EVERY_2)
	testing.expect_value(t, position_sample_interval(cl), 2)
	close_client(cl)
}

@(test)
test_positions_changed_answer_restarts_and_zero_stops :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	cl := fake_client(t, &f, Config{})
	g := forest_getter()
	tick(cl)
	answer_next(t, &f, "/settings", 200, `{"trackingEnabled":true,"positionSampling":{"intervalSeconds":5}}`)
	sample_positions(cl, counting_getter, &g)
	f.now += 3000
	tick(cl)
	// The session answer says every 10 seconds: the wait starts again.
	answer_next(t, &f, "/session", 201, `{"token":"tok_1","expiresIn":86400,"positionSampling":{"intervalSeconds":10}}`)
	if idx := open_request(&f); idx >= 0 && strings.has_prefix(f.requests[idx].path, "/ingest/config?") {
		answer(&f, idx, 0)
	}
	testing.expect_value(t, position_sample_interval(cl), 10)
	advance(&f, cl, 3) // would have sampled at 5 under the old interval
	testing.expect_value(t, g.calls, 0)
	advance(&f, cl, 6.9)
	testing.expect_value(t, g.calls, 0)
	advance(&f, cl, 0.1)
	testing.expect_value(t, g.calls, 1)

	// A new session answer with 0 stops it.
	answer_open(&f)
	reset_device_id(cl)
	track(cl, "after_reset")
	tick(cl)
	answer_next(t, &f, "/session", 201, `{"token":"tok_2","expiresIn":86400,"positionSampling":{"intervalSeconds":0}}`)
	testing.expect_value(t, position_sample_interval(cl), 0)
	testing.expect(t, !is_sampling_positions(cl))
	for _ in 0 ..< 10 {
		advance(&f, cl, 10)
	}
	testing.expect_value(t, g.calls, 1)
	close_client(cl)
}

@(test)
test_positions_one_second_and_other_values_are_off :: proc(t: ^testing.T) {
	answers := [?]string{
		`{"intervalSeconds":1}`, `{"intervalSeconds":3}`, `{"intervalSeconds":"5"}`,
		`{"intervalSeconds":5.5}`, `5`, `null`,
	}
	for a in answers {
		f: Fake
		fake_init(&f)
		cl := fake_client(t, &f, Config{})
		body := strings.concatenate({`{"token":"tok_1","expiresIn":86400,"positionSampling":`, a, `}`}, context.temp_allocator)
		settings := strings.concatenate({`{"trackingEnabled":true,"positionSampling":`, a, `}`}, context.temp_allocator)
		position_boot(t, &f, cl, settings, body)
		testing.expect_value(t, position_sample_interval(cl), 0)
		g := forest_getter()
		sample_positions(cl, counting_getter, &g)
		for _ in 0 ..< 10 {
			advance(&f, cl, 1)
		}
		testing.expect_value(t, g.calls, 0)
		close_client(cl)
		fake_destroy(&f)
	}
}

@(test)
test_positions_cap_3600_a_session_and_reset_on_a_new_session :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	cl := fake_client(t, &f, Config{})
	position_boot(t, &f, cl, SETTINGS_EVERY_2, SESSION_EVERY_2)
	g := forest_getter()
	sample_positions(cl, counting_getter, &g)
	for _ in 0 ..< MAX_POSITION_SAMPLES + 50 {
		advance(&f, cl, 2)
	}
	testing.expect_value(t, g.calls, MAX_POSITION_SAMPLES)

	// Answer whatever is open, then a fresh identity opens a new session.
	answer_open(&f)
	reset_device_id(cl)
	track(cl, "after_reset")
	tick(cl)
	answer_next(t, &f, "/session", 201, `{"token":"tok_2","expiresIn":86400,"positionSampling":{"intervalSeconds":2}}`)
	advance(&f, cl, 2)
	testing.expect_value(t, g.calls, MAX_POSITION_SAMPLES + 1)
	close_client(cl)
}

@(test)
test_positions_none_before_consent :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	cl := fake_client(t, &f, Config{consent = .Opt_In})
	g := forest_getter()
	sample_positions(cl, counting_getter, &g)
	// Even an interval from somewhere would not matter: the client is not active.
	cl.positions.interval_s = 2
	for _ in 0 ..< 5 {
		advance(&f, cl, 2)
	}
	testing.expect_value(t, g.calls, 0)
	close_client(cl)
}

@(test)
test_positions_none_without_a_key :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	transport := Transport{user = &f, send = fake_send, now = fake_now, idle = fake_idle}
	cl, err := create_with_transport(Config{optional = true, storage_path = storage_in(&f)}, transport, false)
	testing.expect_value(t, err, Error.None)
	f.client = cl
	g := forest_getter()
	testing.expect(t, !sample_positions(cl, counting_getter, &g))
	for _ in 0 ..< 5 {
		advance(&f, cl, 60)
	}
	testing.expect_value(t, g.calls, 0)
	testing.expect_value(t, len(f.requests), 0)
	close_client(cl)
}

@(test)
test_positions_none_while_inactive :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	cl := fake_client(t, &f, Config{})
	position_boot(t, &f, cl, SETTINGS_EVERY_2, SESSION_EVERY_2)
	g := forest_getter()
	sample_positions(cl, counting_getter, &g)
	set_enabled(cl, false)
	for _ in 0 ..< 5 {
		advance(&f, cl, 2)
	}
	testing.expect_value(t, g.calls, 0)
	set_enabled(cl, true)
	set_tracking_enabled(cl, false) // the player's opt-out
	for _ in 0 ..< 5 {
		advance(&f, cl, 2)
	}
	testing.expect_value(t, g.calls, 0)
	close_client(cl)
}

@(test)
test_positions_none_while_backgrounded :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	cl := fake_client(t, &f, Config{})
	position_boot(t, &f, cl, SETTINGS_EVERY_2, SESSION_EVERY_2)
	g := forest_getter()
	sample_positions(cl, counting_getter, &g)
	set_backgrounded(cl, true)
	for _ in 0 ..< 5 {
		advance(&f, cl, 2)
	}
	testing.expect_value(t, g.calls, 0)
	set_backgrounded(cl, false)
	advance(&f, cl, 2)
	testing.expect_value(t, g.calls, 1)
	close_client(cl)
}

@(test)
test_positions_nil_getter_refused_and_no_position_sends_nothing :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	r: Recorder
	defer recorder_destroy(&r)
	cl := fake_client(t, &f, Config{callbacks = recorder_callbacks(&r)})
	position_boot(t, &f, cl, SETTINGS_EVERY_2, SESSION_EVERY_2)
	testing.expect(t, !sample_positions(cl, nil))
	testing.expect(t, !is_sampling_positions(cl))
	g := Getter_State{ok = false}
	testing.expect(t, sample_positions(cl, counting_getter, &g))
	for _ in 0 ..< 3 {
		advance(&f, cl, 2)
	}
	testing.expect_value(t, g.calls, 3)
	testing.expect_value(t, len(queued_positions(cl)), 0)
	testing.expect_value(t, count_logs(&r, "sample_positions"), 0)
	close_client(cl)
}

Bad_Positions :: struct {
	list: []Position,
	next: int,
}

bad_getter :: proc(user: rawptr) -> (Position, bool) {
	b := (^Bad_Positions)(user)
	p := b.list[b.next % len(b.list)]
	b.next += 1
	return p, true
}

@(test)
test_positions_bad_shape_sends_nothing_and_warns_once :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	r: Recorder
	defer recorder_destroy(&r)
	cl := fake_client(t, &f, Config{callbacks = recorder_callbacks(&r)})
	position_boot(t, &f, cl, SETTINGS_EVERY_2, SESSION_EVERY_2)
	list := [?]Position{
		{x = math.nan_f64(), y = 1, level = "a"},
		{x = 1, y = math.inf_f64(1), level = "a"},
		{x = 1, y = 2, level = ""},
		{x = 1, y = 2, level = "  "},
	}
	b := Bad_Positions{list = list[:]}
	sample_positions(cl, bad_getter, &b)
	for _ in 0 ..< len(list) {
		advance(&f, cl, 2)
	}
	testing.expect_value(t, b.next, len(list))
	testing.expect_value(t, len(queued_positions(cl)), 0)
	testing.expect_value(t, count_logs(&r, "sample_positions: the getter must return"), 1)
	// The client still works.
	testing.expect(t, track(cl, "still_works"))
	close_client(cl)
}

Reentrant :: struct {
	client: ^Client,
}

reentrant_getter :: proc(user: rawptr) -> (Position, bool) {
	track((^Reentrant)(user).client, "inside_getter")
	return Position{x = 1, y = 2, level = "hub"}, true
}

@(test)
test_positions_getter_may_call_the_client :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	cl := fake_client(t, &f, Config{})
	position_boot(t, &f, cl, SETTINGS_EVERY_2, SESSION_EVERY_2)
	re := Reentrant{client = cl}
	sample_positions(cl, reentrant_getter, &re)
	advance(&f, cl, 2)
	testing.expect_value(t, len(queued_positions(cl)), 1)
	close_client(cl)
}

@(test)
test_positions_stop_and_shutdown_stop_sampling :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	cl := fake_client(t, &f, Config{})
	position_boot(t, &f, cl, SETTINGS_EVERY_2, SESSION_EVERY_2)
	g := forest_getter()
	sample_positions(cl, counting_getter, &g)
	stop_sampling_positions(cl)
	testing.expect(t, !is_sampling_positions(cl))
	advance(&f, cl, 2)
	testing.expect_value(t, g.calls, 0)
	sample_positions(cl, counting_getter, &g)
	advance(&f, cl, 2)
	testing.expect_value(t, g.calls, 1)
	// Due again, but shutdown never calls the getter.
	f.now += 10_000
	f.auto = proc(path: string) -> (int, string) {return 202, `{}`}
	shutdown(cl)
	testing.expect_value(t, g.calls, 1)
}
