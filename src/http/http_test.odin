package http

import "core:testing"
import "core:fmt"
import "core:os"
import "core:strings"

// Real HTTPS fetch: the in-process libcurl client downloads and returns the
// body. Requires network access (e.g. formulae.brew.sh).
@(test)
test_fetch_to_file_downloads_over_https :: proc(t: ^testing.T) {
	out_path := "/tmp/ubrew-http-test-cask.json"
	ok := fetch_to_file("https://formulae.brew.sh/api/cask.json", out_path)
	testing.expect(t, ok, "fetch_to_file should succeed over HTTPS")
	if !ok {
		return
	}
	defer os.remove(out_path)
	st, err := os.stat(out_path, context.allocator)
	testing.expect(t, err == nil, "stat should succeed")
	testing.expect(t, st.size > 100000, "downloaded file should be substantial")
}

@(test)
test_fetch_buffer_over_https :: proc(t: ^testing.T) {
	buf := make([]u8, 32 * 1024 * 1024, context.allocator)
	n, ok := fetch_buffer("https://formulae.brew.sh/api/cask.json", buf)
	testing.expect(t, ok, "fetch_buffer should succeed")
	if !ok {
		return
	}
	testing.expect(t, n > 100000, "buffered body should be substantial")
	// Body should start with JSON array
	trimmed := strings.trim_space(string(buf[:n]))
	testing.expect(t, len(trimmed) > 0 && trimmed[0] == '[', "body should start with [")
	delete(buf)
}

@(test)
test_fetch_parallel_downloads :: proc(t: ^testing.T) {
	urls := []string{
		"https://formulae.brew.sh/api/cask.json",
		"https://formulae.brew.sh/api/formula.json",
	}
	outs := []string{"/tmp/ubrew-http-test-1.json", "/tmp/ubrew-http-test-2.json"}
	ok := fetch_parallel(urls, outs)
	testing.expect(t, ok, "fetch_parallel should succeed")
	for i in 0..<len(outs) {
		st, err := os.stat(outs[i], context.allocator)
		testing.expect(t, err == nil, "stat should succeed")
		testing.expect(t, st.size > 100000, "each file should be substantial")
		defer os.remove(outs[i])
	}
}

@(test)
test_head_content_length_returns_length :: proc(t: ^testing.T) {
	// ghcr.io answers with Content-Length on a HEAD; use a stable endpoint.
	// We can't rely on a fixed value, just expect a non-zero length.
	n := head_content_length("https://formulae.brew.sh/api/cask.json")
	testing.expect(t, n > 0, "head_content_length should return a positive length")
}
