package http

import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"

@(private)
live_tests_enabled :: proc() -> bool {
	return os.get_env("UBREW_LIVE_TESTS", context.temp_allocator) == "1"
}

// Deterministic offline unit tests for header_cb (Content-Length parsing &
// redirect reset semantics).
@(test)
test_header_cb_parses_and_resets_on_redirect :: proc(t: ^testing.T) {
	ss := header_sink_state{}

	feed :: proc(ss: ^header_sink_state, line: string) {
		_ = header_cb(raw_data(line), 1, len(line), ss)
	}

	feed(&ss, "HTTP/2 302 \r\n")
	feed(&ss, "Content-Length: 123\r\n")
	testing.expect(t, ss.has_length && ss.content_length == 123, "should parse Content-Length")

	// A subsequent redirect response without Content-Length must clear it.
	feed(&ss, "HTTP/2 200 \r\n")
	feed(&ss, "Content-Type: application/json\r\n")
	testing.expect(t, !ss.has_length && ss.content_length == 0, "should clear Content-Length on new status line")

	feed(&ss, "content-length: 45678\r\n")
	testing.expect(t, ss.has_length && ss.content_length == 45678, "should parse lowercase Content-Length")
}

@(test)
test_fetch_parallel_rejects_empty_or_mismatched :: proc(t: ^testing.T) {
	testing.expect(t, !fetch_parallel(nil, nil), "empty slice must return false")
	testing.expect(t, !fetch_parallel([]string{"https://example.com"}, nil), "mismatched lengths must return false")
}

// Live HTTPS integration tests — opt-in via UBREW_LIVE_TESTS=1 (`mise run test-http-live`).
@(test)
test_fetch_to_file_downloads_over_https :: proc(t: ^testing.T) {
	if !live_tests_enabled() do return
	dir, derr := os.make_directory_temp("", "ubrew-http-test-*", context.allocator)
	testing.expect(t, derr == nil, "make_directory_temp should succeed")
	if derr != nil do return
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	out_path, _ := filepath.join({dir, "cask.json"}, context.allocator)
	defer delete(out_path)

	ok := fetch_to_file("https://formulae.brew.sh/api/cask.json", out_path)
	testing.expect(t, ok, "fetch_to_file should succeed over HTTPS")
	if !ok do return
	st, err := os.stat(out_path, context.allocator)
	testing.expect(t, err == nil, "stat should succeed")
	testing.expect(t, st.size > 100000, "downloaded file should be substantial")
}

@(test)
test_fetch_buffer_over_https :: proc(t: ^testing.T) {
	if !live_tests_enabled() do return
	buf := make([]u8, 32 * 1024 * 1024, context.allocator)
	defer delete(buf)
	n, ok := fetch_buffer("https://formulae.brew.sh/api/cask.json", buf)
	testing.expect(t, ok, "fetch_buffer should succeed")
	if !ok do return
	testing.expect(t, n > 100000, "buffered body should be substantial")
	trimmed := strings.trim_space(string(buf[:n]))
	testing.expect(t, len(trimmed) > 0 && trimmed[0] == '[', "body should start with [")
}

@(test)
test_fetch_parallel_downloads :: proc(t: ^testing.T) {
	if !live_tests_enabled() do return
	dir, derr := os.make_directory_temp("", "ubrew-http-par-*", context.allocator)
	testing.expect(t, derr == nil, "make_directory_temp should succeed")
	if derr != nil do return
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	out1, _ := filepath.join({dir, "cask.json"}, context.allocator)
	out2, _ := filepath.join({dir, "formula.json"}, context.allocator)
	defer delete(out1)
	defer delete(out2)

	urls := []string{
		"https://formulae.brew.sh/api/cask.json",
		"https://formulae.brew.sh/api/formula.json",
	}
	outs := []string{out1, out2}
	ok := fetch_parallel(urls, outs)
	testing.expect(t, ok, "fetch_parallel should succeed")
	for out_path in outs {
		st, err := os.stat(out_path, context.allocator)
		testing.expect(t, err == nil, "stat should succeed")
		testing.expect(t, st.size > 100000, "each file should be substantial")
	}
}

@(test)
test_head_content_length_returns_length :: proc(t: ^testing.T) {
	if !live_tests_enabled() do return
	n := head_content_length("https://formulae.brew.sh/api/cask.json")
	testing.expect(t, n > 0, "head_content_length should return a positive length")
}
