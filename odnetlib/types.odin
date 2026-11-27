package odnetlib

import "core:strings"
import "core:sync"

// HTTP Methods
Method :: enum u8 {
	UNKNOWN,
	GET,
	HEAD,
	POST,
	PUT,
	DELETE,
	OPTIONS,
	PATCH,
}

method_from_string :: proc(s: string) -> Method {
	switch s {
	case "GET":     return .GET
	case "HEAD":    return .HEAD
	case "POST":    return .POST
	case "PUT":     return .PUT
	case "DELETE":  return .DELETE
	case "OPTIONS": return .OPTIONS
	case "PATCH":   return .PATCH
	case:           return .UNKNOWN
	}
}

method_to_string :: proc(m: Method) -> string {
	switch m {
	case .GET:     return "GET"
	case .HEAD:    return "HEAD"
	case .POST:    return "POST"
	case .PUT:     return "PUT"
	case .DELETE:  return "DELETE"
	case .OPTIONS: return "OPTIONS"
	case .PATCH:   return "PATCH"
	case .UNKNOWN: fallthrough
	case:          return "UNKNOWN"
	}
}

// HTTP Status Codes
Status_Code :: enum u16 {
	OK                    = 200,
	Created               = 201,
	Accepted              = 202,
	No_Content            = 204,
	Moved_Permanently     = 301,
	Found                 = 302,
	Not_Modified          = 304,
	Bad_Request           = 400,
	Unauthorized          = 401,
	Forbidden             = 403,
	Not_Found             = 404,
	Method_Not_Allowed    = 405,
	Payload_Too_Large     = 413,
	URI_Too_Long          = 414,
	Internal_Server_Error = 500,
	Not_Implemented       = 501,
	Bad_Gateway           = 502,
	Service_Unavailable   = 503,
}

status_reason :: proc(code: Status_Code) -> string {
	switch code {
	case .OK:                    return "OK"
	case .Created:               return "Created"
	case .Accepted:              return "Accepted"
	case .No_Content:            return "No Content"
	case .Moved_Permanently:     return "Moved Permanently"
	case .Found:                 return "Found"
	case .Not_Modified:          return "Not Modified"
	case .Bad_Request:           return "Bad Request"
	case .Unauthorized:          return "Unauthorized"
	case .Forbidden:             return "Forbidden"
	case .Not_Found:             return "Not Found"
	case .Method_Not_Allowed:    return "Method Not Allowed"
	case .Payload_Too_Large:     return "Payload Too Large"
	case .URI_Too_Long:          return "URI Too Long"
	case .Internal_Server_Error: return "Internal Server Error"
	case .Not_Implemented:       return "Not Implemented"
	case .Bad_Gateway:           return "Bad Gateway"
	case .Service_Unavailable:   return "Service Unavailable"
	case:                        return "Unknown"
	}
}

// Header represents a name-value string view pointing into the socket buffer
Header :: struct {
	name:  string,
	value: string,
}

// Route parameter extracted from dynamic path templates (e.g. {shortId} -> "abc-123")
Param :: struct {
	key:   string,
	value: string, // Direct slice into req.path
}

MAX_HEADERS :: 64
MAX_PARAMS  :: 16

// Request parsed from raw input buffer.
Request :: struct {
	method:         Method,
	raw_method:     string,
	uri:            string,
	path:           string,
	query:          string,
	version_minor:  u8,      // 0 = HTTP/1.0, 1 = HTTP/1.1
	headers:        [MAX_HEADERS]Header,
	num_headers:    int,
	params:         [MAX_PARAMS]Param,
	num_params:     int,
	body:           []u8,
	content_length: int,
	keep_alive:     bool,
}

get_param :: proc(req: ^Request, key: string) -> (string, bool) {
	if req == nil do return "", false
	n := clamp(req.num_params, 0, len(req.params))
	for i in 0 ..< n {
		if req.params[i].key == key {
			return req.params[i].value, true
		}
	}
	return "", false
}

get_header :: proc(req: ^Request, key: string) -> (string, bool) {
	if req == nil do return "", false
	n := clamp(req.num_headers, 0, len(req.headers))
	for i in 0 ..< n {
		if ascii_equal_case_insensitive(req.headers[i].name, key) {
			return req.headers[i].value, true
		}
	}
	return "", false
}

hex_to_int :: #force_inline proc(c: u8) -> int {
	if c >= '0' && c <= '9' do return int(c - '0')
	if c >= 'a' && c <= 'f' do return int(c - 'a' + 10)
	if c >= 'A' && c <= 'F' do return int(c - 'A' + 10)
	return -1
}

url_decode :: proc(s: string, allocator := context.temp_allocator) -> string {
	if strings.index_any(s, "%+") < 0 {
		return strings.clone(s, allocator)
	}

	b := strings.builder_make_len_cap(0, len(s), allocator)
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c == '+' {
			strings.write_byte(&b, ' ')
		} else if c == '%' && i + 2 < len(s) {
			h1 := hex_to_int(s[i + 1])
			h2 := hex_to_int(s[i + 2])
			if h1 >= 0 && h2 >= 0 {
				strings.write_byte(&b, u8((h1 << 4) | h2))
				i += 2
			} else {
				strings.write_byte(&b, '%')
			}
		} else {
			strings.write_byte(&b, c)
		}
	}
	return strings.to_string(b)
}

get_query_param :: proc(query_str: string, key: string, allocator := context.temp_allocator) -> (string, bool) {
	s := query_str
	for len(s) > 0 {
		amp_idx := strings.index_byte(s, '&')
		pair := ""
		if amp_idx >= 0 {
			pair = s[:amp_idx]
			s = s[amp_idx + 1:]
		} else {
			pair = s
			s = ""
		}
		eq_idx := strings.index_byte(pair, '=')
		if eq_idx >= 0 {
			k := pair[:eq_idx]
			v := pair[eq_idx + 1:]
			decoded_k := url_decode(k, context.temp_allocator) if strings.index_any(k, "%+") >= 0 else k
			if decoded_k == key {
				return url_decode(v, allocator), true
			}
		} else {
			decoded_k := url_decode(pair, context.temp_allocator) if strings.index_any(pair, "%+") >= 0 else pair
			if decoded_k == key {
				return "", true
			}
		}
	}
	return "", false
}

@(private)
is_form_urlencoded :: proc(req: ^Request) -> bool {
	ct, ok := get_header(req, "Content-Type")
	if !ok do return true
	if semi := strings.index_byte(ct, ';'); semi >= 0 {
		ct = ct[:semi]
	}
	ct = strings.trim_space(ct)
	return len(ct) == 0 || ascii_equal_case_insensitive(ct, "application/x-www-form-urlencoded")
}

// Looks up a form parameter by key. Parses req.body only when Content-Type is absent,
// empty, or application/x-www-form-urlencoded; otherwise falls back to req.query.
get_form_value :: proc(req: ^Request, key: string, allocator := context.temp_allocator) -> (string, bool) {
	if req == nil do return "", false
	if len(req.body) > 0 && is_form_urlencoded(req) {
		if val, ok := get_query_param(string(req.body), key, allocator); ok {
			return val, true
		}
	}
	if len(req.query) > 0 {
		if val, ok := get_query_param(req.query, key, allocator); ok {
			return val, true
		}
	}
	return "", false
}

// Response structure populated by route handlers.
Response :: struct {
	status:        Status_Code,
	content_type:  string,
	headers:       [32]Header,
	num_headers:   int,
	body:          []u8,
	keep_alive:    bool,
}

response_init :: proc(res: ^Response) {
	res.status = .OK
	res.content_type = "text/plain; charset=utf-8"
	res.num_headers = 0
	res.body = nil
	res.keep_alive = true
}

@(private)
contains_crlf_or_nul :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		switch s[i] {
		case '\r', '\n', 0:
			return true
		}
	}
	return false
}

response_add_header :: proc(res: ^Response, name: string, value: string) -> bool {
	if res == nil || len(name) == 0 || contains_crlf_or_nul(name) || contains_crlf_or_nul(value) {
		return false
	}
	if res.num_headers >= 0 && res.num_headers < len(res.headers) {
		res.headers[res.num_headers] = Header{name = name, value = value}
		res.num_headers += 1
		return true
	}
	return false
}

// Sets the response body and content type. If content_type contains CR, LF, or NUL,
// it falls back to "application/octet-stream" to prevent header injection.
response_set_body :: proc(res: ^Response, body: []u8, content_type: string = "text/plain; charset=utf-8") {
	res.body = body
	res.content_type = "application/octet-stream" if contains_crlf_or_nul(content_type) else content_type
	if res.status == Status_Code(0) do res.status = .OK
}

// Sets the response body from a string and content type. Rejects CR, LF, or NUL in
// content_type by falling back to "application/octet-stream".
response_set_body_string :: proc(res: ^Response, body_str: string, content_type: string = "text/plain; charset=utf-8") {
	response_set_body(res, transmute([]u8)body_str, content_type)
}

response_set_json :: proc(res: ^Response, json_str: string) {
	res.body = transmute([]u8)json_str
	res.content_type = "application/json"
	if res.status == Status_Code(0) do res.status = .OK
}

response_set_html :: proc(res: ^Response, html_str: string) {
	res.body = transmute([]u8)html_str
	res.content_type = "text/html; charset=utf-8"
	if res.status == Status_Code(0) do res.status = .OK
}

Handler_Proc :: proc(req: ^Request, res: ^Response)

// Server performance statistics
Server_Stats :: struct {
	total_connections:  u64,
	active_connections: i64,
	total_requests:     u64,
	bytes_received:     u64,
	bytes_sent:         u64,
}

stats_inc_connection :: proc(s: ^Server_Stats) {
	sync.atomic_add(&s.total_connections, 1)
	sync.atomic_add(&s.active_connections, 1)
}

stats_dec_connection :: proc(s: ^Server_Stats) {
	sync.atomic_sub(&s.active_connections, 1)
}

stats_inc_request :: proc(s: ^Server_Stats) {
	sync.atomic_add(&s.total_requests, 1)
}

stats_add_bytes_recv :: proc(s: ^Server_Stats, count: int) {
	if count > 0 {
		sync.atomic_add(&s.bytes_received, u64(count))
	}
}

stats_add_bytes_sent :: proc(s: ^Server_Stats, count: int) {
	if count > 0 {
		sync.atomic_add(&s.bytes_sent, u64(count))
	}
}
