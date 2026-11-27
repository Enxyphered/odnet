package odnetlib

import "core:testing"

@(test)
test_response_header_and_body_guards :: proc(t: ^testing.T) {
	res: Response
	response_init(&res)

	testing.expect(t, !response_add_header(&res, "", "val"), "empty header name must be rejected")
	testing.expect(t, !response_add_header(&res, "X-Test\r\n", "val"), "CR/LF in header name must be rejected")
	testing.expect(t, !response_add_header(&res, "X-Test", "val\nEvil: 1"), "LF in header value must be rejected")
	testing.expect(t, response_add_header(&res, "X-Test", "ok"), "valid header should succeed")

	res.num_headers = -1
	testing.expect(t, !response_add_header(&res, "X-Neg", "val"), "negative num_headers must be rejected")

	response_set_body_string(&res, "hello", "text/plain\r\nInjected: 1")
	testing.expect_value(t, res.content_type, "application/octet-stream")
	testing.expect_value(t, string(res.body), "hello")

	response_set_body(&res, transmute([]u8)string("hi"), "text/plain; charset=utf-8")
	testing.expect_value(t, res.content_type, "text/plain; charset=utf-8")
}

@(test)
test_request_bounds_and_form_value :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	req: Request
	req.num_params = 999
	req.num_headers = -5
	_, ok_param := get_param(&req, "missing")
	testing.expect(t, !ok_param, "clamped get_param should not panic")
	_, ok_hdr := get_header(&req, "missing")
	testing.expect(t, !ok_hdr, "clamped get_header should not panic")

	// Empty Content-Type parses body
	req.num_headers = 0
	req.body = transmute([]u8)string("a=1&b=hello+world")
	val, ok := get_form_value(&req, "b")
	testing.expect(t, ok && val == "hello world", "empty Content-Type should parse form body")

	// application/x-www-form-urlencoded with charset parses body
	req.headers[0] = Header{name = "Content-Type", value = "application/x-www-form-urlencoded; charset=utf-8"}
	req.num_headers = 1
	val2, ok2 := get_form_value(&req, "a")
	testing.expect(t, ok2 && val2 == "1", "urlencoded Content-Type should parse form body")

	// application/json skips body and falls back to query
	req.headers[0] = Header{name = "Content-Type", value = "application/json"}
	req.query = "q=from_query"
	_, ok3 := get_form_value(&req, "a")
	testing.expect(t, !ok3, "JSON Content-Type should not parse body as form-urlencoded")
	qval, ok4 := get_form_value(&req, "q")
	testing.expect(t, ok4 && qval == "from_query", "JSON Content-Type should still check query string")
}

@(test)
test_mime_and_date_updates :: proc(t: ^testing.T) {
	testing.expect_value(t, mime_lookup("app.mjs"), "text/javascript; charset=utf-8")
	testing.expect_value(t, mime_lookup("app.cjs"), "text/javascript; charset=utf-8")
	testing.expect_value(t, mime_lookup("site.webmanifest"), "application/manifest+json")

	d := update_date_cache()
	testing.expect_value(t, len(d), 29)
}
