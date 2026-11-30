# Held combined release, October 17, 2026

Public-build support and typed events have been combined locally. This record
is verification evidence, not a publication or deployment record.

Validated: 90 tests on Odin dev-2026-08, macOS arm64.

Remote config 0.3.1: `odin test ravensight` passes with memory tracking and no
leak warnings. `odin check ravensight -no-entry-point` and
`odin build examples/minimal -out:/tmp/ravensight-odin-minimal` pass.
The fake transport verifies fetch headers, URL escaping, 200/304 handling,
offline persistence, scope isolation, typed fallbacks, bounds, callback delivery,
consent and reset races, playtest isolation and event exposure snapshots.
These checks do not claim live service connectivity.

The merge preserves public-key consent and inert-without-key behavior,
stable event IDs, typed event helpers and opt-in performance sampling.
JavaScript now defers performance listeners until consent; Android health
summaries carry the same deduplication IDs as other events.

Physical-device and live-service validation is not implied by these checks.
Publishing, tags, marketplace submission and deployments remain held pending
owner approval. Older README test counts describe their earlier branch runs;
this file records the combined candidate.

Config identifier compatibility audit: 91 Odin tests passed with memory tracking enabled and no leak warnings.
Config property keys reject constructor/prototype, including nested JSON properties.
Experiment keys and variant labels may use those words as string values, matching
the server contract. Regression coverage distinguishes those cases. Publishing remains held.

## 0.8.0: sampled positions (November 29, 2026)

Branch `feat/r16-heat`, built to the Level heatmaps phase 3 contract (the
JavaScript SDK 0.13.0 is the reference, except that an interval of 1 second is
off, as the server never answers it). `ravensight/positions_test.odin` adds 14
tests; `odin test ravensight`: 208 tests pass on macOS arm64, and the two
examples build. Odin has no exceptions, so a getter cannot throw; a getter
that has nothing returns false. Not run: Windows, Linux, a live server, a real
game. Not tagged, pushed to GitHub or published.

## 0.8.0: scrub contract version 8 (November 29, 2026; shipped in 0.8.0)

Branch `feat/r16-scrub8`. `ravensight/testdata/scrub-vectors.json` is version 8
(132 cases, 51 timing cases). On the version 7 code at least 18 cases and 3 timing
cases failed (URLs after `_` or a digit, nested userinfo, a query after a
URL with no letter scheme, Unicode spaces, IPv6 forms ending in an IPv4
address; `eyJ-`, `-eyJ` and `eyJf-` took 5 to 6 s); all pass now,
a second scrub of each changes nothing, and every timing case scrubs 100,000
characters inside 3 seconds. `odin test ravensight`: 196 tests pass on macOS
arm64. Not run: Windows, Linux, a live server, a real game. Not tagged,
pushed to GitHub or published.

## 0.7.1: scrub contract version 7 and log severity (November 28, 2026)

Branch `feat/scrub-v7`. `ravensight/testdata/scrub-vectors.json` is version 7
(70 cases); the new cases failed on the version 6 code and pass now, and a
second scrub of each changes nothing. `.Error` lines are captured with
`rs_severity` `error`; a full inbox or boot buffer keeps the earliest log
errors and lets only a critical capture replace one. `odin test ravensight`:
194 tests pass on macOS arm64. `odin check ravensight -no-entry-point` and
`odin build examples/minimal` pass. Not run: Windows, Linux, a live server, a
real game. Not tagged, pushed to GitHub or published.
