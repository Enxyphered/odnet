package odnetlib

import "core:strings"

is_tchar :: #force_inline proc(c: u8) -> bool {
	if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') {
		return true
	}
	switch c {
	case '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~':
		return true
	}
	return false
}

is_valid_header_name :: proc(name: string) -> bool {
	if len(name) == 0 {
		return false
	}
	for i in 0..<len(name) {
		if !is_tchar(name[i]) {
			return false
		}
	}
	return true
}

has_invalid_header_chars :: proc(s: string) -> bool {
	for i in 0..<len(s) {
		c := s[i]
		if (c < 0x20 && c != '\t') || c == 0x7F {
			return true
		}
	}
	return false
}

// Fast integer to ASCII decimal writer
fast_write_int :: proc(buf: []u8, offset: int, val: int) -> (int, bool) {
	if offset < 0 || offset >= len(buf) {
		return 0, false
	}
	if val == 0 {
		buf[offset] = '0'
		return offset + 1, true
	}

	cur := offset
	uval: uint
	if val < 0 {
		buf[cur] = '-'
		cur += 1
		uval = 0 - uint(val)
	} else {
		uval = uint(val)
	}

	temp: [32]u8
	digits := 0
	for uval > 0 {
		temp[digits] = u8('0' + (uval % 10))
		uval /= 10
		digits += 1
	}

	if digits > len(buf) - cur {
		return 0, false
	}
	for i := digits - 1; i >= 0; i -= 1 {
		buf[cur] = temp[i]
		cur += 1
	}
	return cur, true
}

// Fast string copy into byte buffer
fast_write_str :: #force_inline proc(buf: []u8, offset: int, s: string) -> (int, bool) {
	n := len(s)
	if offset < 0 || offset > len(buf) || n > len(buf) - offset {
		return 0, false
	}
	copy(buf[offset : offset + n], transmute([]u8)s)
	return offset + n, true
}

// Serializes an HTTP/1.1 response into the destination buffer.
serialize_response :: proc(res: ^Response, out_buf: []u8) -> (bytes_written: int, ok: bool) {
	if res == nil do return 0, false
	status_code := int(res.status)
	if status_code < 100 || status_code > 599 {
		return 0, false
	}
	if res.num_headers < 0 || res.num_headers > len(res.headers) {
		return 0, false
	}
	if has_invalid_header_chars(res.content_type) {
		return 0, false
	}

	is_1xx_or_204 := (status_code >= 100 && status_code < 200) || status_code == 204
	is_bodyless := is_1xx_or_204 || status_code == 304
	body_len := len(res.body)

	has_custom_content_length := false
	for i in 0..<res.num_headers {
		h := res.headers[i]
		if !is_valid_header_name(h.name) || has_invalid_header_chars(h.value) {
			return 0, false
		}
		if strings.equal_fold(h.name, "Transfer-Encoding") {
			return 0, false
		}
		if strings.equal_fold(h.name, "Content-Length") {
			if has_custom_content_length || is_1xx_or_204 {
				return 0, false
			}
			cl_val, cl_ok := fast_parse_int(h.value)
			if !cl_ok {
				return 0, false
			}
			if !is_bodyless && body_len > 0 && cl_val != body_len {
				return 0, false
			}
			has_custom_content_length = true
		}
	}

	cur := 0

	// 1. Status-Line: HTTP/1.1 200 OK\r\n
	cur = fast_write_str(out_buf, cur, "HTTP/1.1 ") or_return
	cur = fast_write_int(out_buf, cur, status_code) or_return
	cur = fast_write_str(out_buf, cur, " ") or_return
	cur = fast_write_str(out_buf, cur, status_reason(res.status)) or_return
	cur = fast_write_str(out_buf, cur, "\r\n") or_return

	// 2. Server header
	cur = fast_write_str(out_buf, cur, "Server: odnet/1.0\r\n") or_return

	// 3. Date header (cached)
	date_str := update_date_cache()
	cur = fast_write_str(out_buf, cur, "Date: ") or_return
	cur = fast_write_str(out_buf, cur, date_str) or_return
	cur = fast_write_str(out_buf, cur, "\r\n") or_return

	// 4. Content-Type
	emitted_content_type := len(res.content_type) > 0
	if emitted_content_type {
		cur = fast_write_str(out_buf, cur, "Content-Type: ") or_return
		cur = fast_write_str(out_buf, cur, res.content_type) or_return
		cur = fast_write_str(out_buf, cur, "\r\n") or_return
	}

	// 5. Content-Length (omitted for 1xx/204/304 per RFC 9112 §6.3, or if already supplied)
	if !is_bodyless && !has_custom_content_length {
		cur = fast_write_str(out_buf, cur, "Content-Length: ") or_return
		cur = fast_write_int(out_buf, cur, body_len) or_return
		cur = fast_write_str(out_buf, cur, "\r\n") or_return
	}

	// 6. Connection header
	if res.keep_alive {
		cur = fast_write_str(out_buf, cur, "Connection: keep-alive\r\n") or_return
	} else {
		cur = fast_write_str(out_buf, cur, "Connection: close\r\n") or_return
	}

	// 7. Custom headers (skipping headers already controlled/emitted above)
	for i in 0..<res.num_headers {
		h := res.headers[i]
		if strings.equal_fold(h.name, "Server") ||
		   strings.equal_fold(h.name, "Date") ||
		   strings.equal_fold(h.name, "Connection") {
			continue
		}
		if strings.equal_fold(h.name, "Content-Type") {
			if emitted_content_type {
				continue
			}
			emitted_content_type = true
		}
		if is_bodyless && strings.equal_fold(h.name, "Content-Length") {
			continue
		}
		cur = fast_write_str(out_buf, cur, h.name) or_return
		cur = fast_write_str(out_buf, cur, ": ") or_return
		cur = fast_write_str(out_buf, cur, h.value) or_return
		cur = fast_write_str(out_buf, cur, "\r\n") or_return
	}

	// 8. End of headers
	cur = fast_write_str(out_buf, cur, "\r\n") or_return

	// 9. Append body (omitted for 1xx, 204, and 304)
	if !is_bodyless && body_len > 0 {
		if body_len > len(out_buf) - cur {
			return 0, false
		}
		copy(out_buf[cur : cur + body_len], res.body)
		cur += body_len
	}

	return cur, true
}
