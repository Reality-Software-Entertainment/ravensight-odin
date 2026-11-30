// positions.odin - sampled positions for Level heatmaps.
//
// Off by default. The studio turns it on in the game's settings; the
// settings and session answers then carry positionSampling.intervalSeconds
// (2, 5, 10, 30 or 60; absent, 0, 1 or anything else is off). The game hands
// sample_positions() a getter, and tick() calls it once per interval of
// client time, on the game's own thread, and sends one rs_position event
// through track(), so consent, the queue, the event id and batching apply.

package ravensight

import "core:encoding/json"
import "core:math"
import "core:strings"

// The sampling intervals, in seconds, a game's settings may give.
POSITION_SAMPLE_SECONDS :: [5]int{2, 5, 10, 30, 60}
// The most position samples one session sends.
MAX_POSITION_SAMPLES :: 3600

// Where the player is: x and y in the game's own units (finite numbers) and
// the level's name (not empty).
Position :: struct {
	x, y:  f64,
	level: string,
}

// Returns the player's position and true, or false when there is nothing to
// sample (a menu, a cutscene). `user` is the pointer given to
// sample_positions. Called from tick(), on the thread that calls tick().
Position_Getter :: proc(user: rawptr) -> (pos: Position, ok: bool)

@(private)
Position_State :: struct {
	getter:       Position_Getter,
	user:         rawptr,
	interval_s:   int, // from the last settings or session answer; 0 is off
	due_ms:       i64, // client time of the next sample
	backgrounded: bool,
	count:        int, // samples sent this session
	warned_shape: bool,
}

// Sets (or replaces) the getter. Returns false for a nil getter, a nil
// client or a client with no key. Nothing is sampled until the server gives an interval, without a
// key, before consent, while the client is not active, or while
// set_backgrounded(true) holds; at most MAX_POSITION_SAMPLES a session.
sample_positions :: proc(client: ^Client, getter: Position_Getter, user: rawptr = nil) -> bool {
	if client == nil || getter == nil || client.core.inert {
		return false
	}
	client.positions.getter = getter
	client.positions.user = user
	client.positions.due_ms = client_now(client) + i64(client.positions.interval_s) * 1000
	return true
}

// Stops sampling positions and forgets the getter. Safe at any time.
stop_sampling_positions :: proc(client: ^Client) {
	if client == nil {
		return
	}
	client.positions.getter = nil
	client.positions.user = nil
}

// Tell the client the game is in the background, minimised or paused by the
// platform (true), or back in front (false). No positions are sampled while
// it is true. Not saved.
set_backgrounded :: proc(client: ^Client, backgrounded: bool) {
	if client == nil {
		return
	}
	client.positions.backgrounded = backgrounded
}

// The interval the last settings or session answer gave, in seconds; 0 is off.
position_sample_interval :: proc(client: ^Client) -> int {
	return client == nil ? 0 : client.positions.interval_s
}

// True while a getter is set and the server's interval is on.
is_sampling_positions :: proc(client: ^Client) -> bool {
	return client != nil && client.positions.getter != nil && client.positions.interval_s > 0
}

// Reads `positionSampling: { intervalSeconds }` from a settings or session
// answer. A changed interval starts the wait again.
@(private)
position_answer :: proc(client: ^Client, obj: json.Object) {
	seconds := 0
	if ps, is_obj := obj["positionSampling"].(json.Object); is_obj {
		given := -1.0
		#partial switch n in ps["intervalSeconds"] {
		case json.Integer:
			given = f64(n)
		case json.Float:
			given = f64(n)
		}
		for allowed in POSITION_SAMPLE_SECONDS {
			if given == f64(allowed) {
				seconds = allowed
			}
		}
	}
	if seconds != client.positions.interval_s {
		client.positions.interval_s = seconds
		client.positions.due_ms = client_now(client) + i64(seconds) * 1000
	}
}

// A new session: the sample count starts again.
@(private)
position_session_opened :: proc(client: ^Client) {
	client.positions.count = 0
}

// Called from tick(), before the SDK's own quiet section, so anything the
// game's getter logs is the game's. Takes at most one sample per interval:
// a long frame does not catch up.
@(private)
position_tick :: proc(client: ^Client) {
	p := &client.positions
	if p.getter == nil || p.interval_s <= 0 {
		return
	}
	now := client_now(client)
	if now < p.due_ms {
		return
	}
	p.due_ms = now + i64(p.interval_s) * 1000
	if p.backgrounded || !core_is_active(&client.core) || p.count >= MAX_POSITION_SAMPLES {
		return
	}
	pos, ok := p.getter(p.user)
	if !ok {
		return
	}
	if math.is_nan(pos.x) || math.is_inf(pos.x) || math.is_nan(pos.y) || math.is_inf(pos.y) ||
	   len(strings.trim_space(pos.level)) == 0 {
		if !p.warned_shape {
			p.warned_shape = true
			log(client, .Warning, "Ravensight: sample_positions: the getter must return finite x and y and a level name, or false; no sample sent (further bad positions are not logged).")
		}
		return
	}
	props := make(map[string]json.Value, allocator = context.temp_allocator)
	props["rs_kind"] = json.String("position")
	props["rs_x"] = json.Float(pos.x)
	props["rs_y"] = json.Float(pos.y)
	props["level"] = json.String(pos.level)
	if typed_track(client, "rs_position", props, nil) {
		p.count += 1
	}
}
