# Ravensight for Odin

Official Odin SDK for [Ravensight](https://ravensight.io) player analytics.

Sessions, batched events, an offline queue, rate limit handling, a server
side kill switch and a saved player opt-out, in one Odin package pumped from
your main loop.

* API host: `https://api.ravensight.io` (the SDK appends `/api/v1`)
* Docs: https://ravensight.io/docs/
* Privacy: a random device id saved per install, no advertising identifier, a saved player opt-out (`set_tracking_enabled`), no tracking permission prompt needed. What your store label can say: https://ravensight.io/docs/#privacy-label
* Odin: tested with `dev-2026-08` (the release CI pins)
* Version 0.9.0. Shipping a build anyone can download? Read "Public builds" below.

## Verification status

What has been run, on macOS with Odin `dev-2026-08:8412dc37a`:

* `odin test ravensight`: 68 tests pass (0.3.0). 33 drive the protocol state
  machine in `core.odin` with a fake clock; 25 drive the public API in
  `client.odin` through a fake transport and a real storage file in a
  temporary folder; 10 cover the public build rules the same way.
* `odin build examples/minimal` builds.
* Error capture (Unreleased): `odin test ravensight` runs 124 tests, 29 of
  them on capture: the shared scrub vectors and each scrub rule, the 413
  split and queue order in the core, and the logger, trail, caps, boot hold,
  switches, consent and crash file through the fake transport. The real
  hooks were also run once: `examples/error_capture` against a local mock
  API logged an error and failed an assertion; the next launch sent the
  crash (`rs_source: "crash"`, critical, with its trail) after
  `game_started` and `game_exited`, and the process still exited the way
  the default assertion procedure exits. Not yet seen in the Errors view
  against the real local API.
* Identify and campaign links (0.7.0): `odin test ravensight` runs 193
  tests, 21 of them on identify against the shared identify vectors through
  the fake transport (the hash, every refusal, the full sequence, the
  answers, consent and the key) and 15 on campaign links (the id check, once
  per accepted session, a link set while a session is in flight, consent,
  opt out, no key and a playtest run). Not yet run against a live server.
* Scrub contract version 8 (0.8.0): `odin test ravensight` runs 215 tests,
  the shared scrub vectors at version 8 (132 cases) plus a second scrub of
  each, and the 51 shared timing cases of 100,000 characters, each inside
  its 3 second limit.
* Sampled positions (0.8.0): `odin test ravensight` runs 215 tests, 14 of
  them on sampled positions through the fake transport (off by default, the
  session and settings answers, a changed answer, 0 and 1 off, the 3,600 cap
  and its reset, consent, no key, not active, backgrounded, no position, a
  bad position warning once, a getter calling the client, stop and
  shutdown, the exact event). Not yet run against a live server.
* The libcurl transport was run end to end against a local mock server:
  settings, session, batch and feedback requests, the playtest header from
  the command line, and the storage file.
* `odin check ravensight -no-entry-point` passes for `windows_amd64`,
  `linux_amd64` and `linux_arm64` targets (type checking only).

Not yet verified: running on Windows or Linux from this branch (CI runs the
tests on Ubuntu and macOS once the branch is in a pull request), and a
released game: the SDK has **not** yet shipped inside one. Read the code before you ship it in a release build, and please open
an issue with anything you hit.

## Install

Copy or submodule the `ravensight/` directory into your project, then import
it by relative path:

```odin
import rs "ravensight"
```

Or register it as a collection and import it from anywhere:

```
odin build src -collection:libs=libs
```

```odin
import rs "libs:ravensight"
```

### Linking libcurl

Odin's core library has no TLS, so HTTPS goes through the platform's libcurl
(via `foreign import`, no hand-rolled TLS). What that needs per platform:

| Platform | What to do |
| --- | --- |
| macOS | Nothing. The system libcurl ships with the OS and links via `-lcurl` automatically. |
| Linux | Install the dev package once: `sudo apt install libcurl4-openssl-dev` (or `curl-devel` on Fedora). Links via `-lcurl`. |
| Windows | Untested. Provide `libcurl.lib` plus the matching DLL, e.g. from `vcpkg install curl`, and make sure the import library is on the linker path (`-extra-linker-flags:"/LIBPATH:..."`). |

## Quickstart

```odin
package my_game

import rs "ravensight"

main :: proc() {
    analytics, err := rs.create(rs.Config{
        ingest_key = "gt_live_your_key",
    })
    if err != .None {
        // Missing key or libcurl unavailable. Stop here, or carry on:
        // every rs call accepts a nil client and does nothing.
        return
    }

    for game_running {
        rs.tick(analytics) // non-blocking, call once per frame

        // ... your frame ...
    }

    rs.shutdown(analytics) // queues game_exited, holds the quit at most 1.5 s
}
```

Track from anywhere. `data` is any JSON-serializable value, typically a
struct literal. `track` only queues; sending happens from `tick()`.

```odin
Level_Cleared :: struct {
    level:   int,
    deaths:  int,
    seconds: f32,
}

rs.track(analytics, "level_completed", Level_Cleared{
    level   = level,
    deaths  = deaths,
    seconds = seconds,
})
```

## Levels and deaths

The level funnel, per-level deaths and journeys read your event names with
no configuration: names containing `died`, `destroyed` or `killed` are
deaths, names containing `start`, `begin` or `enter` are level starts, and
names containing `complet`, `finish`, `win` or `clear` are completions. The
`level`, `location` or `track` field names the place.

To say it explicitly, set `rs_kind` in the event data to `level_start`,
`level_complete`, `death` or `none`. It is read before the name, and `none`
opts an event out, so `checkout_started` is not a level start. An unknown
value falls back to the name. Keys that start with `rs_` are reserved for
Ravensight.

```odin
Boss_Phase :: struct {
    level:   string,
    rs_kind: string,
}

rs.track(analytics, "boss_phase_begin", Boss_Phase{level = "castle", rs_kind = "none"})
rs.track(analytics, "run_over", Boss_Phase{level = "castle", rs_kind = "death"})
```

## Typed events

Four helpers send the reserved `rs_*` properties for you, through the same
`track` call, so queueing, batching, retries, opt-out and the playtest path are
unchanged and each returns what `track` returns. They never refuse bad input:
a wrong amount or a missing field is sent as given and the server flags the
event, which shows on the Implementation health card.

```odin
// Money is whole minor units (499 is 4.99), an integer or a digit string.
// The currency is upper-cased. Event name: "purchase".
rs.track_purchase(analytics, 499, "usd", "bundle", "starter", cart = "c1", transaction_id = "tx9")

// FLOW_SOURCE or FLOW_SINK. Event name: "resource_source" or "resource_sink".
rs.track_resource(analytics, rs.FLOW_SOURCE, "gold", 25, item_type = "chest", item_id = "c7")
rs.track_resource(analytics, rs.FLOW_SINK, "gold", 10)

// STATUS_START, STATUS_COMPLETE or STATUS_FAIL on p1 (and optionally p2, p3),
// with an optional score. Event name: "progression_start", "progression_complete"
// or "progression_fail".
rs.track_progression(analytics, rs.STATUS_COMPLETE, "world1", "level3", score = 1200)

// SEVERITY_DEBUG, _INFO, _WARNING, _ERROR or _CRITICAL. The message is cut to
// 200 characters and the stack to 2000. Event name: "error".
rs.track_error(analytics, rs.SEVERITY_ERROR, "save failed", stack = trace)
```

Every helper takes an optional `extra` map (`rs.Extra`, a `map[string]json.Value`)
that is merged first, so the reserved keys win over yours, and an optional
`name` that replaces the default event name.

### Health

Set `Config.performance = true` to opt in. `tick(client, dt)` then samples one
frame per second (`dt` is the last frame's seconds; leave it out and the SDK
measures the time between ticks), keeps at most 600 samples, and
`shutdown()` sends a single `health` event with the median and 10th
percentile frames per second and the boot time in milliseconds from process
start to `create()`. Nothing is sent from `tick`, and nothing at all if no
sample was taken. Memory is not reported, because Odin has no portable way to
read it. The session request also carries `"sdk": "odin/<version>"`.

## Error capture

Errors in a live game go unnoticed unless something reports them. Odin has
no global error hook: errors reach your game through `context.logger` and
`context.assertion_failure_proc`, which are scope based. So capture is one
line at the top of `main`, after `create()`:

```odin
analytics, _ := rs.create(rs.Config{ingest_key = RAVENSIGHT_KEY})
context = rs.install_error_capture()
```

`install_error_capture()` returns your context with two values replaced,
each chaining to what was there before. Calling it again changes nothing.
Threads you start inherit it only if you pass the context along, as with any
Odin context value.

| Hook | What it captures | Event |
| --- | --- | --- |
| `context.logger = rs.logger(previous)` | `.Error` and `.Fatal` lines, with the call site as the stack. Every line still goes to `previous` unchanged. | `rs_source: "log"`, `rs_severity` `error` for `.Error` and `critical` for `.Fatal`, `rs_error_type` `log.Error` or `log.Fatal` |
| `context.assertion_failure_proc = rs.assertion_failure_handler(previous)` | A failed `assert`, a `panic`, anything that calls the assertion procedure. The record is scrubbed and written synchronously next to the storage file (`ravensight.json.crash.0` to `.4`, one per crash, never overwritten), then `previous` runs, so the game dies exactly as it would have. Each file is removed once the server accepts its event, or when it will never be sent: after 30 days, on an opt-out or on `reset_device_id`. | Sent on the next launch: `rs_source: "crash"`, `rs_severity: "critical"`, `rs_error_type` the runtime's prefix such as `runtime assertion` |

To set the fields yourself, `rs.error_capture_values()` returns both, and
`rs.destroy_logger(l)` frees a logger made by `rs.logger` and returns the
one it wrapped. The capture logger's lowest level is `Info` (or your
logger's, if lower); lines below your logger's own level are still not
forwarded to it.

**When it runs.** Never without a key, before the player's yes with
`.Opt_In`, after an opt-out, or while the game's error capture switch is off
(`errorCapture.enabled` on the settings or session answer; a server that
does not send it means on). Until the first answer arrives, at most 5
captures wait in memory; they are sent if the answer says on and discarded
unsent otherwise, and a `.Error` line never pushes a `.Fatal` line or a
crash out of them. A crash from the last run waits the same way. With the
hooks installed and capture off, they only forward.

**What is sent.** One ordinary `error` event per capture, on the shared
event meter like any other event. The message is cut to 200 characters,
the stack to 2,000, and both are scrubbed on the device before they are
queued: emails become `[email]`; bearer tokens, JWTs, `gt_` keys and long
runs of 32 or more letters, digits and `+ / = _ -` become `[token]`, with or
without a digit, unless the run is a code name in a call or member place
(`menu.on_pointer_click_handler`) or a path that starts with `/` or ends
in a real file extension, every piece made of plain words under 32
characters; IP addresses become `[ip]`, IPv6 short forms included (`::1`,
`fe80::1`, `::ffff:1.2.3.4`); your home folder (the whole name, spaces
included) becomes `~`; a URL loses its query and fragment, even when it is
joined to the word before it (scrub contract version 8). Your manual
`track_error` call is not scrubbed on the device (the server scrubs it) and
is never blocked by the switch.

**The trail.** `.Warning` and lower lines go into an in-memory ring of the
last 20 (dropped before they are copied once the trail switch is known to
be off), never written to disk except inside a crash record, and there
only when the trail switch is already known to be on. It is attached
to an error as `rs_trail` (`+<ms since start> <level> <text>`, each line
scrubbed and cut to 120 characters, 1,500 in all) only when the game's
trail switch (`errorCapture.trail`) is on, and never sent on its own.

**Limits on the device.** Per run: 30 captures, 3 with the same type,
message (digits ignored) and location, 10 trails, and at most 6 a minute.
Anything over is dropped silently. Error events queue behind gameplay
events, so an error storm cannot hold gameplay back; a full queue drops its
oldest error first, and an error never pushes out a gameplay event.

**Never captured.** The SDK's own log lines (they start with
`Ravensight: `), and anything logged while the SDK is running: inside
`tick()`, `shutdown()` or any Ravensight callback. A host that sends
`on_log` to its own logger cannot make a loop.

Threads: the capture logger may be called from any thread. It only copies
the line into a small fixed buffer under a lock (at most 16 waiting); the
event is built on your next `tick()`. One client receives captures, the
last one created; `shutdown()` stops it.

## Feedback

```odin
rs.submit_feedback(analytics, "Jump feels floaty on level 3", category = "bug", rating = 4)
```

`category` is `""` or one of `rs.FEEDBACK_CATEGORIES`: `bug`, `suggestion`,
`complaint`, `praise`, `playtest`, `other`. `rating` is `0` (left out) or a
whole number from 1 to 5. Anything else fails at once through
`on_feedback_failed` with `invalid_category` or `invalid_rating`, and no
request is made. Feedback sent before a session exists waits for one (up to
5 messages) and goes out as soon as it opens.

## API

Everything game code needs, in package `ravensight`. Every call accepts a nil
client and does nothing.

| Call | What it does |
| --- | --- |
| `create(config) -> (^Client, Error)` | Creates a client. `Config{ingest_key = "..."}` is a complete configuration. Reads the saved device id and opt-out, and queues `game_started`. With an empty key it returns an inert client and `.None` (see "Public builds"). |
| `tick(client, dt)` | Pumps the SDK. Optional `dt` in seconds feeds performance sampling. Also calls the position getter when sampling is on. |
| `track(client, name, data)` | Queues an event. `data` is optional. Returns false when tracking is off, or when the data is over 8,192 bytes as JSON (dropped, `on_flush_failed("event_too_large")`). |
| `flush(client, force)` | Sends queued events on the next tick instead of waiting for the timer. `force` also skips an active backoff wait. |
| `track_purchase(client, amount, currency, item_type, item_id, cart, transaction_id, extra, name)` | Typed purchase event. See "Typed events". |
| `track_resource(client, flow, resource, amount, item_type, item_id, extra, name)` | Typed resource source or sink event. |
| `track_progression(client, status, p1, p2, p3, score, extra, name)` | Typed progression start, complete or fail event. |
| `track_error(client, severity, message, stack, extra, name)` | Typed error event; message and stack are cut to length. |
| `install_error_capture() -> runtime.Context` | The caller's context with error capture installed. See "Error capture". |
| `logger(previous) -> runtime.Logger`, `destroy_logger(l)` | The capture logger alone, and freeing it. |
| `assertion_failure_handler(previous) -> runtime.Assertion_Failure_Proc` | The capture assertion procedure alone. |
| `scrub_error_text(text) -> string` | The device scrub, for text you send yourself. |
| `submit_feedback(client, message, category, rating)` | Posts player feedback. Result arrives via callbacks. |
| `fetch_suggestions(client)` | EXPERIMENTAL. AI generated design suggestions for your game, via `on_suggestions`. While not active it makes no request and answers `"[]"`. |
| `set_tracking_enabled(client, bool)` | The player's choice, saved and read again on every launch. |
| `write_tracking_enabled(bool, storage_path, consent)` | The same, before a client exists. Pass `.Opt_In` when the client will use it. |
| `is_tracking_enabled(client)` | False after the player opted out, on this run or an earlier one, or with `.Opt_In` before the yes. |
| `reset_device_id(client) -> string` | A new saved random id, an empty queue and no session. Returns the new id. With `.Opt_In` and no yes, it forgets the saved id, makes none and returns `""`. |
| `identify(client, account_id) -> bool`, `reset_identity(client)`, `is_identified(client)` | Links this machine to your game's own account after sign-in, and forgets it on sign-out. See "Identify players who sign in". |
| `set_campaign_link(client, link_id) -> bool` | The campaign link id your deep link handler received, sent once with the next session. See "Campaign links". |
| `set_enabled(client, bool)` | Turns sending off and on for this run only, like `Config.start_disabled`. Not saved. |
| `init_reason(client) -> Reason` | Why the client is not sending, or `.None`. `reason_string` gives the text form. |
| `session_token(client) -> string` | The current session token, `""` until a session opens. |
| `device_id(client)`, `is_playtest(client)` | The id this run sends, and whether a playtest token was found. |
| `is_ready(client)`, `is_active(client)` | A session exists; tracking is on. |
| `is_enabled(client)` | The same answer as `is_active`: true only while collecting. |
| `queue_len(client)`, `stats(client)` | Queue depth and lifetime counters (`sent`, `dropped`, `flushes`, `sessions`, and of `dropped`: `dropped_overflow`, `dropped_too_old`, `dropped_refused`). |
| `track_ad(client, network, format, result, opts)`, `track_ad_revenue(client, network, format, placement, revenue_micros, currency)` | An ad lifecycle step, or a paid impression. Returns false and sends nothing when a field is malformed. See "Ads and attribution". |
| `micros_from_decimal_string(text)`, `micros_from_revenue(value)` | Revenue in micros as a digit string, without multiplying a float. |
| `set_attribution(client, Attribution{...})` | Where this install was acquired, sent once per install. |
| `sample_positions(client, getter, user) -> bool`, `stop_sampling_positions(client)` | Samples where the player is when the studio turns it on. See "Sampled positions". |
| `set_backgrounded(client, bool)` | Tells the client the game is in the background: no position samples meanwhile. |
| `position_sample_interval(client)`, `is_sampling_positions(client)` | The interval the server gave (0 is off), and whether sampling is on. |
| `shutdown(client, flush_timeout_ms)` | Queues the health summary (when opted in and sampled) and `game_exited`, one best-effort flush, then frees everything. |

Results are delivered through optional callbacks in `Config.callbacks`
(`on_session_ready`, `on_events_flushed`, `on_feedback_submitted`,
`on_suggestions`, `on_reason_changed`, `on_log`, ...), invoked on your
thread from inside `tick()` or the call that caused them, so no locking is
ever needed in your handlers. `on_log` gets a level and a message that
starts with `Ravensight: `; without a handler, warnings go to stderr.

## Sampled positions

Level heatmaps can show where players spend their time. Sampling is off by
default: the studio turns it on in the game's settings, and the client reads
the interval (every 2, 5, 10, 30 or 60 seconds) from the server. Until then
nothing is sampled and your getter is never called.

Give the client a getter. `tick()` calls it on your thread once the interval
has passed (client time, so it does not depend on `dt`). Return the player's
position in your own units and the level's name, and true; return false in a
menu or a cutscene.

```odin
player_position :: proc(user: rawptr) -> (rs.Position, bool) {
	game := (^Game)(user)
	if !game.in_level {
		return {}, false
	}
	return rs.Position{x = game.player.x, y = game.player.y, level = game.level_name}, true
}

rs.sample_positions(client, player_position, &game)

for !should_quit {
	rs.tick(client, dt)
	// ...
}

// When the window is minimised or the game is sent to the background:
rs.set_backgrounded(client, true)
```

* Each sample is one `rs_position` event with `rs_kind: "position"`,
  `rs_x`, `rs_y` and `level`, sent through `track()`, so consent, the
  queue and batching apply.
* Each sample is one event on the event meter. At every 5 seconds an hour of
  play is 720 events. Turning the setting off stops the samples, and the
  charge, for builds already shipped.
* At most one sample per interval (a long frame does not catch up) and at
  most 3,600 a session. Nothing is sampled without a key, before the
  player's consent, while the client is not active, or while
  `set_backgrounded(client, true)` holds.
* A position without finite `x` and `y` and a level name sends nothing and
  logs one warning for the run.
* `stop_sampling_positions(client)` stops it; `shutdown()` never calls the
  getter.

## Config

| Field | Default | Meaning |
| --- | --- | --- |
| `ingest_key` | `""` | Your publishable `gt_live_...` key, or a public `gt_pub_...` key. Empty makes the client inert. |
| `optional` | `false` | Silences the one warning an inert client logs. |
| `consent` | `.Opt_Out` | `.Opt_In` sends nothing, and makes no device id, until `set_tracking_enabled(client, true)`. |
| `distribution` | `""` | A short label for this build, sent on the session. At most 40 characters, no control characters, otherwise not sent. |
| `api_url` | `https://api.ravensight.io` | Only change this if you self host. With or without `/api/v1` and trailing slashes. |
| `game_version` | `1.0.0` | Reported with every session. |
| `platform` | build target OS | Reported with every session. |
| `device_id` | the saved id | Overrides the saved id for this run. The saved file is not changed. |
| `storage_path` | see "Device id and privacy" | The file holding the device id and the player's opt-out. |
| `start_disabled` | `false` | Send nothing, not even the settings check, until `set_enabled(client, true)`. Not saved. |
| `max_queue_size` | `500` | Queue cap, in memory and on disk, at most 500. Oldest events are dropped first (an automatic error before any gameplay event). |
| `flush_interval_ms` | `5000` | Queued events are flushed at least this often. Negative flushes only on demand. |
| `request_timeout_ms` | `15000` | Per request timeout. |
| `disable_lifecycle_events` | `false` | Set true to suppress the automatic `game_started` and `game_exited` events. |
| `performance` | `false` | Opt in to once-a-second frame sampling and the single `health` event sent from `shutdown`. See "Typed events". |
| `playtest_token`, `playtest_run_id`, `playtest_job_id`, `playtest_persona` | `""` | Ravensight Playtest. Normally left empty; see "Playtest". |
| `device_model`, `device_os_version`, `device_gpu` | `""` | The device fields sent on the session, as your engine reports them without a permission prompt: the model, the OS version (no OS name) and the GPU name. The SDK probes nothing itself. Each is cut to 128 printable characters; an empty one is left out. Never a hardware identifier. |

## Automatic events

Exactly two:

* `game_started`, queued by `create()` with that moment's timestamp, so it
  is first in the queue, then sent once the settings check says tracking is
  on. Once per run: a client created disabled or opted out queues it when
  it is first enabled, and never twice.
* `game_exited`, queued once by `shutdown()`, followed by one best-effort
  flush that holds the quit for at most 1.5 seconds (`flush_timeout_ms`).

There are no pause or resume events. This SDK targets desktop builds; call
`shutdown()` on your quit path. A window losing focus is not an exit and
sends nothing. The mobile background rule of the other SDKs does not apply.

## When it stops sending

`init_reason(client)` says why, and `on_reason_changed` reports every
change:

| Reason | When | What happens |
| --- | --- | --- |
| `.None` | Ready, or nothing has gone wrong yet. | |
| `.No_Key` | Created with an empty `ingest_key`. | Inert: no request, no file, no libcurl. |
| `.Disabled` | `start_disabled`, `set_enabled(false)`, the player's opt-out, or `.Opt_In` and no yes yet. | No request of any kind. |
| `.Invalid_Key` | A `401`, or a `403` without one of the codes below, from settings, session, a batch, feedback or suggestions. | Nothing more is sent or retried this run, not even by `flush()`; the queued events stay on disk for the next launch. Logged once as a warning. A `401` on a batch is an expired session or a refused signature instead: a new session is opened once, and a second `401` in a row waits for the backoff. |
| `.Tracking_Disabled` | The game's tracking is switched off in the dashboard (`GET /settings`, or a `403 tracking_disabled` from any request). | Nothing more is sent this run; the queued events stay on disk. |
| `.Offline` | No answer, a timeout or a server error. | Retried after 10 seconds, doubling to 5 minutes, each wait multiplied by a random factor from 0.5 up to 1. |
| `.Rate_Limited` | A `429`. | Retried after exactly `Retry-After` seconds. |
| `.Session_Failed` | `POST /session` failed, or a playtest token is unusable. | Retried, except for a playtest token, which stops the run. |
| `.Playtest_Job_Closed` | The playtest run's job closed. | The queue is cleared and nothing more is sent this run. |

## Public builds

For a game anyone can download, fork or build from source: a demo, a jam
entry, an open source project. Nothing here changes a game that sets a key
and none of these options.

* **No key, no analytics.** `create()` with an empty `ingest_key` no longer
  returns `.Missing_Ingest_Key`. It returns an inert client and `.None`:
  libcurl is never initialized, no file is written, no request is made, and
  every call is a quiet no-op. `init_reason` is `.No_Key` (`"no_key"`),
  `is_enabled` is false, and one warning is logged (`optional = true`
  silences it). So a public repository can ship with no key in it, and a
  clone or a development build sends nothing.
* **Inject the key at build time, never commit it.** Use a public `gt_pub_`
  key for builds anyone can download, passed in by your release build:

  ```odin
  RAVENSIGHT_KEY :: #config(RAVENSIGHT_KEY, "") // empty unless the build defines it

  client, _ := rs.create(rs.Config{ingest_key = RAVENSIGHT_KEY, optional = true})
  ```

  ```bash
  odin build . -define:RAVENSIGHT_KEY=$RAVENSIGHT_PUBLIC_KEY   # release builds only
  ```

* **`consent = .Opt_In`** sends nothing until the player says yes: no device
  id is made, and not even the settings check is sent, before
  `set_tracking_enabled(client, true)`. The yes is saved in the storage file
  as `"optIn":true`, and `set_tracking_enabled(client, false)` removes it.
  `.Opt_Out`, the default, keeps the 0.2.0 behaviour. Events tracked before
  the yes are dropped (`track` returns false), not held for later; events
  tracked right after it are queued while the settings check runs.
  `device_id(client)` is `""` before the first yes. Saying no again stops
  everything but keeps the device id; to forget it too, call
  `reset_device_id(client)`.
* **`distribution`** is a short label of your own, such as
  `"native-release"`, `"itch-demo"` or `"source-build"`, sent on the session
  so you can tell builds apart. It is not sent when empty.
* **`rs_event_id`** is added to every event's data: the first 16 characters
  of the device id, the start time in hex, a random 8 hex character value
  made once per client from `core:crypto`, and a counter. It stays with the
  queued event, so an event sent again after a failure carries the same id
  and the server can recognise it, also from the saved queue on a later
  launch. Event data that is not a JSON object is sent as it is, without
  the id.
* **Size cap.** An event whose data is over 8,192 bytes as the server
  measures it (an error event's `rs_message`, `rs_stack` and `rs_trail`
  count one byte a character within 200, 2,000 and 1,500) is dropped
  before it is queued: `track` returns false, `on_flush_failed` gets
  `"event_too_large"`, `stats().dropped` counts it, and one warning is
  logged for the run.
* **A refused key ends the run.** See `.Invalid_Key` above. A later
  `set_tracking_enabled(client, true)` saves the choice and restarts
  nothing.

## Compatibility

| ravensight-odin | Odin | API | Notes |
| --- | --- | --- | --- |
| 0.2.0 | `dev-2026-08`, libcurl | `/api/v1` | The shared SDK contract. |
| 0.3.0 | `dev-2026-08`, libcurl | `/api/v1` | Public builds. `gt_pub_` keys, the `distribution` field and recognising a resent `rs_event_id` need the API's public key support; an API without it ignores `distribution` and stores `rs_event_id` as an ordinary property. |
| 0.6.0 | `dev-2026-08`, libcurl, the system zlib on macOS and Linux | `/api/v1` | Saved queue with origins, gzip, signing, ads and attribution, exposure tagging, device fields. Needs a Ravensight server that accepts `origin`, gzip and signatures, and knows the `rs_ad_*` and `rs_attr_*` keys. |

## About your ingest key

The `gt_live_...` key is publishable. It is safe to ship inside a build: it
can open sessions, read the tracking kill switch and read this game's design
suggestions. It cannot read analytics, read feedback or touch your account.
Rotate it from the dashboard at any time.

## How delivery works

* **Batching.** Up to 50 events per request, the server hard limit. A send
  happens on the flush timer, at once when 50 are waiting, on `flush()` and
  on `shutdown()`, and keeps going until the queue drains.
* **Saved queue.** Unsent events are written beside the storage file as
  `queue-<16 hex>.json` (one file per ingest key, named by a hash of the
  key) whenever the queue changed, once per `tick()` and at once after an
  answer removed events, to a temporary file renamed over the old one so a
  partial write never replaces a good one. It is read once by `create()`.
  At most 500 events are kept, oldest dropped first (an automatic error is
  always dropped before a gameplay event, and queues behind gameplay, also
  after the file is read), and events older than 89 days are dropped when
  it is read. A captured error's `rs_trail` is never written to it, and a
  crash with its own crash record is not written at all. A game that is
  killed sends what it had queued on the next launch. A playtest run keeps
  its queue in memory only.
* **Device backups.** The file holds origin stamps and scrubbed error
  captures, so it stays out of backups. On macOS the SDK marks it excluded
  from Time Machine itself (the attribute `tmutil addexclusion` writes), on
  every write and on a file it reads at start; a failed call is retried
  once, then logs one warning (never the file's contents) and the queue is
  still written.
  Windows and Linux have no common way to say it, so nothing is done
  there. An iOS build should also set `NSURLIsExcludedFromBackupKey` on
  the folder holding the storage file from the app's native code.
* **Removed only when delivered.** An event leaves the file only after a 2xx
  answer, or a 400 that refuses it.
* **Origin.** Each session's events are saved with the session answer's
  `origin`, and a later launch sends them with it, so the server files them
  under the session, build and platform they happened in. The origin's
  `stamp` is a credential for that old session, kept only in the queue file.
* **Compression.** A request body of 1,024 bytes or more is sent gzip
  compressed, through the system zlib on macOS and Linux. Odin ships no
  zlib for Windows, so Windows builds send bodies uncompressed, which the
  server also accepts. A `415` (or a `413` for one event) is sent once more
  uncompressed.
* **Signing.** When the session answer has `signing` (public keys), every
  batch carries `X-Ravensight-Timestamp` and an HMAC-SHA256
  `X-Ravensight-Signature` over the uncompressed body (`core:crypto/hmac`),
  with the clock corrected by the server's time. The secret stays in memory.
* **Session expiry.** A `401` on a batch clears the session, opens a new one
  once and re-sends the same batch; a second in a row backs off.
* **Rate limits.** A `429` honors `Retry-After` in seconds, and so does a
  `503`. `flush(client, true)` cuts a backoff wait short but never a
  `Retry-After` wait. With no such header the SDK backs off from 10 seconds
  to a 5 minute ceiling. The queue is held.
* **Refusals.** A `400` naming one event by `index` drops that event and
  resends the rest. Only `batch_too_large` and `413` halve the batch. Any
  other `400` drops the request's events. Drops are counted in `stats()`.
* **Kill switch.** `GET /settings` is read once at boot, before anything
  else is sent.
* **Forgetting.** Turning tracking off as the player, or `reset_device_id`,
  deletes the saved queue.

## Ads and attribution

```odin
// A paid impression. Revenue is MICROS as a digit string: 0.0015 USD is "1500".
rs.track_ad_revenue(analytics, "admob", "rewarded", "level_end", "1500", "USD")
micros, ok := rs.micros_from_revenue(revenue_double, context.temp_allocator)
if ok { rs.track_ad_revenue(analytics, "applovin", "interstitial", "", micros, "USD") }
// Clicks, rewards and failures carry no revenue.
rs.track_ad(analytics, "applovin", "rewarded", "rewarded", rs.Ad_Options{placement = "shop"})
// Where this install came from, once per install.
rs.set_attribution(analytics, rs.Attribution{source = "store_referrer", campaign = "spring"})
```

`format` is one of `banner`, `interstitial`, `rewarded`, `native`,
`app_open`, `other`; `result` one of `shown`, `clicked`, `failed`,
`rewarded`. Revenue goes on `shown` only, always with a three letter
currency, never converted: `micros_from_revenue` formats the double to 6
decimals and `micros_from_decimal_string` rounds half up on the digits. A
malformed call returns false, logs one warning and sends nothing. The events
are `rs_ad` and `rs_attribution` unless you set `name`.

`set_attribution` takes `source` (`utm`, `store_referrer`, `organic` or a
partner name), `network`, `campaign`, `adset`, `creative` and
`touch_time_ms` (epoch milliseconds, 0 to leave it out). A flag file beside
the storage file (`ravensight_attribution`) stops later calls;
`reset_device_id` clears it. Pass `device_id(client)` to an attribution
partner as its customer user id so its install callback names this device.

## Device id and privacy

On first launch the SDK generates a random device id, `dev_` plus 32
lowercase hex characters from the platform's cryptographic random source,
and saves it, so a returning player counts as returning. It is not derived
from hardware or an account. No advertising id, IP based fingerprint or
personal data is collected by the SDK itself; only the events you choose to
send leave the machine, plus the device fields you pass in `Config`
(`device_model`, `device_os_version`, `device_gpu`), which go on the session
when set. Country is never sent by the SDK.

The id and the player's choice live in one small JSON file,
`{"deviceId": "...", "trackingEnabled": true}`, at
`<user data folder>/ravensight/<executable name>/ravensight.json`:

| OS | User data folder |
| --- | --- |
| macOS | `~/Library/Application Support` |
| Windows | `%APPDATA%` |
| Linux | `$XDG_DATA_HOME`, or `~/.local/share` |

The folder includes the executable name, so an executable whose name
changes between versions (for example `mygame-1.2`) starts a new identity
and a new opt-out; give it a stable name or set `Config.storage_path`. If
the file exists but cannot be read, the SDK treats the player as opted out
for that run and leaves the file untouched.

Set `Config.storage_path` to keep it inside your own save folder instead.
Pass the same path to `write_tracking_enabled` if you call it from another
program, such as a launcher.

```odin
// The player's analytics switch, saved and honoured on every launch.
rs.set_tracking_enabled(analytics, false) // clears the queue, sends nothing
rs.set_tracking_enabled(analytics, true)

// "Forget me": a fresh random identity from now on.
new_id := rs.reset_device_id(analytics)
```

A saved opt-out wins over the config: the next launch sends nothing, not
even the settings check. Existing saved ids are never rewritten.

A game that sends gameplay events and nothing else can declare Device ID and
Product Interaction as not linked to the player and not used for tracking,
and needs no tracking permission prompt. The row by row answers for the App
Store and Google Play forms are at https://ravensight.io/docs/#privacy-label.

## Identify players who sign in

If your game has its own sign-in, tell Ravensight who signed in so one person
on two machines, or before and after sign-in, counts as one player:

```odin
rs.identify(analytics, account.analytics_id) // after your sign-in succeeds: a random id stored with the account
rs.reset_identity(analytics)                 // on sign-out
```

- **What is sent.** Only a hash of the id, keyed with a salt that belongs to
  your game, and the session token, once per session. The raw id and any
  email are never sent and never saved. The same account in two games gives
  two unrelated ids.
- **Pass a random, high-entropy id**, such as a random UUID or a random
  analytics id you make once for each account and store with it, never a
  sequential database key, an email, a name or a platform handle. Your
  game's salt reaches every copy of the game, so anyone could hash 1, 2, 3
  and onward and match a guessable id; a random one cannot be guessed. The
  hash is still a pseudonymous identifier for the player: declare it in your
  game's privacy notice. `identify` returns false, logs one
  warning and does nothing for an id that is empty, longer than 256 UTF-8
  bytes or contains `@`. The id is used exactly as given, never trimmed.
- **It lasts.** The hash is saved in the storage file beside the device id
  (`"identity": {"salt": ..., "accountHash": ...}`) and each later session is
  identified with no call. Calling `identify` again with the same account
  does nothing. `is_identified(client)` tells you whether one is set.
- **Sign-out.** `reset_identity` forgets the saved identity and switches to a
  fresh device id, like `reset_device_id`, so the next player on this
  machine is not counted as the last one. Identifying a different account
  does this first on its own. `reset_device_id` alone keeps the identity.
- **Consent.** Without a key, or with `.Opt_In` before the player's yes, the
  id is held in memory only and nothing is sent.
  `set_tracking_enabled(client, false)` forgets the identity.
- **Usage.** Each identified session is one event on your usage. Identify
  never enters the event queue or the queue file and never delays your
  events. A playtest run never identifies.

Your store privacy form: a game that calls `identify` links Ravensight data
to the player's account, so declare the data types as linked to the player
(and a User ID).

## Campaign links

A Ravensight campaign link (`https://go.ravensight.io/...`) that points at a
web page adds `rs_link=<link id>` to the address it redirects to. Point the
link at your own https page, the one your deep link, universal link or App
Link handler already receives, and pass the id on:

```odin
import "core:strings"
import rs "ravensight"

// url: the address that opened the game, for example
// https://play.example.com/open?rs_link=64b0000000000000000000a1
on_open_url :: proc(analytics: ^rs.Client, url: string) {
	query := url
	if i := strings.index_byte(query, '#'); i >= 0 {
		query = query[:i]
	}
	i := strings.index_byte(query, '?')
	if i < 0 {
		return
	}
	query = query[i + 1:]
	for param in strings.split_iterator(&query, "&") {
		if strings.has_prefix(param, "rs_link=") {
			rs.set_campaign_link(analytics, param[len("rs_link="):])
			return
		}
	}
}
```

An install referrer you already read works the same way. The client sends
the id once, as `campaignLink`, with the next session it opens for the
player. The server keeps it only when it names a link of the same game, then
counts the player and the session on the Campaign links page, by link, and
the players open in Player insights.

- **Checked.** `set_campaign_link` returns true when the id is a link id (24
  hex characters, any case, sent lower cased) and is now waiting, and false
  for anything else, which changes nothing. A later valid call replaces one
  still waiting. Call it before the first session when you can; a call after
  that goes with the next session the client opens.
- **Once.** A failed session keeps it for the next attempt. Once the server
  accepts a session that carried it, it is forgotten, and later sessions (a
  renewal, a new device id) carry none.
- **Consent.** The same as everything else: with `.Opt_In` it waits for the
  player's yes and goes with the first session after it. An opted out
  player, a client with no key and a playtest run send nothing.
- **Nothing stored.** It is held in memory only and never written to the
  storage file. The id is one your studio created, not personal data.

## Telling players

You do not need a permission prompt, but saying what the game sends is good
manners. A paragraph your game can show, in a settings screen or on its
store page:

> This game sends anonymous gameplay events (what happens in the game, never
> who you are) to Ravensight so we can improve it. You can turn this off in
> Settings at any time.

And the toggle behind "turn this off":

```odin
// an "Analytics" switch in your settings screen
set_analytics :: proc(analytics: ^rs.Client, on: bool) {
    rs.set_tracking_enabled(analytics, on) // remembered across launches
}

// a "Forget me" button: a fresh random identity from now on
forget_me :: proc(analytics: ^rs.Client) {
    rs.reset_device_id(analytics)
}
```

## Playtest

When Ravensight Playtest runs your build, it passes a token and a run id.
The SDK looks for them in this order, first found wins: the `playtest_*`
fields in `Config`, the environment variables `RAVENSIGHT_PLAYTEST_TOKEN`
and `RAVENSIGHT_PLAYTEST_RUN_ID` (plus `RAVENSIGHT_PLAYTEST_JOB_ID` and
`RAVENSIGHT_PLAYTEST_PERSONA` for tags), then the command line arguments
`--ravensight-playtest-token=` and `--ravensight-playtest-run-id=`.

With a token:

* the device id is `pt-<runId>`, in memory only; the storage file is never
  read or written, and the saved opt-out does not apply
* every request carries `X-Ravensight-Playtest: <token>`
* every event carries `synthetic`, `pt_run`, `pt_job`, `persona` and
  `pt_source` in its data, so persona sessions never mix with real players
* `set_tracking_enabled` and `reset_device_id` do nothing but log one line
* a token without a run id sends nothing at all (`.Session_Failed`)
* when the run's job closes (`403 playtest_job_closed`), the client stops
  for the rest of the run (`.Playtest_Job_Closed`)

`is_playtest(client)` says whether a token was found.

### Pause hook (time control between decisions)

A playtester's model takes a while to decide, and a live game keeps running
meanwhile. The pause hook lets the playtest runner stop the game's clock
between decisions, slow it down, or run it for an exact stretch of game time.

Odin has no engine clock the SDK could stop, so it does not pause your game
by itself. It hands your game the scale to run at, and your game applies it.
Create the hook once at startup, register a handler before the first
`playtest_tick`, tick it once a frame and multiply your simulation's delta
time by the scale:

```odin
pc := ravensight.create_playtest_control() // off unless the runner launched the game
defer ravensight.destroy_playtest_control(pc)

game_speed := 1.0
on_scale :: proc(scale: f64, user_data: rawptr) -> bool {
	(^f64)(user_data)^ = scale // 0 paused, 0 < scale <= 1 slowed or normal
	return true // false refuses the change
}
ravensight.set_playtest_time_handler(pc, on_scale, &game_speed, unscaled_time_stops = false)

for running {
	real_ms := frame_milliseconds()
	ravensight.playtest_tick(pc, real_ms) // never blocks
	update(real_ms * game_speed) // or real_ms * ravensight.playtest_time_scale(pc)
	render()
}
```

* **A game that does not register a handler is not paused.** Its hello tells
  the runner it cannot be paused (`pause_mode` `none`, `unscaled_time`
  `unknown`, no capabilities, whatever `unscaled_time_stops` says), and the
  run plays it in real time exactly as before. With a handler the hello says
  `pause_mode` `callback`. `playtest_time_scale` still works for a game
  that only reads it, but only the handler says the game applies it.
* Pass `unscaled_time_stops = true` only when nothing driven by real time
  (UI animation, wall clock timers) moves while the scale is 0. The run's
  report states it.
* It starts only when `RAVENSIGHT_PLAYTEST_CONTROL`,
  `RAVENSIGHT_PLAYTEST_TOKEN` and `RAVENSIGHT_PLAYTEST_RUN_ID` are all set
  (the runner sets them when it launches the game), on Windows, macOS or
  Linux. A player's build never has them, so it never opens a socket. The
  command line does not turn it on. Switch it off with
  `create_playtest_control(playtest_control = false)`.
* It needs no ingest key and no `Client`, and sends nothing to Ravensight.
  It connects only to the runner on `127.0.0.1`, and both sides prove they
  hold the launch's secret before any command is obeyed; the secret itself
  never crosses the socket and is never logged.
* A pause always ends: with no word from the runner for the pause's time
  limit (30 seconds by default), and at once if the runner goes away, the
  game gets its own speed back. The handler is called once with the new
  scale, and the pause ends whatever it returns: `playtest_time_scale` is
  the running scale again and the run records whether your handler
  refused. A refusal only keeps the state as it was when the runner itself
  asked.
* The handshake's challenge comes from the operating system's
  cryptographic random source through `core:crypto` (`BCryptGenRandom` on
  Windows, `arc4random_buf` on macOS, `getrandom` on Linux).
* Single threaded, like the client: create it, register the handler and
  tick it on the game thread. On Windows the connect to the loopback port
  is a blocking call that answers at once; everything after it is
  non-blocking.

### 3D view for the playtest

The playtest runner can check a 3D game for the player stuck on geometry or
falling out of the world, the camera inside a wall or upside down, and moves
that go nowhere. It needs your game's own numbers, so this is opt in: register
a view provider next to the time handler, before the first `playtest_tick`.

```odin
on_view :: proc(view: ^ravensight.View3d, user_data: rawptr) -> bool {
	game := (^Game)(user_data)
	if !game.has_camera {
		return false // no 3D view right now
	}
	view.camera_position = game.camera.position
	view.camera_forward = game.camera.forward // any length, sent as unit
	view.camera_up = game.camera.up
	view.obstructed = camera_inside_geometry(game) // solid within the near plane
	view.obstructed_by = "Wall_03" // optional
	view.player = ravensight.View3d_Player {
		name         = "Player",
		position     = game.player.position,
		velocity     = game.player.velocity,
		grounded     = game.player.on_floor,
		against_wall = false,
	}
	view.world = ravensight.View3d_World{min = {-30, -1, -30}, max = {30, 12, 30}} // optional level bounds
	view.game_paused = game.pause_menu_open // your own pause, not the runner's
	return true
}
ravensight.set_playtest_view_provider(pc, on_view, &game)
```

* Metres, with Y up. `player` and `world` are optional (leave them `nil`);
  without `world` there is no "fell out of the world" check.
* The runner asks only when the hello offered the view: a provider was
  registered when the game connected and a time handler was registered too
  (a game the runner cannot pause offers nothing). Pass `nil` to switch the
  view off.
* Only the local runner that launched the game reads it, over the same
  loopback channel. Nothing is sent to Ravensight, and nothing is read on its
  own: the provider runs on the game thread inside `playtest_tick`, only when
  the runner asks.
* The SDK checks what you fill in: a view with a number that is not finite
  or is above 1,000,000 in size, or a direction shorter than 0.000001, is
  sent as no view. Numbers are rounded to 3 decimals, names lose control
  characters and are cut to 64 characters. Returning false answers no view.

### Game frames for the playtest

The playtest runner has to see your game. It can take a screenshot of the
window, but on some systems that needs a permission the person running the
playtest may not have given. Your game can hand the runner its own frames
instead: register a frame provider next to the time handler, before the
first `playtest_tick`.

There are two forms. `set_playtest_frame_provider` answers at once: it fills
a `Playtest_Frame` (the PNG's width, height and bytes) and returns true, or
returns false for no frame. `set_playtest_deferred_frame_provider` is for a
game that can only read its screen later in its frame loop, after drawing:
the SDK hands it a `Playtest_Frame_Delivery`, and the game passes that to
`playtest_deliver_frame` once, with the frame, when it has it. The answer
goes to the runner on the next `playtest_tick`.

With raylib, read the screen after drawing and before `EndDrawing`:

```odin
import rl "vendor:raylib"
import "vendor:raylib/rlgl"

frame_wanted: Maybe(ravensight.Playtest_Frame_Delivery)

on_frame :: proc(delivery: ravensight.Playtest_Frame_Delivery, user_data: rawptr) {
	frame_wanted = delivery // the runner asked: send the next drawn frame
}
ravensight.set_playtest_deferred_frame_provider(pc, on_frame, nil)

for !rl.WindowShouldClose() {
	ravensight.playtest_tick(pc, f64(rl.GetFrameTime()) * 1000)
	update(rl.GetFrameTime() * f32(ravensight.playtest_time_scale(pc)))
	rl.BeginDrawing()
	draw_game()
	if delivery, wanted := frame_wanted.?; wanted {
		frame_wanted = nil
		rlgl.DrawRenderBatchActive() // draw what raylib has batched so far
		image := rl.LoadImageFromScreen()
		size: i32
		png := ([^]u8)(rl.ExportImageToMemory(image, ".png", &size))
		ravensight.playtest_deliver_frame(
			delivery,
			ravensight.Playtest_Frame{int(image.width), int(image.height), png[:max(size, 0)]},
			png != nil && size > 0,
		)
		if png != nil {
			rl.MemFree(png)
		}
		rl.UnloadImage(image)
	}
	rl.EndDrawing()
}
```

* raylib keeps shapes and text in a batch until `EndDrawing`, so without
  `rlgl.DrawRenderBatchActive()` the image shows only the cleared background.
* Your game keeps drawing while the runner holds it paused, so frames work
  while paused and taking one does not run game time.
* Send the whole drawable area at its pixel size, as the player sees it.
  `playtest_deliver_frame` copies the bytes before it returns, so you can
  free them straight after.
* The runner asks only when the hello offered frames: a provider was
  registered when the game connected and a time handler was registered too
  (a game the runner cannot pause offers nothing). Pass `nil` to switch
  frames off. Registering one form replaces the other.
* The SDK sends no frame when the provider returns false, gives an image
  with a side outside 1 to 16,384 pixels, no bytes or more than 16,777,216
  bytes, or when a deferred provider has not delivered within 2,000 ms of the
  real time passed to `playtest_tick`. A delivery after that, or a second
  one, is ignored. Deliver on the game thread, and never after
  `destroy_playtest_control`.
* Only the local runner that launched the game reads the frames, over the
  same loopback channel, in pieces of 36,864 bytes. Nothing is sent to
  Ravensight, and no frame is taken unless the runner asks.

## Joining a session from a game server

`session_token(client)` returns the current session token, or `""` until a
session opens. A game server can pass it as `joinToken` to report into the
same player session. The SDK never computes a session id itself.

## Architecture

```
ravensight/
  core.odin         the whole protocol as a pure state machine: batching,
                    backoff, sessions, kill switch, refusals. No I/O, no
                    clock reads; time and network answers arrive as
                    arguments, which is what makes every retry path
                    unit-testable.
  client.odin       the public API. Owns one Core plus one curl multi handle,
                    pumps both from tick(), serializes with core:encoding/json.
  identity.odin     the storage file, the device id and the playtest sources.
  errors.odin       automatic error capture: the logger, the assertion
                    procedure, the crash file, caps and the trail.
  scrub.odin        the device scrub, pure, tested against the shared vectors.
  playtest_control.odin  the playtest pause hook: control string, handshake,
                    time core and a non-blocking loopback socket.
  curl.odin         minimal libcurl foreign binding (multi interface).
  core_test.odin    deterministic tests for every retry path.
  client_test.odin  the public API through a fake transport.
  public_build_test.odin  the public build rules, through the same fake.
```

**Why a tick pump instead of a background thread:** games already own a main
loop, and the curl multi interface makes every network step non-blocking, so
`tick()` can pump the whole SDK single-threaded. That means no thread
lifetime or shutdown hazards, no locks anywhere (in the SDK or in your
callbacks), and deterministic behavior under a debugger. The one deliberate
exception is `shutdown()`, which may block briefly (at most its timeout) to
get the last batch out.

## Running the tests

```bash
odin test ravensight          # local protocol and typed-event tests
odin build examples/minimal   # the example compiles and links libcurl
odin build examples/error_capture   # the capture sample (local API only)
```

The client tests use a fake transport and write their storage files to a
fresh folder under the system temporary directory, removed afterwards. On
Linux, install `libcurl4-openssl-dev` first. CI runs both commands on Ubuntu
and macOS with Odin `dev-2026-08`.

## License

MIT. Copyright 2026 Reality Software Entertainment.

## Remote config and experiments (0.3.1)

The client fetches remote config when a session opens. Continue calling `tick`
from your main loop. You can also call `fetch_config(client)` explicitly; a
second call while one is pending does nothing. No fetch occurs before consent,
without a key, or while tracking is disabled. Config uses the existing ingest
key and normalized API URL. Values are public game settings, never secrets.

```odin
speed := ravensight.get_config_number(client, "speed", 4)
show_hint := ravensight.get_config_bool(client, "show_hint", true)
label := ravensight.get_config_string(client, "label", "Welcome")
layout := ravensight.get_config_json(client, "layout", "{}")
defer delete(layout)
```

Missing keys and wrong scalar types return the supplied fallback. Strings are
borrowed until the next successful fetch, identity reset or shutdown. JSON text
is an owned copy in the supplied allocator (the current allocator by default).
Set `Callbacks.on_config_ready(user, fresh)` to react to completion. `fresh`
means a validated 200 or matching 304; false means offline/error fallback.

The last validated response is cached beside the identity file, scoped by a
SHA-256 digest of API URL, ingest key, device, platform and build. Cached values
are available at startup even offline. The key itself is never saved in the
cache. ETags make unchanged responses free; a fresh response consumes one
ordinary event. Playtest clients keep config only in memory. Opt-out and
identity reset clear the current cache and invalidate pending responses.

A fetch alone exposes nothing. The first typed read in a session
(`get_config_string`, `get_config_bool`, `get_config_number`,
`get_config_json`) marks every running experiment in the config as exposed:
from then on every event queued carries `rs_exp_<key> = <variant>`, and one
`rs_exposure` event is sent at that moment. A new launch starts untagged
until its own first read. An experiment gone from a later fetch is no longer
tagged. A well-formed `rs_exp_<key>` your game sets itself is left alone; a
malformed one is replaced. Queued events keep their tags through retries
and the saved queue. Responses are limited to 50 keys, 8 KiB per value, 10 experiments,
bounded JSON depth and valid names; malformed responses preserve the prior
cache. Network response accumulation is capped at 450 KB.

## Explicit PNG Player Reports

`create_report(Report_Input)` prepares caller-provided PNG bytes after your own
preview/consent UI; it never captures the desktop. Supply a unique stable
`client_id`, `message`, `png`, and `consent = true`, optionally `category` and
`captured_at` (Unix seconds). The image must be no larger than 1,000,000 bytes
and 1600 × 1600 with a valid PNG/IHDR header. The server performs full decoding.

`submit_report(client, report, callback, user)` uses the current active session
and existing asynchronous libcurl pump. The callback receives `(user, status,
reason)` on the calling thread; strings are borrowed for the callback. Keep the
report alive until completion and call `destroy_report(report)` afterwards.
Destruction refuses an in-flight report. `processing` means accepted but not yet
visible; reuse the same prepared object in `submit_report` to poll or retry.
`complete` means the screenshot can be viewed in the app's **Player Reports**.

The stable report/session binding prevents retries from becoming new reports.
A changed session or opted-out player refuses submission. There are no automatic
retries, screen captures, disk queues or added player analytics events. Existing
Player Report pricing applies. Signed storage uploads have their own HTTPS request,
with no ingest/session/playtest credentials. The upload goes only to Ravensight's
own file host (or today's storage host until the switch), over https with no user
info, port or fragment; any other address is refused before anything is sent, with
`invalid_upload`. Multipart files are binary-length counted (including NUL bytes),
redirects are never followed (a redirect answer is a failed upload), and response bodies
are bounded to 64 KiB. Host callbacks should not destroy the SDK client while
inside its network callback. On shutdown, pending reports are detached; destroy
them afterwards and do not reuse them with another client.

Pending server submissions expire after 15 minutes. The server grants at most
two upload authorizations per submission, so repeated ambiguous upload retries
can exhaust that allowance. Keep the same prepared report and client ID; do not
create another report to bypass a failed or uncertain submission. `canceled` is
terminal. Releasing the local report only frees local memory; it does not send
a server cancellation or request a refund. Text limits are checked in UTF-8
bytes, which is conservative for non-ASCII text.

The offline tests validate the actual SDK state machine against fake transport,
including consent, multipart bytes, retries and credential separation. Production
uploads, native game captures and non-macOS builds remain unverified.

## Contributing

Install the local checks once per clone: `git config core.hooksPath .githooks`. The pre-push hook then runs this repository's tests before every push, with a time limit, and refuses the push if they fail. CI runs nightly and on demand, not on pushes or pull requests, so this hook is where a change is checked first.
