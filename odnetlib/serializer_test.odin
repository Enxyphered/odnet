package odnetlib

import "core:strings"
import "core:testing"

@(test)
test_serialize_nil_and_status_bounds :: proc(t: ^testing.T) {
	buf: [1024]u8

	n, ok := serialize_response(nil, buf[:])
	testing.expect(t, !ok && n == 0, "nil response must fail")

	res: Response
	response_init(&res)

	res.status = Status_Code(0)
	n, ok = serialize_response(&res, buf[:])
	testing.expect(t, !ok && n == 0, "status 0 must fail")

	res.status = Status_Code(99)
	n, ok = serialize_response(&res, buf[:])
	testing.expect(t, !ok && n == 0, "status 99 must fail")

	res.status = Status_Code(600)
	n, ok = serialize_response(&res, buf[:])
	testing.expect(t, !ok && n == 0, "status 600 must fail")

	res.status = Status_Code(599)
	n, ok = serialize_response(&res, buf[:])
	testing.expect(t, ok && n > 0, "status 599 should succeed")
}

@(test)
test_serialize_bodyless_responses :: proc(t: ^testing.T) {
	buf: [1024]u8

	statuses := [?]Status_Code{Status_Code(100), Status_Code(103), .No_Content, .Not_Modified}
	for s in statuses {
		res: Response
		response_init(&res)
		res.status = s
		res.body = transmute([]u8)string("should-not-appear")

		n, ok := serialize_response(&res, buf[:])
		testing.expect(t, ok, "bodyless status should serialize")
		out := string(buf[:n])
		testing.expect(t, !strings.contains(out, "should-not-appear"), "body must be omitted for 1xx/204/304")
		testing.expect(t, !strings.contains(out, "Content-Length:"), "Content-Length must be omitted for 1xx/204/304")
		testing.expect(t, strings.has_suffix(out, "\r\n\r\n"), "response must end with CRLFCRLF")
	}
}

@(test)
test_serialize_header_validation :: proc(t: ^testing.T) {
	buf: [1024]u8

	invalid_names := [?]string{
		"",
		"Bad Name",
		"Bad:Name",
		"Bad\tName",
		"Bad\rName",
		"Bad\nName",
		"Bad\x00Name",
		"Bad/Name",
		"Bad(Name)",
		"Bad=Name",
	}
	for name in invalid_names {
		res: Response
		response_init(&res)
		res.headers[0] = Header{name = name, value = "ok"}
		res.num_headers = 1
		_, ok := serialize_response(&res, buf[:])
		testing.expect(t, !ok, "invalid header name must be rejected")
	}

	invalid_values := [?]string{
		"val\r\nInjected: 1",
		"val\n",
		"val\r",
		"val\x00",
		"val\x01",
		"val\x1f",
		"val\x7f",
	}
	for val in invalid_values {
		res: Response
		response_init(&res)
		res.headers[0] = Header{name = "X-Test", value = val}
		res.num_headers = 1
		_, ok := serialize_response(&res, buf[:])
		testing.expect(t, !ok, "header value with CTL must be rejected")

		response_init(&res)
		res.content_type = val
		_, ok = serialize_response(&res, buf[:])
		testing.expect(t, !ok, "content_type with CTL must be rejected")
	}

	res: Response
	response_init(&res)
	res.headers[0] = Header{name = "X-Token_1.0!#$%&'*+^`|~", value = "ok\twith-tab and spaces"}
	res.num_headers = 1
	n, ok := serialize_response(&res, buf[:])
	testing.expect(t, ok && n > 0, "valid tchar header name and HTAB value should succeed")
}

@(test)
test_serialize_duplicate_and_conflicting_headers :: proc(t: ^testing.T) {
	buf: [1024]u8

	// Reject Transfer-Encoding
	res: Response
	response_init(&res)
	res.headers[0] = Header{name = "Transfer-Encoding", value = "chunked"}
	res.num_headers = 1
	_, ok := serialize_response(&res, buf[:])
	testing.expect(t, !ok, "Transfer-Encoding must be rejected")

	// Reject duplicate Content-Length
	response_init(&res)
	res.headers[0] = Header{name = "Content-Length", value = "0"}
	res.headers[1] = Header{name = "content-length", value = "0"}
	res.num_headers = 2
	_, ok = serialize_response(&res, buf[:])
	testing.expect(t, !ok, "duplicate Content-Length must be rejected")

	// Reject custom Content-Length on 204 / 1xx
	response_init(&res)
	res.status = .No_Content
	res.headers[0] = Header{name = "Content-Length", value = "0"}
	res.num_headers = 1
	_, ok = serialize_response(&res, buf[:])
	testing.expect(t, !ok, "Content-Length on 204 must be rejected")

	// Reject conflicting Content-Length vs non-empty body
	response_init(&res)
	res.body = transmute([]u8)string("hello")
	res.headers[0] = Header{name = "Content-Length", value = "99"}
	res.num_headers = 1
	_, ok = serialize_response(&res, buf[:])
	testing.expect(t, !ok, "conflicting Content-Length must be rejected")

	// Reject non-zero Content-Length on non-bodyless 200 with empty body
	response_init(&res)
	res.headers[0] = Header{name = "Content-Length", value = "500"}
	res.num_headers = 1
	_, ok = serialize_response(&res, buf[:])
	testing.expect(t, !ok, "non-zero Content-Length on empty-body 200 must be rejected")

	// Allow matching Content-Length: 0 on 200 with empty body
	response_init(&res)
	res.headers[0] = Header{name = "Content-Length", value = "0"}
	res.num_headers = 1
	n, ok_zero := serialize_response(&res, buf[:])
	testing.expect(t, ok_zero, "matching Content-Length: 0 on empty-body 200 should succeed")
	out := string(buf[:n])
	testing.expect_value(t, strings.count(out, "Content-Length:"), 1)
	testing.expect(t, strings.contains(out, "Content-Length: 0\r\n"), "should preserve matching Content-Length: 0")

	// Skip duplicate Connection / Server / Date / Content-Type
	response_init(&res)
	res.keep_alive = true
	res.headers[0] = Header{name = "Connection", value = "close"}
	res.headers[1] = Header{name = "Server", value = "other"}
	res.headers[2] = Header{name = "Date", value = "Mon, 01 Jan 2024 00:00:00 GMT"}
	res.headers[3] = Header{name = "Content-Type", value = "application/octet-stream"}
	res.num_headers = 4
	n, ok = serialize_response(&res, buf[:])
	testing.expect(t, ok, "duplicate standard headers should be skipped without failing")
	out = string(buf[:n])
	testing.expect_value(t, strings.count(out, "Connection:"), 1)
	testing.expect(t, strings.contains(out, "Connection: keep-alive\r\n"), "res.keep_alive must remain authoritative")
	testing.expect_value(t, strings.count(out, "Server:"), 1)
	testing.expect_value(t, strings.count(out, "Date:"), 1)
	testing.expect_value(t, strings.count(out, "Content-Type:"), 1)
}

@(test)
test_serialize_small_buffer_bounds :: proc(t: ^testing.T) {
	res: Response
	response_init(&res)
	res.body = transmute([]u8)string("hi")

	// Determine exact serialized length using a large buffer
	large_buf: [1024]u8
	exact_len, ok_large := serialize_response(&res, large_buf[:])
	testing.expect(t, ok_large && exact_len < 512, "typical small response should be under 512 bytes")

	// Exact-size buffer (< 512) must succeed now that 512-byte floor is removed
	exact_buf := make([]u8, exact_len, context.temp_allocator)
	n_exact, ok_exact := serialize_response(&res, exact_buf)
	testing.expect(t, ok_exact && n_exact == exact_len, "exact-fit buffer under 512 bytes must succeed")

	// One byte short must fail cleanly
	short_buf := make([]u8, exact_len - 1, context.temp_allocator)
	n_short, ok_short := serialize_response(&res, short_buf)
	testing.expect(t, !ok_short && n_short == 0, "buffer 1 byte too small must fail")

	// Empty buffer must fail cleanly
	n_empty, ok_empty := serialize_response(&res, nil)
	testing.expect(t, !ok_empty && n_empty == 0, "empty buffer must fail")
}

@(test)
test_serialize_num_headers_bounds :: proc(t: ^testing.T) {
	buf: [1024]u8

	res: Response
	response_init(&res)

	res.num_headers = -1
	n, ok := serialize_response(&res, buf[:])
	testing.expect(t, !ok && n == 0, "negative num_headers must fail")

	res.num_headers = len(res.headers) + 1
	n, ok = serialize_response(&res, buf[:])
	testing.expect(t, !ok && n == 0, "num_headers exceeding len(res.headers) must fail")
}
