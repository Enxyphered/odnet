package odnetlib

import "core:fmt"
import "core:strings"
import "core:testing"

@(test)
test_parse_valid_http11_request :: proc(t: ^testing.T) {
	raw := "GET /hello?a=1 HTTP/1.1\r\nHost: example.com\r\nX-Custom: val\r\n\r\n"
	req: Request
	consumed, status := parse_request(transmute([]u8)raw, &req)
	testing.expect_value(t, status, Parse_Status.Complete)
	testing.expect_value(t, consumed, len(raw))
	testing.expect_value(t, req.method, Method.GET)
	testing.expect_value(t, req.raw_method, "GET")
	testing.expect_value(t, req.path, "/hello")
	testing.expect_value(t, req.query, "a=1")
	testing.expect_value(t, req.version_minor, u8(1))
	testing.expect_value(t, req.keep_alive, true)
	testing.expect_value(t, req.num_headers, 2)
}

@(test)
test_parse_resets_request_before_early_return :: proc(t: ^testing.T) {
	req: Request
	req.method = .POST
	req.raw_method = "POST"
	req.uri = "/stale"
	req.path = "/stale"
	req.query = "x=1"
	req.version_minor = 1
	req.num_headers = 3
	req.num_params = 2
	req.content_length = 42
	req.keep_alive = true

	consumed, status := parse_request(transmute([]u8)string("GET"), &req)
	testing.expect_value(t, status, Parse_Status.Incomplete)
	testing.expect_value(t, consumed, 0)
	testing.expect_value(t, req.method, Method.UNKNOWN)
	testing.expect_value(t, req.raw_method, "")
	testing.expect_value(t, req.uri, "")
	testing.expect_value(t, req.path, "")
	testing.expect_value(t, req.query, "")
	testing.expect_value(t, req.version_minor, u8(0))
	testing.expect_value(t, req.num_headers, 0)
	testing.expect_value(t, req.num_params, 0)
	testing.expect_value(t, req.content_length, 0)
	testing.expect_value(t, req.keep_alive, false)
}

@(test)
test_parse_rejects_invalid_method_and_header_names :: proc(t: ^testing.T) {
	cases := []string{
		"GET\t / HTTP/1.1\r\nHost: example.com\r\n\r\n",
		"G\x00T / HTTP/1.1\r\nHost: example.com\r\n\r\n",
		"GET\x7f / HTTP/1.1\r\nHost: example.com\r\n\r\n",
		"GET / HTTP/1.1\r\nHost: example.com\r\nContent-Length : 5\r\n\r\n12345",
		"GET / HTTP/1.1\r\nHost: example.com\r\n Content-Length: 5\r\n\r\n12345",
		"GET / HTTP/1.1\r\nHost: example.com\r\n\tX-Obs-Fold: val\r\n\r\n",
		"GET / HTTP/1.1\r\nHost: example.com\r\nX\x00Name: val\r\n\r\n",
		"GET / HTTP/1.1\r\nHost: example.com\r\nX\x01Name: val\r\n\r\n",
		"GET / HTTP/1.1\r\nHost: example.com\r\nX\x7fName: val\r\n\r\n",
	}

	for raw in cases {
		req: Request
		consumed, status := parse_request(transmute([]u8)raw, &req)
		testing.expect_value(t, status, Parse_Status.Error)
		testing.expect_value(t, consumed, 0)
	}
}

@(test)
test_parse_rejects_ctl_and_nul_in_uri_and_header_values :: proc(t: ^testing.T) {
	cases := []string{
		"GET /a\x00b HTTP/1.1\r\nHost: example.com\r\n\r\n",
		"GET /a\x01b HTTP/1.1\r\nHost: example.com\r\n\r\n",
		"GET /a\x08b HTTP/1.1\r\nHost: example.com\r\n\r\n",
		"GET /a\x0bb HTTP/1.1\r\nHost: example.com\r\n\r\n",
		"GET /a\x1fb HTTP/1.1\r\nHost: example.com\r\n\r\n",
		"GET /a\x7fb HTTP/1.1\r\nHost: example.com\r\n\r\n",
		"GET / HTTP/1.1\r\nHost: example.com\r\nX-Test: a\x00b\r\n\r\n",
		"GET / HTTP/1.1\r\nHost: example.com\r\nX-Test: a\x01b\r\n\r\n",
		"GET / HTTP/1.1\r\nHost: example.com\r\nX-Test: a\x08b\r\n\r\n",
		"GET / HTTP/1.1\r\nHost: example.com\r\nX-Test: a\x0bb\r\n\r\n",
		"GET / HTTP/1.1\r\nHost: example.com\r\nX-Test: a\x1fb\r\n\r\n",
		"GET / HTTP/1.1\r\nHost: example.com\r\nX-Test: a\x7fb\r\n\r\n",
	}

	for raw in cases {
		req: Request
		consumed, status := parse_request(transmute([]u8)raw, &req)
		testing.expect_value(t, status, Parse_Status.Error)
		testing.expect_value(t, consumed, 0)
	}

	// HTAB (0x09) inside header value is valid OWS per RFC 9110.
	valid := "GET / HTTP/1.1\r\nHost: example.com\r\nX-Test: a\tb\r\n\r\n"
	req: Request
	consumed, status := parse_request(transmute([]u8)valid, &req)
	testing.expect_value(t, status, Parse_Status.Complete)
	testing.expect_value(t, consumed, len(valid))
}

@(test)
test_parse_rejects_too_many_headers :: proc(t: ^testing.T) {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)

	strings.write_string(&b, "GET / HTTP/1.1\r\nHost: example.com\r\n")
	for i in 0..<MAX_HEADERS {
		fmt.sbprintf(&b, "X-H-%d: v\r\n", i)
	}
	strings.write_string(&b, "\r\n")

	raw := strings.to_string(b)
	req: Request
	consumed, status := parse_request(transmute([]u8)raw, &req)
	testing.expect_value(t, status, Parse_Status.Error)
	testing.expect_value(t, consumed, 0)
}

@(test)
test_parse_enforces_single_host_on_http11 :: proc(t: ^testing.T) {
	// Missing Host on HTTP/1.1 -> Error
	missing_host := "GET / HTTP/1.1\r\nX-Test: 1\r\n\r\n"
	req1: Request
	c1, s1 := parse_request(transmute([]u8)missing_host, &req1)
	testing.expect_value(t, s1, Parse_Status.Error)
	testing.expect_value(t, c1, 0)

	// Duplicate Host on HTTP/1.1 -> Error
	dup_host := "GET / HTTP/1.1\r\nHost: a.com\r\nHost: b.com\r\n\r\n"
	req2: Request
	c2, s2 := parse_request(transmute([]u8)dup_host, &req2)
	testing.expect_value(t, s2, Parse_Status.Error)
	testing.expect_value(t, c2, 0)

	// Missing Host on HTTP/1.0 -> Complete
	http10 := "GET / HTTP/1.0\r\n\r\n"
	req3: Request
	c3, s3 := parse_request(transmute([]u8)http10, &req3)
	testing.expect_value(t, s3, Parse_Status.Complete)
	testing.expect_value(t, c3, len(http10))
}

@(test)
test_parse_connection_header_tokens :: proc(t: ^testing.T) {
	// close, keep-alive -> close wins (keep_alive = false)
	raw1 := "GET / HTTP/1.1\r\nHost: example.com\r\nConnection: close, keep-alive\r\n\r\n"
	req1: Request
	c1, s1 := parse_request(transmute([]u8)raw1, &req1)
	testing.expect_value(t, s1, Parse_Status.Complete)
	testing.expect_value(t, c1, len(raw1))
	testing.expect_value(t, req1.keep_alive, false)

	// keep-alive, Upgrade on HTTP/1.0 -> keep_alive = true
	raw2 := "GET / HTTP/1.0\r\nConnection:  keep-alive , \tUpgrade \r\n\r\n"
	req2: Request
	c2, s2 := parse_request(transmute([]u8)raw2, &req2)
	testing.expect_value(t, s2, Parse_Status.Complete)
	testing.expect_value(t, c2, len(raw2))
	testing.expect_value(t, req2.keep_alive, true)

	// Upgrade only on HTTP/1.1 -> keeps default true
	raw3 := "GET / HTTP/1.1\r\nHost: example.com\r\nConnection: Upgrade\r\n\r\n"
	req3: Request
	c3, s3 := parse_request(transmute([]u8)raw3, &req3)
	testing.expect_value(t, s3, Parse_Status.Complete)
	testing.expect_value(t, c3, len(raw3))
	testing.expect_value(t, req3.keep_alive, true)
}

@(test)
test_parse_content_length_valid_body :: proc(t: ^testing.T) {
	// Non-empty body with Content-Length
	raw1 := "POST /submit HTTP/1.1\r\nHost: example.com\r\nContent-Length: 11\r\n\r\nhello world"
	req1: Request
	c1, s1 := parse_request(transmute([]u8)raw1, &req1)
	testing.expect_value(t, s1, Parse_Status.Complete)
	testing.expect_value(t, c1, len(raw1))
	testing.expect_value(t, req1.content_length, 11)
	testing.expect_value(t, string(req1.body), "hello world")

	// Zero Content-Length (case-insensitive header name)
	raw2 := "POST /empty HTTP/1.1\r\nHost: example.com\r\ncontent-length: 0\r\n\r\n"
	req2: Request
	c2, s2 := parse_request(transmute([]u8)raw2, &req2)
	testing.expect_value(t, s2, Parse_Status.Complete)
	testing.expect_value(t, c2, len(raw2))
	testing.expect_value(t, req2.content_length, 0)
	testing.expect_value(t, len(req2.body), 0)
}

@(test)
test_parse_content_length_incomplete_body :: proc(t: ^testing.T) {
	cases := []string{
		"POST /submit HTTP/1.1\r\nHost: example.com\r\nContent-Length: 5\r\n\r\n",
		"POST /submit HTTP/1.1\r\nHost: example.com\r\nContent-Length: 10\r\n\r\nhello",
	}

	for raw in cases {
		req: Request
		consumed, status := parse_request(transmute([]u8)raw, &req)
		testing.expect_value(t, status, Parse_Status.Incomplete)
		testing.expect_value(t, consumed, 0)
	}
}

@(test)
test_parse_content_length_pipelined_trailing_bytes :: proc(t: ^testing.T) {
	first := "POST /a HTTP/1.1\r\nHost: example.com\r\nContent-Length: 5\r\n\r\nhello"
	second := "GET /b HTTP/1.1\r\nHost: example.com\r\n\r\n"
	raw := strings.concatenate({first, second})
	defer delete(raw)

	req1: Request
	c1, s1 := parse_request(transmute([]u8)raw, &req1)
	testing.expect_value(t, s1, Parse_Status.Complete)
	testing.expect_value(t, c1, len(first))
	testing.expect(t, c1 < len(raw), "consumed should be less than total pipelined buffer length")
	testing.expect_value(t, req1.content_length, 5)
	testing.expect_value(t, string(req1.body), "hello")

	// Remaining bytes parse as the second pipelined request
	req2: Request
	c2, s2 := parse_request(transmute([]u8)raw[c1:], &req2)
	testing.expect_value(t, s2, Parse_Status.Complete)
	testing.expect_value(t, c2, len(second))
	testing.expect_value(t, req2.path, "/b")
}

@(test)
test_parse_rejects_duplicate_content_length :: proc(t: ^testing.T) {
	cases := []string{
		"POST / HTTP/1.1\r\nHost: example.com\r\nContent-Length: 5\r\nContent-Length: 5\r\n\r\nhello",
		"POST / HTTP/1.1\r\nHost: example.com\r\nContent-Length: 5\r\nContent-Length: 6\r\n\r\nhello",
		"POST / HTTP/1.1\r\nHost: example.com\r\nContent-Length: 0\r\ncontent-length: 0\r\n\r\n",
	}

	for raw in cases {
		req: Request
		consumed, status := parse_request(transmute([]u8)raw, &req)
		testing.expect_value(t, status, Parse_Status.Error)
		testing.expect_value(t, consumed, 0)
	}
}

@(test)
test_parse_rejects_invalid_content_length :: proc(t: ^testing.T) {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	fmt.sbprintf(&b, "POST / HTTP/1.1\r\nHost: example.com\r\nContent-Length: %d\r\n\r\n", max(int))
	max_int_cl := strings.to_string(b)

	cases := []string{
		"POST / HTTP/1.1\r\nHost: example.com\r\nContent-Length: \r\n\r\n",
		"POST / HTTP/1.1\r\nHost: example.com\r\nContent-Length: abc\r\n\r\n",
		"POST / HTTP/1.1\r\nHost: example.com\r\nContent-Length: 5a\r\n\r\n12345",
		"POST / HTTP/1.1\r\nHost: example.com\r\nContent-Length: +5\r\n\r\n12345",
		"POST / HTTP/1.1\r\nHost: example.com\r\nContent-Length: -1\r\n\r\n",
		"POST / HTTP/1.1\r\nHost: example.com\r\nContent-Length: 999999999999999999999999999999\r\n\r\n",
		max_int_cl,
	}

	for raw in cases {
		req: Request
		consumed, status := parse_request(transmute([]u8)raw, &req)
		testing.expect_value(t, status, Parse_Status.Error)
		testing.expect_value(t, consumed, 0)
	}
}

@(test)
test_parse_rejects_transfer_encoding :: proc(t: ^testing.T) {
	cases := []string{
		"POST / HTTP/1.1\r\nHost: example.com\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
		"POST / HTTP/1.1\r\nHost: example.com\r\ntransfer-encoding: gzip\r\n\r\n",
		"POST / HTTP/1.1\r\nHost: example.com\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\nhello",
	}

	for raw in cases {
		req: Request
		consumed, status := parse_request(transmute([]u8)raw, &req)
		testing.expect_value(t, status, Parse_Status.Error)
		testing.expect_value(t, consumed, 0)
	}
}
