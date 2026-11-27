package odnetlib

import "core:strings"

Parse_Status :: enum u8 {
	Complete,
	Incomplete,
	Error,
}

// Fast ASCII lowercase comparison without allocation
ascii_equal_case_insensitive :: proc(a: string, b: string) -> bool {
	if len(a) != len(b) do return false
	for i in 0..<len(a) {
		ca := a[i]
		cb := b[i]
		if ca >= 'A' && ca <= 'Z' do ca += 32
		if cb >= 'A' && cb <= 'Z' do cb += 32
		if ca != cb do return false
	}
	return true
}

// Fast ASCII string to integer parser
fast_parse_int :: proc(s: string) -> (int, bool) {
	val := 0
	if len(s) == 0 do return 0, false
	for i in 0..<len(s) {
		c := s[i]
		if c < '0' || c > '9' do return 0, false
		digit := int(c - '0')
		if val > (max(int) - digit) / 10 do return 0, false
		val = val * 10 + digit
	}
	return val, true
}

// RFC 9110 Section 5.6.2 token character (`tchar`)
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

is_valid_token :: proc(s: string) -> bool {
	if len(s) == 0 do return false
	for i in 0..<len(s) {
		if !is_tchar(s[i]) do return false
	}
	return true
}

// Rejects NUL (0x00) and ASCII CTLs (0x01..0x08, 0x0B..0x1F, 0x7F); allows HTAB (0x09).
has_invalid_ctl :: proc(s: string) -> bool {
	for i in 0..<len(s) {
		c := s[i]
		if (c < 0x20 && c != '\t') || c == 0x7F {
			return true
		}
	}
	return false
}

trim_ows :: proc(s: string) -> string {
	start := 0
	end := len(s)
	for start < end && (s[start] == ' ' || s[start] == '\t') {
		start += 1
	}
	for end > start && (s[end-1] == ' ' || s[end-1] == '\t') {
		end -= 1
	}
	return s[start:end]
}

// HTTP/1.1 Request Parser.
parse_request :: proc(buf: []u8, req: ^Request) -> (bytes_consumed: int, status: Parse_Status) {
	req^ = {}

	n := len(buf)
	if n < 4 do return 0, .Incomplete

	// 1. Locate the end of HTTP headers: "\r\n\r\n"
	header_end := -1
	header_end_len := 0

	for i := 0; i < n - 1; i += 1 {
		if buf[i] == '\r' && i + 3 < n && buf[i+1] == '\n' && buf[i+2] == '\r' && buf[i+3] == '\n' {
			header_end = i
			header_end_len = 4
			break
		}
		if buf[i] == '\n' && buf[i+1] == '\n' {
			return 0, .Error
		}
	}

	if header_end == -1 {
		if n > 8192 do return 0, .Error
		return 0, .Incomplete
	}
	if header_end > 8192 do return 0, .Error

	// 2. Parse Request-Line: METHOD SP URI SP HTTP/VERSION CRLF
	cursor := 0

	// Skip leading empty CRLF lines if any (RFC 9112 section 2.2)
	for cursor + 1 < header_end && buf[cursor] == '\r' && buf[cursor+1] == '\n' {
		cursor += 2
	}

	// Parse Method
	method_start := cursor
	for cursor < header_end && buf[cursor] != ' ' && buf[cursor] != '\r' && buf[cursor] != '\n' {
		cursor += 1
	}
	if cursor >= header_end || buf[cursor] != ' ' do return 0, .Error
	raw_method := string(buf[method_start:cursor])
	if !is_valid_token(raw_method) do return 0, .Error
	req.raw_method = raw_method
	req.method = method_from_string(raw_method)
	cursor += 1 // Skip space

	// Parse URI
	uri_start := cursor
	for cursor < header_end && buf[cursor] != ' ' && buf[cursor] != '\r' && buf[cursor] != '\n' {
		cursor += 1
	}
	if cursor >= header_end || buf[cursor] != ' ' do return 0, .Error
	raw_uri := string(buf[uri_start:cursor])
	if len(raw_uri) == 0 || has_invalid_ctl(raw_uri) do return 0, .Error
	req.uri = raw_uri
	cursor += 1 // Skip space

	// Split URI into path and query
	query_idx := strings.index_byte(raw_uri, '?')
	if query_idx >= 0 {
		req.path = raw_uri[:query_idx]
		req.query = raw_uri[query_idx+1:]
	} else {
		req.path = raw_uri
		req.query = ""
	}

	// Parse HTTP Version
	version_start := cursor
	for cursor < header_end && buf[cursor] != '\r' && buf[cursor] != '\n' {
		cursor += 1
	}
	version_str := string(buf[version_start:cursor])
	if version_str == "HTTP/1.1" {
		req.version_minor = 1
		req.keep_alive = true // Default keep-alive in HTTP/1.1
	} else if version_str == "HTTP/1.0" {
		req.version_minor = 0
		req.keep_alive = false
	} else {
		return 0, .Error
	}

	// Require strict CRLF after Request-Line when headers follow
	if cursor < header_end {
		if cursor + 1 >= header_end || buf[cursor] != '\r' || buf[cursor+1] != '\n' {
			return 0, .Error
		}
		cursor += 2
	}

	// 3. Parse Headers
	has_content_length := false
	has_host := false
	has_connection_close := false
	has_connection_keep_alive := false

	for cursor < header_end {
		h_name_start := cursor
		for cursor < header_end && buf[cursor] != ':' && buf[cursor] != '\r' && buf[cursor] != '\n' {
			cursor += 1
		}
		if cursor >= header_end || buf[cursor] != ':' do return 0, .Error
		h_name := string(buf[h_name_start:cursor])
		if !is_valid_token(h_name) do return 0, .Error
		cursor += 1 // Skip ':'

		// Skip optional linear whitespace (OWS)
		for cursor < header_end && (buf[cursor] == ' ' || buf[cursor] == '\t') {
			cursor += 1
		}

		h_val_start := cursor
		for cursor < header_end && buf[cursor] != '\r' && buf[cursor] != '\n' {
			cursor += 1
		}
		h_val_end := cursor
		for h_val_end > h_val_start && (buf[h_val_end-1] == ' ' || buf[h_val_end-1] == '\t') {
			h_val_end -= 1
		}
		h_val := string(buf[h_val_start:h_val_end])
		if has_invalid_ctl(h_val) do return 0, .Error

		// Require strict CRLF after header line when more headers follow
		if cursor < header_end {
			if cursor + 1 >= header_end || buf[cursor] != '\r' || buf[cursor+1] != '\n' {
				return 0, .Error
			}
			cursor += 2
		}

		if req.num_headers >= MAX_HEADERS {
			return 0, .Error
		}
		req.headers[req.num_headers] = Header{name = h_name, value = h_val}
		req.num_headers += 1

		if ascii_equal_case_insensitive(h_name, "Transfer-Encoding") {
			return 0, .Error
		} else if ascii_equal_case_insensitive(h_name, "Content-Length") {
			if has_content_length do return 0, .Error
			cl, ok := fast_parse_int(h_val)
			if !ok do return 0, .Error
			req.content_length = cl
			has_content_length = true
		} else if ascii_equal_case_insensitive(h_name, "Host") {
			if has_host do return 0, .Error
			has_host = true
		} else if ascii_equal_case_insensitive(h_name, "Connection") {
			rest := h_val
			for len(rest) > 0 {
				comma_idx := strings.index_byte(rest, ',')
				token: string
				if comma_idx >= 0 {
					token = trim_ows(rest[:comma_idx])
					rest = rest[comma_idx+1:]
				} else {
					token = trim_ows(rest)
					rest = ""
				}
				if len(token) == 0 do continue
				if ascii_equal_case_insensitive(token, "close") {
					has_connection_close = true
				} else if ascii_equal_case_insensitive(token, "keep-alive") {
					has_connection_keep_alive = true
				}
			}
		}
	}

	if req.version_minor == 1 && !has_host {
		return 0, .Error
	}
	if has_connection_close {
		req.keep_alive = false
	} else if has_connection_keep_alive {
		req.keep_alive = true
	}

	// 4. Body framing check
	body_start := header_end + header_end_len
	if req.content_length < 0 || req.content_length > max(int) - body_start {
		return 0, .Error
	}
	if req.content_length > n - body_start {
		return 0, .Incomplete
	}

	total_expected := body_start + req.content_length
	req.body = buf[body_start : total_expected]
	return total_expected, .Complete
}
