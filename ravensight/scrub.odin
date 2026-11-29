// scrub.odin - the device side of the error text scrub.
//
// Automatic captures are scrubbed here, before they are queued, with the
// rules the server applies again on ingest (the error capture contract,
// "Scrub"). In order:
//
//   1. A URL (scheme://...) loses its query, its fragment and any
//      user:password@ before the host.
//   2. "Bearer <token>", a JWT-shaped string (eyJ... dot ... dot ...) and a
//      gt_ key become [token].
//   3. An email address becomes [email].
//   4. C:\Users\<name> and C:\Documents and Settings\<name> (either slash,
//      any drive letter), /Users/<name> and /home/<name> become ~, the
//      whole name, spaces included.
//   5. An IPv4 address becomes [ip]; so does an IPv6 address written in
//      full (eight groups) or compressed with ::. An IPv6 match must have a
//      digit, so `Face::Add` is left alone.
//   6. A run of 32 or more characters from [A-Za-z0-9+/=_-] becomes
//      [token] unless it is a name or a path (contract version 7). A name has
//      no digit or '/', is made of words, and sits where code names sit:
//      followed by '(' or ' (', or right after '.' or '::'. A path has a '/',
//      every piece empty or under 32 characters and made of words, and
//      starts with '/' or is followed by a real extension ('.', 1 to 6
//      letters or digits, then the end or a byte outside the run alphabet).
//      A word part is under 32 characters, lower case, CamelCase or an
//      acronym, with its digits at the end (at most 4), and an all caps
//      part with a digit is at most 3 characters.
//
// Pure: no I/O, no clock, no state. scrub(scrub(x)) == scrub(x). Every
// matcher is a hand-written scan that keeps the leftmost-first meaning of
// the server's patterns; byte-wise, so multi-byte UTF-8 passes untouched.
// Every pass is linear. Callers still cut a field to 4 times its limit
// before scrubbing (scrub_field) and to the limit after.

package ravensight

import "core:strings"
import "core:unicode/utf8"

when ODIN_TEST {
	// Scrubs so far. Tests only: proves a capped capture is never scrubbed.
	scrub_calls: int
}

// Scrubs `text` with the contract's rules. The result is allocated with
// `allocator` (the temp allocator by default).
scrub_error_text :: proc(text: string, allocator := context.temp_allocator) -> string {
	when ODIN_TEST {
		scrub_calls += 1
	}
	if len(text) == 0 {
		return strings.clone(text, allocator)
	}
	s := text
	s = scrub_pass(s, match_url)
	s = scrub_pass(s, match_bearer)
	s = scrub_pass(s, match_jwt)
	s = scrub_pass(s, match_gt_key)
	s = scrub_pass(s, match_email)
	s = scrub_pass(s, match_home_windows)
	s = scrub_pass(s, match_home_unix)
	s = scrub_pass(s, match_ipv4)
	s = scrub_pass(s, match_ipv6_full)
	s = scrub_pass(s, match_ipv6_short)
	s = scrub_pass(s, match_long_run)
	s = scrub_pass(s, match_glued_email)
	// After the long runs (contract version 8 revision 3), so it can never
	// start inside a run and keep a secret's head.
	s = scrub_pass(s, match_ipv6_mapped)
	s = scrub_pass(s, match_url_userinfo)
	s = scrub_pass(s, match_url_query_last)
	return strings.clone(s, allocator)
}

// Cuts `text` to 4 times `limit` characters, scrubs it, and cuts the result
// to `limit`: a huge line never costs more than a bounded scrub.
scrub_field :: proc(text: string, limit: int) -> string {
	return cut_runes(scrub_error_text(cut_runes(text, 4 * limit)), limit)
}

// A matcher looks for one match starting exactly at `i`. On a match it
// returns where the match ends and what replaces it (possibly the matched
// text itself, when a candidate is kept). On a miss, `resume` past `i` says
// no match can start before it, which keeps every pass linear.
@(private)
Scrub_Matcher :: #type proc(s: string, i: int) -> (end: int, replacement: string, ok: bool, resume: int)

// Replaces every leftmost, non-overlapping match, like a global regex
// replace. Allocates in the temp allocator.
@(private)
scrub_pass :: proc(s: string, match: Scrub_Matcher) -> string {
	b := strings.builder_make(context.temp_allocator)
	i := 0
	for i < len(s) {
		end, rep, ok, resume := match(s, i)
		if ok && end > i {
			strings.write_string(&b, rep)
			i = end
			continue
		}
		if !ok && resume > i + 1 {
			strings.write_string(&b, s[i:resume])
			i = resume
			continue
		}
		strings.write_byte(&b, s[i])
		i += 1
	}
	return strings.to_string(b)
}

@(private)
is_alpha_byte :: proc(c: u8) -> bool {
	return c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z'
}

@(private)
is_digit_byte :: proc(c: u8) -> bool {
	return c >= '0' && c <= '9'
}

@(private)
is_alnum_byte :: proc(c: u8) -> bool {
	return is_alpha_byte(c) || is_digit_byte(c)
}

@(private)
is_word_byte :: proc(c: u8) -> bool {
	return is_alnum_byte(c) || c == '_'
}

@(private)
is_hex_byte :: proc(c: u8) -> bool {
	return is_digit_byte(c) || c >= 'a' && c <= 'f' || c >= 'A' && c <= 'F'
}

// A word boundary before s[i], given that s[i] is a word character.
@(private)
boundary_before :: proc(s: string, i: int) -> bool {
	return i == 0 || !is_word_byte(s[i - 1])
}

// A word boundary at `i`, given that s[i-1] is a word character.
@(private)
boundary_at :: proc(s: string, i: int) -> bool {
	return i >= len(s) || !is_word_byte(s[i])
}

@(private)
lower_byte :: proc(c: u8) -> u8 {
	return c >= 'A' && c <= 'Z' ? c + 32 : c
}

// Case-insensitive literal match at `i`.
@(private)
match_fold :: proc(s: string, i: int, lit: string) -> bool {
	if i + len(lit) > len(s) {
		return false
	}
	for k in 0 ..< len(lit) {
		if lower_byte(s[i + k]) != lower_byte(lit[k]) {
			return false
		}
	}
	return true
}

@(private)
has_digit :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		if is_digit_byte(s[i]) {
			return true
		}
	}
	return false
}

// The length of the whitespace character at s[i], 0 when there is none:
// JavaScript's `\s`, which the server uses (contract version 8): U+0009 to
// U+000D, U+0020, U+00A0, U+1680, U+2000 to U+200A, U+2028, U+2029, U+202F,
// U+205F, U+3000 and U+FEFF, decoded from UTF-8.
@(private)
space_len :: proc(s: string, i: int) -> int {
	c := s[i]
	if c == ' ' || (c >= 0x09 && c <= 0x0D) {
		return 1
	}
	if c < 0x80 {
		return 0
	}
	rest := s[i:]
	if strings.has_prefix(rest, "\u00A0") || strings.has_prefix(rest, "\u1680") ||
	   strings.has_prefix(rest, "\u2028") || strings.has_prefix(rest, "\u2029") ||
	   strings.has_prefix(rest, "\u202F") || strings.has_prefix(rest, "\u205F") ||
	   strings.has_prefix(rest, "\u3000") || strings.has_prefix(rest, "\uFEFF") {
		return c == 0xC2 ? 2 : 3
	}
	// U+2000 to U+200A: E2 80 80 to E2 80 8A.
	if len(rest) >= 3 && c == 0xE2 && rest[1] == 0x80 && rest[2] >= 0x80 && rest[2] <= 0x8A {
		return 3
	}
	return 0
}

// A URL stop character: whitespace, a quote, `<` or `>`.
@(private)
is_url_stop :: proc(s: string, i: int) -> bool {
	c := s[i]
	return c == '\'' || c == '"' || c == '<' || c == '>' || space_len(s, i) > 0
}

// A byte of the version 7 scheme alphabet: [a-z0-9+.-], either case.
@(private)
is_v7_scheme_byte :: proc(c: u8) -> bool {
	return is_alnum_byte(c) || c == '+' || c == '.' || c == '-'
}

// From `j`, the end of `[^\s/?#'"<>]*` and the last `@` in it (-1 if none).
@(private)
scan_userinfo :: proc(s: string, j: int) -> (end: int, last_at: int) {
	k := j
	last_at = -1
	for k < len(s) {
		c := s[k]
		if c == '/' || c == '?' || c == '#' || is_url_stop(s, k) {
			break
		}
		if c == '@' {
			last_at = k
		}
		k += 1
	}
	return k, last_at
}

// From `j`, the host and path `[^\s?#'"<>]*`, then the end of an optional
// query or fragment `[?#][^\s'"<>]*` (a `(` does not end it).
@(private)
scan_host_and_query :: proc(s: string, j: int) -> (path_end: int, end: int) {
	p := j
	for p < len(s) && s[p] != '?' && s[p] != '#' && !is_url_stop(s, p) {
		p += 1
	}
	q := p
	if q < len(s) && (s[q] == '?' || s[q] == '#') {
		for q < len(s) && !is_url_stop(s, q) {
			q += 1
		}
	}
	return p, q
}

// 1. scheme://[userinfo@]host/path[?query][#fragment] keeps scheme, host and
// path. Version 7's rule, unchanged: the scheme starts with a letter where
// the character before is not one of [a-z0-9+.-].
@(private)
match_url :: proc(s: string, i: int) -> (int, string, bool, int) {
	if !is_v7_scheme_byte(s[i]) || (i > 0 && is_v7_scheme_byte(s[i - 1])) {
		return 0, "", false, 0
	}
	j := i
	for j < len(s) && is_v7_scheme_byte(s[j]) {
		j += 1
	}
	if !is_alpha_byte(s[i]) || !strings.has_prefix(s[j:], "://") {
		return 0, "", false, j // every start inside this run stops at the same place
	}
	j += 3
	head := s[i:j]
	// user:password@ up to the LAST '@' before the path, as on the server.
	_, last_at := scan_userinfo(s, j)
	if last_at >= 0 {
		j = last_at + 1
	}
	path_end, end := scan_host_and_query(s, j)
	return end, strings.concatenate({head, s[j:path_end]}, context.temp_allocator), true, 0
}

@(private)
is_continuation_byte :: proc(c: u8) -> bool {
	return c & 0xC0 == 0x80
}

// Whether the character that starts at byte i is a word character of the
// last URL passes (contract version 8): an ASCII letter or digit, `_`, `+`,
// `.`, `-`, or a character outside ASCII that is not whitespace.
@(private)
is_scheme_word_at :: proc(s: string, i: int) -> bool {
	c := s[i]
	if c < 0x80 {
		return is_alnum_byte(c) || c == '_' || c == '+' || c == '.' || c == '-'
	}
	return space_len(s, i) == 0
}

// The end of the (possibly empty) scheme word at `i` when `://` follows it,
// or -1. A word starts only on a character boundary where the character
// before is not a word character.
@(private)
scheme_word_end :: proc(s: string, i: int) -> int {
	if is_continuation_byte(s[i]) {
		return -1
	}
	if i > 0 {
		k := i - 1
		for k > 0 && i - k < 4 && is_continuation_byte(s[k]) {
			k -= 1
		}
		if is_scheme_word_at(s, k) {
			return -1
		}
	}
	j := i
	for j < len(s) && (is_continuation_byte(s[j]) || is_scheme_word_at(s, j)) {
		j += 1
	}
	if !strings.has_prefix(s[j:], "://") {
		return -1
	}
	return j + 3
}

// 13. Last pass A (contract version 8): every `word://` loses a userinfo
// `...@` right after it, without consuming the path, so a URL nested in
// another URL's path loses its password too.
@(private)
match_url_userinfo :: proc(s: string, i: int) -> (int, string, bool, int) {
	j := scheme_word_end(s, i)
	if j < 0 {
		return 0, "", false, 0
	}
	_, last_at := scan_userinfo(s, j)
	if last_at < 0 {
		return 0, "", false, 0
	}
	return last_at + 1, s[i:j], true, 0
}

// 14. Last pass B (contract version 8): `word://host/path` loses its query
// and fragment, wherever the word starts (`1.https://`, `éhttps://`,
// `[token]://`, `(://`).
@(private)
match_url_query_last :: proc(s: string, i: int) -> (int, string, bool, int) {
	j := scheme_word_end(s, i)
	if j < 0 {
		return 0, "", false, 0
	}
	path_end, end := scan_host_and_query(s, j)
	return end, strings.concatenate({s[i:path_end]}, context.temp_allocator), true, 0
}

// 2a. Bearer <token>
@(private)
match_bearer :: proc(s: string, i: int) -> (int, string, bool, int) {
	if !boundary_before(s, i) || !match_fold(s, i, "bearer") {
		return 0, "", false, 0
	}
	j := i + 6
	if j >= len(s) || space_len(s, j) == 0 {
		return 0, "", false, 0
	}
	for j < len(s) && space_len(s, j) > 0 {
		j += space_len(s, j)
	}
	start := j
	for j < len(s) {
		c := s[j]
		if !(is_alnum_byte(c) || c == '-' || c == '.' || c == '_' || c == '~' || c == '+' || c == '/') {
			break
		}
		j += 1
	}
	if j == start {
		return 0, "", false, 0
	}
	for j < len(s) && s[j] == '=' {
		j += 1
	}
	return j, "[token]", true, 0
}

@(private)
is_jwt_byte :: proc(c: u8) -> bool {
	return is_alnum_byte(c) || c == '_' || c == '-'
}

// 2b. eyJ<segment>.<segment>.<segment?>, with version 7's exact output in
// linear time (contract version 8): a failed start skips to the end of its
// first segment, because every later start in that segment fails the same way.
@(private)
match_jwt :: proc(s: string, i: int) -> (int, string, bool, int) {
	if !boundary_before(s, i) || !strings.has_prefix(s[i:], "eyJ") {
		return 0, "", false, 0
	}
	j := i + 3
	for j < len(s) && is_jwt_byte(s[j]) {j += 1}
	first_end := j
	if j == i + 3 || j >= len(s) || s[j] != '.' {
		return 0, "", false, first_end
	}
	j += 1
	start := j
	for j < len(s) && is_jwt_byte(s[j]) {j += 1}
	if j == start || j >= len(s) || s[j] != '.' {
		return 0, "", false, first_end
	}
	j += 1
	for j < len(s) && is_jwt_byte(s[j]) {j += 1}
	return j, "[token]", true, 0
}

// 2c. gt_<key>
@(private)
match_gt_key :: proc(s: string, i: int) -> (int, string, bool, int) {
	if !boundary_before(s, i) || !strings.has_prefix(s[i:], "gt_") {
		return 0, "", false, 0
	}
	j := i + 3
	start := j
	for j < len(s) && is_word_byte(s[j]) {j += 1}
	if j == start {
		return 0, "", false, 0
	}
	return j, "[token]", true, 0
}

@(private)
is_email_local_byte :: proc(c: u8) -> bool {
	return is_alnum_byte(c) || c == '.' || c == '_' || c == '%' || c == '+' || c == '-'
}

// [A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,} anchored at `i`, with the
// longest domain whose last label is 2+ letters: the match end, or -1. Also
// returns where the local part's run ends (a miss can skip to it).
@(private)
email_at :: proc(s: string, i: int) -> (end: int, local_end: int) {
	j := i
	for j < len(s) && is_email_local_byte(s[j]) {j += 1}
	if j == i || j >= len(s) || s[j] != '@' {
		return -1, j
	}
	d := j + 1
	e := d
	for e < len(s) && (is_alnum_byte(s[e]) || s[e] == '.' || s[e] == '-') {e += 1}
	for k := e - 1; k > d; k -= 1 {
		if s[k] != '.' {
			continue
		}
		n := k + 1
		for n < e && is_alpha_byte(s[n]) {n += 1}
		if n - (k + 1) >= 2 {
			return n, j
		}
	}
	return -1, j
}

// 3. local@domain.tld, version 7's rule exactly: an address starts only
// where the character before is not a local part character (the server's
// lookbehind reads the original text, so not right after a match either).
@(private)
match_email :: proc(s: string, i: int) -> (int, string, bool, int) {
	if !is_email_local_byte(s[i]) || (i > 0 && is_email_local_byte(s[i - 1])) {
		return 0, "", false, 0
	}
	end, local_end := email_at(s, i)
	if end < 0 {
		return 0, "", false, local_end // the same '@' and domain for every start in the run
	}
	return end, "[email]", true, 0
}

// 5e. Glued emails (contract version 8), after the long runs: at the end of
// every `[email]`, an address that starts right there becomes `[email]`
// too, as many times in a row as one is found. It starts only at an
// `[email]`, so it is linear.
@(private)
match_glued_email :: proc(s: string, i: int) -> (int, string, bool, int) {
	if !strings.has_prefix(s[i:], "[email]") {
		return 0, "", false, 0
	}
	end := i + len("[email]")
	count := 0
	for {
		next, _ := email_at(s, end)
		if next < 0 {
			break
		}
		end = next
		count += 1
	}
	if count == 0 {
		return 0, "", false, end
	}
	return end, strings.repeat("[email]", count + 1, context.temp_allocator), true, 0
}

@(private)
// A home folder is the whole segment up to the next slash, quote, <, >, ':'
// or end of line, spaces included (contract 5): a name can be `Jo Ann`.
is_path_name_byte :: proc(c: u8) -> bool {
	switch c {
	case '/', '\\', '\'', '"', '<', '>', ':', '\r', '\n':
		return false
	}
	return true
}

// 4a. C:\Users\<name> or C:\Documents and Settings\<name>, either slash
@(private)
match_home_windows :: proc(s: string, i: int) -> (int, string, bool, int) {
	// No word boundary before the drive letter, as on the server: `1C:\Users\ann`.
	// `C:\Users\` is 9 bytes; the name after it may be empty, so a text
	// that ends right there still becomes `~`, as on the server.
	if !is_alpha_byte(s[i]) || i + 9 > len(s) {
		return 0, "", false, 0
	}
	if s[i + 1] != ':' || (s[i + 2] != '\\' && s[i + 2] != '/') {
		return 0, "", false, 0
	}
	j: int
	if match_fold(s, i + 3, "users") {
		j = i + 3 + len("users")
	} else if match_fold(s, i + 3, "documents and settings") {
		j = i + 3 + len("documents and settings")
	} else {
		return 0, "", false, 0
	}
	if j >= len(s) || (s[j] != '\\' && s[j] != '/') {
		return 0, "", false, 0
	}
	j += 1
	// The name may be empty (`C:\Users\/x`), as on the server.
	for j < len(s) && is_path_name_byte(s[j]) {j += 1}
	return j, "~", true, 0
}

// 4b. /Users/<name> or /home/<name>
@(private)
match_home_unix :: proc(s: string, i: int) -> (int, string, bool, int) {
	if s[i] != '/' {
		return 0, "", false, 0
	}
	rest := s[i + 1:]
	j: int
	if strings.has_prefix(rest, "Users/") {
		j = i + 7
	} else if strings.has_prefix(rest, "home/") {
		j = i + 6
	} else {
		return 0, "", false, 0
	}
	// The name may be empty (`C:\Users\/x`), as on the server.
	for j < len(s) && is_path_name_byte(s[j]) {j += 1}
	return j, "~", true, 0
}

// The length of the run of `pred` bytes starting at `i`.
@(private)
run_of :: proc(s: string, i: int, pred: proc(c: u8) -> bool, limit := max(int)) -> int {
	j := i
	for j < len(s) && j - i < limit && pred(s[j]) {j += 1}
	return j - i
}

// 5a. \b(\d{1,3}\.){3}\d{1,3}\b
@(private)
match_ipv4 :: proc(s: string, i: int) -> (int, string, bool, int) {
	if !is_digit_byte(s[i]) || !boundary_before(s, i) {
		return 0, "", false, 0
	}
	j := i
	for g in 0 ..< 4 {
		n := run_of(s, j, is_digit_byte, 4)
		if n < 1 || n > 3 {
			return 0, "", false, 0
		}
		j += n
		if g < 3 {
			if j >= len(s) || s[j] != '.' {
				return 0, "", false, 0
			}
			j += 1
		}
	}
	if !boundary_at(s, j) {
		return 0, "", false, 0
	}
	return j, "[ip]", true, 0
}

// 5b. \b([0-9a-f]{1,4}:){7}[0-9a-f]{1,4}\b, digit or not
@(private)
match_ipv6_full :: proc(s: string, i: int) -> (int, string, bool, int) {
	if !is_hex_byte(s[i]) || !boundary_before(s, i) {
		return 0, "", false, 0
	}
	j := i
	for g in 0 ..< 8 {
		n := run_of(s, j, is_hex_byte, 5)
		if n < 1 || n > 4 {
			return 0, "", false, 0
		}
		j += n
		if g < 7 {
			if j >= len(s) || s[j] != ':' {
				return 0, "", false, 0
			}
			j += 1
		}
	}
	if !boundary_at(s, j) {
		return 0, "", false, 0
	}
	// Eight groups are an address with or without a digit (contract version
	// 8); only the short form needs one.
	return j, "[ip]", true, 0
}

// 5c. (\b h(:h){0,6})? :: (h(:h){0,6}\b)?  replaced by [ip] only when the
// match has a digit; a match without one is kept as it is.
@(private)
match_ipv6_short :: proc(s: string, i: int) -> (int, string, bool, int) {
	j := i
	if is_hex_byte(s[i]) && boundary_before(s, i) {
		k := i
		groups := 0
		for groups < 7 {
			n := run_of(s, k, is_hex_byte, 5)
			if n < 1 || n > 4 {
				break
			}
			k += n
			groups += 1
			if strings.has_prefix(s[k:], "::") {
				j = k
				break
			}
			if k < len(s) && s[k] == ':' && groups < 7 {
				k += 1
				continue
			}
			break
		}
	}
	if !strings.has_prefix(s[j:], "::") {
		return 0, "", false, 0
	}
	j += 2
	// The right part: groups separated by single ':', the longest prefix of
	// whole groups that ends on a word boundary.
	end := j
	k := j
	for g in 0 ..< 7 {
		n := run_of(s, k, is_hex_byte, 5)
		if n < 1 || n > 4 {
			break
		}
		k += n
		if boundary_at(s, k) {
			end = k
		}
		if g < 6 && k + 1 < len(s) && s[k] == ':' && is_hex_byte(s[k + 1]) {
			k += 1
			continue
		}
		break
	}
	match := s[i:end]
	if has_digit(match) {
		return end, "[ip]", true, 0
	}
	return end, match, true, 0
}

@(private)
is_hex_or_colon_byte :: proc(c: u8) -> bool {
	return is_hex_byte(c) || c == ':'
}

// 5d. (?<![0-9A-Fa-f:])[0-9A-Fa-f:]*:\[ip\] becomes [ip] when it holds `::`
// (contract version 8): a short form that ended in an IPv4 address, which
// the IPv4 rule already replaced (`::ffff:[ip]`, `::[ip]`). One start per
// run of hex digits and colons, so linear.
@(private)
match_ipv6_mapped :: proc(s: string, i: int) -> (int, string, bool, int) {
	if !is_hex_or_colon_byte(s[i]) || (i > 0 && is_hex_or_colon_byte(s[i - 1])) {
		return 0, "", false, 0
	}
	j := i
	for j < len(s) && is_hex_or_colon_byte(s[j]) {
		j += 1
	}
	if s[j - 1] != ':' || !strings.has_prefix(s[j:], "[ip]") {
		return 0, "", false, j
	}
	if strings.contains(s[i:j], "::") {
		return j + 4, "[ip]", true, 0
	}
	return j + 4, s[i:j + 4], true, 0
}

@(private)
is_token_byte :: proc(c: u8) -> bool {
	return is_alnum_byte(c) || c == '+' || c == '/' || c == '=' || c == '_' || c == '-'
}

@(private)
is_lower_digit_byte :: proc(c: u8) -> bool {
	return c >= 'a' && c <= 'z' || is_digit_byte(c)
}

@(private)
is_upper_byte :: proc(c: u8) -> bool {
	return c >= 'A' && c <= 'Z'
}

// Contract version 7, ported from the server's rule 6. A word part is under
// 32 characters and lower case (`inventory`), CamelCase (`InventorySlot2`)
// or an acronym of 1 to 6 capitals or digits (`UI`, `UE5`). Its digits are
// one run of at most 4 at its end (so `abc123def456` is not a word), and an
// all caps part with both a capital and a digit is at most 3 characters
// (`UE5` and `X86` are words, `AB12` is not).
@(private)
is_word_part :: proc(p: string) -> bool {
	if len(p) == 0 || len(p) >= 32 {
		return false
	}
	// ^[^0-9]*[0-9]{0,4}$
	digits := 0
	for digits < len(p) && is_digit_byte(p[len(p) - 1 - digits]) {digits += 1}
	if digits > 4 || has_digit(p[:len(p) - digits]) {
		return false
	}
	// ^[A-Z0-9]{1,6}$ (all caps): with both a capital and a digit, at most
	// 3 characters, whichever shape below it also matches (AB12 is CamelCase
	// shaped but grouped capitals, not a word).
	if len(p) <= 6 {
		caps, has_upper := true, false
		for i in 0 ..< len(p) {
			if is_upper_byte(p[i]) {
				has_upper = true
			} else if !is_digit_byte(p[i]) {
				caps = false
				break
			}
		}
		if caps {
			return !(has_upper && digits > 0 && len(p) > 3)
		}
	}
	// ^[a-z0-9]+$
	lower := true
	for i in 0 ..< len(p) {
		if !is_lower_digit_byte(p[i]) {
			lower = false
			break
		}
	}
	if lower {
		return true
	}
	// ^[A-Z][a-z0-9]*(?:[A-Z][a-z0-9]+)*$
	if !is_upper_byte(p[0]) {
		return false
	}
	i := 1
	for i < len(p) && is_lower_digit_byte(p[i]) {i += 1}
	for i < len(p) {
		if !is_upper_byte(p[i]) {
			return false
		}
		i += 1
		start := i
		for i < len(p) && is_lower_digit_byte(p[i]) {i += 1}
		if i == start {
			return false
		}
	}
	return true
}

// Split on '_' or '-', every part empty or a word part. A path piece
// (`allow_empty` false) has no empty part: no doubled, leading or trailing
// separator, as in version 6.
@(private)
is_words :: proc(text: string, allow_empty := true) -> bool {
	start := 0
	for i in 0 ..= len(text) {
		if i < len(text) && text[i] != '_' && text[i] != '-' {
			continue
		}
		if i == start {
			if !allow_empty {
				return false
			}
		} else if !is_word_part(text[start:i]) {
			return false
		}
		start = i + 1
	}
	return true
}

// A combining mark (U+0300-036F, U+1AB0-1AFF, U+1DC0-1DFF, U+20D0-20FF,
// U+FE20-FE2F) decoded from the UTF-8 at `at`.
@(private)
is_combining_mark_at :: proc(s: string, at: int) -> bool {
	if at >= len(s) {
		return false
	}
	r, _ := utf8.decode_rune_in_string(s[at:])
	return (r >= 0x0300 && r <= 0x036F) || (r >= 0x1AB0 && r <= 0x1AFF) ||
		(r >= 0x1DC0 && r <= 0x1DFF) || (r >= 0x20D0 && r <= 0x20FF) || (r >= 0xFE20 && r <= 0xFE2F)
}

// A '(' at `at` that opens a call: a combining mark right after it fails
// closed, so it is not a call.
@(private)
is_call_at :: proc(s: string, at: int) -> bool {
	return at < len(s) && s[at] == '(' && !is_combining_mark_at(s, at + 1)
}

// A name: no digit, no '/', made of words, where code names sit: followed by
// '(' or ' (' (a call or a stack frame), or right after '.' or '::'.
@(private)
is_name_run :: proc(s: string, i: int, n: int) -> bool {
	run := s[i:i + n]
	if has_digit(run) || strings.index_byte(run, '/') >= 0 || !is_words(run) {
		return false
	}
	end := i + n
	call := is_call_at(s, end) || (end < len(s) && s[end] == ' ' && is_call_at(s, end + 1))
	member := (i >= 1 && s[i - 1] == '.') || (i >= 2 && s[i - 2] == ':' && s[i - 1] == ':')
	return call || member
}

// A path: a '/', every '/' piece empty or under 32 characters and made of
// words, and evidence: it starts with '/', or a real extension follows it
// ('.', 1 to 6 letters or digits, then the end or a byte outside the run
// alphabet, so `.a1b2c3d4e5` and `.gd_<secret>` are not extensions).
@(private)
is_path_run :: proc(s: string, i: int, n: int) -> bool {
	run := s[i:i + n]
	if strings.index_byte(run, '/') < 0 {
		return false
	}
	end := i + n
	extension := false
	if end < len(s) && s[end] == '.' {
		m := 0
		for end + 1 + m < len(s) && is_alnum_byte(s[end + 1 + m]) {m += 1}
		after := end + 1 + m
		extension = m >= 1 && m <= 6 && (after >= len(s) || !is_token_byte(s[after]))
	}
	if run[0] != '/' && !extension {
		return false
	}
	rest := run
	for piece in strings.split_iterator(&rest, "/") {
		if len(piece) > 0 && (len(piece) >= 32 || !is_words(piece, allow_empty = false)) {
			return false
		}
	}
	return true
}

// 6. [A-Za-z0-9+/=_-]{32,} becomes [token] unless it is a name or a path.
@(private)
match_long_run :: proc(s: string, i: int) -> (int, string, bool, int) {
	n := run_of(s, i, is_token_byte)
	if n < 32 {
		return 0, "", false, i + n
	}
	if !is_name_run(s, i, n) && !is_path_run(s, i, n) {
		return i + n, "[token]", true, 0
	}
	return i + n, s[i:i + n], true, 0
}
