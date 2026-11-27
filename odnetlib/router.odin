package odnetlib

import "core:fmt"
import "core:path/filepath"
import "core:strings"

Segment_Kind :: enum u8 {
	Static,
	Param,    // {shortId} or :shortId
	Wildcard, // *
}

Route_Segment :: struct {
	kind: Segment_Kind,
	name: string,
}

MAX_SEGMENTS :: 16
MAX_ROUTES   :: 256

Route :: struct {
	method:       Method,
	pattern:      string,
	is_static:    bool,
	segments:     [MAX_SEGMENTS]Route_Segment,
	num_segments: int,
	handler:      Handler_Proc,
}

Router :: struct {
	routes:            [MAX_ROUTES]Route,
	num_routes:        int,
	not_found:         Handler_Proc,
	static_mounts:     [MAX_STATIC_MOUNTS]Static_Mount,
	num_static_mounts: int,
}

default_not_found :: proc(req: ^Request, res: ^Response) {
	res.status = .Not_Found
	response_set_body_string(res, "404 Not Found\n", "text/plain; charset=utf-8")
}

router_init :: proc(r: ^Router) {
	r.num_routes = 0
	r.num_static_mounts = 0
	r.not_found = default_not_found
}

// Stops any static mount watchers and frees router-owned static mount resources.
router_destroy :: proc(r: ^Router) {
	if r == nil do return
	for i in 0 ..< r.num_static_mounts {
		mount := &r.static_mounts[i]
		stop_static_mount_watcher(mount)
		if len(mount.route_prefix) > 0 {
			delete(mount.route_prefix)
		}
		if len(mount.fs_dir) > 0 {
			delete(mount.fs_dir)
		}
		mount^ = {}
	}
	r.num_static_mounts = 0
	r.num_routes = 0
}

// Parses route pattern segments at registration time (e.g. "/books/{shortId}/delete").
// Returns false if the pattern has empty param names, non-terminal wildcards, or exceeds MAX_SEGMENTS.
compile_segments :: proc(pattern: string, route: ^Route) -> bool {
	route.is_static = true
	route.num_segments = 0

	s := strings.trim(pattern, "/")
	if len(s) == 0 {
		return true
	}

	saw_wildcard := false
	start := 0
	for i := 0; i <= len(s); i += 1 {
		if i == len(s) || s[i] == '/' {
			part := s[start:i]
			start = i + 1

			if len(part) == 0 do continue
			if saw_wildcard do return false
			if route.num_segments >= MAX_SEGMENTS do return false

			seg := &route.segments[route.num_segments]
			if part[0] == '{' {
				if part[len(part)-1] != '}' do return false
				name := part[1 : len(part)-1]
				if len(name) == 0 || strings.contains_any(name, "{}") do return false
				seg.kind = .Param
				seg.name = name
				route.is_static = false
			} else if part[0] == ':' {
				name := part[1:]
				if len(name) == 0 || strings.contains_any(name, "{}") do return false
				seg.kind = .Param
				seg.name = name
				route.is_static = false
			} else if part == "*" {
				seg.kind = .Wildcard
				seg.name = "*"
				route.is_static = false
				saw_wildcard = true
			} else {
				if strings.contains_any(part, "{}") do return false
				seg.kind = .Static
				seg.name = part
			}
			route.num_segments += 1
		}
	}
	return true
}

// Checks whether route `a` (existing) conflicts with or shadows route `b` (candidate)
routes_conflict :: proc(a: ^Route, b: ^Route) -> bool {
	if a.method != b.method do return false

	// Static routes run in Tier 1 before dynamic routes in Tier 3, so they never conflict with each other
	if a.is_static != b.is_static do return false

	min_segs := min(a.num_segments, b.num_segments)
	for i in 0..<min_segs {
		seg_a := &a.segments[i]
		seg_b := &b.segments[i]

		if seg_a.kind == .Wildcard || seg_b.kind == .Wildcard {
			return true
		}

		if seg_a.kind == .Static && seg_b.kind == .Static {
			if seg_a.name != seg_b.name do return false
		}
		// Otherwise at least one segment is .Param (and both routes are dynamic in Tier 3),
		// so both can match the same path segment and we must keep checking.
	}
	return a.num_segments == b.num_segments
}

// Checks if a candidate route would collide with any already registered route.
// Returns the conflicting route pattern if a collision is found.
router_check_collision :: proc(r: ^Router, method: Method, pattern: string) -> (conflicting: string, has_conflict: bool) {
	temp_route: Route
	temp_route.method = method
	temp_route.pattern = pattern
	if !compile_segments(pattern, &temp_route) {
		return "", false
	}

	for i in 0..<r.num_routes {
		existing := &r.routes[i]
		if routes_conflict(existing, &temp_route) {
			return existing.pattern, true
		}
	}
	return "", false
}

router_add :: proc(r: ^Router, method: Method, pattern: string, handler: Handler_Proc) -> bool {
	if handler == nil {
		fmt.eprintln("[odnetlib] ERROR: Route handler cannot be nil for pattern:", pattern)
		return false
	}
	if r.num_routes >= MAX_ROUTES {
		fmt.eprintln("[odnetlib] ERROR: Maximum route limit reached:", MAX_ROUTES)
		return false
	}

	temp_route: Route
	temp_route.method = method
	temp_route.pattern = pattern
	temp_route.handler = handler
	if !compile_segments(pattern, &temp_route) {
		fmt.eprintln("[odnetlib] ERROR: Invalid route pattern:", pattern)
		return false
	}

	// Check for route collisions
	for i in 0..<r.num_routes {
		existing := &r.routes[i]
		if routes_conflict(existing, &temp_route) {
			fmt.eprintln("\n================================================================================")
			fmt.eprintln("[odnetlib] FATAL ROUTE COLLISION DETECTED AT STARTUP!")
			fmt.eprintf("  Attempted to register : %s %s\n", method_to_string(method), pattern)
			fmt.eprintf("  Collides with route   : %s %s\n", method_to_string(method), existing.pattern)
			fmt.eprintln("  Explanation           : Both routes share the exact same segment structure.")
			fmt.eprintln("================================================================================\n")
			panic("Route collision detected during registration")
		}
	}

	r.routes[r.num_routes] = temp_route
	r.num_routes += 1
	return true
}

// Static route segment matcher (normalizes leading, trailing, and empty slashes)
match_static_route :: proc(route: ^Route, path: string) -> bool {
	s := strings.trim(path, "/")
	if len(s) == 0 {
		return route.num_segments == 0
	}

	seg_idx := 0
	start := 0
	for i := 0; i <= len(s); i += 1 {
		if i == len(s) || s[i] == '/' {
			part := s[start:i]
			start = i + 1
			if len(part) == 0 do continue

			if seg_idx >= route.num_segments {
				return false
			}
			if part != route.segments[seg_idx].name {
				return false
			}
			seg_idx += 1
		}
	}

	return seg_idx == route.num_segments
}

// Dynamic route segment matcher
match_dynamic_route :: proc(route: ^Route, path: string, req: ^Request) -> bool {
	s := strings.trim(path, "/")

	seg_idx := 0
	start := 0
	num_saved_params := req.num_params

	for i := 0; i <= len(s); i += 1 {
		if i == len(s) || s[i] == '/' {
			part := s[start:i]
			seg_start := start
			start = i + 1
			if len(part) == 0 do continue

			if seg_idx >= route.num_segments {
				req.num_params = num_saved_params
				return false
			}

			seg := &route.segments[seg_idx]
			switch seg.kind {
			case .Static:
				if part != seg.name {
					req.num_params = num_saved_params
					return false
				}
			case .Param:
				// Parameter slice extracted directly from req.path
				if req.num_params < MAX_PARAMS {
					req.params[req.num_params] = Param{
						key   = seg.name,
						value = part,
					}
					req.num_params += 1
				}
			case .Wildcard:
				// Matches rest of path
				if req.num_params < MAX_PARAMS {
					req.params[req.num_params] = Param{
						key   = seg.name,
						value = s[seg_start:],
					}
					req.num_params += 1
				}
				return true
			}

			seg_idx += 1
		}
	}

	if seg_idx == route.num_segments {
		return true
	}

	req.num_params = num_saved_params
	return false
}

// Route dispatcher
router_dispatch :: proc(r: ^Router, req: ^Request, res: ^Response) {
	response_init(res)
	res.keep_alive = req.keep_alive
	method_matched := false

	// Static routes
	for i in 0..<r.num_routes {
		route := &r.routes[i]
		if route.is_static && match_static_route(route, req.path) {
			if route.method == req.method {
				route.handler(req, res)
				return
			}
			method_matched = true
		}
	}

	// Static file mounts
	for i in 0..<r.num_static_mounts {
		mount := &r.static_mounts[i]
		if req.method == .GET || req.method == .HEAD {
			if strings.has_prefix(req.path, mount.route_prefix) {
				if mount.route_prefix != "/" &&
				   len(req.path) > len(mount.route_prefix) &&
				   req.path[len(mount.route_prefix)] != '/' {
					continue
				}
				rel_path := req.path[len(mount.route_prefix):]
				clean_rel, ok := clean_relative_path(rel_path)
				if !ok {
					res.status = .Forbidden
					response_set_body_string(res, "403 Forbidden: Invalid Path\n", "text/plain; charset=utf-8")
					return
				}
				full_path, join_err := filepath.join({mount.fs_dir, clean_rel}, context.temp_allocator)
				if join_err != .None {
					res.status = .Internal_Server_Error
					response_set_body_string(res, "500 Internal Server Error\n", "text/plain; charset=utf-8")
					return
				}
				if serve_file(req, res, full_path, mount.options) {
					return
				}
			}
		}
	}

	// Dynamic routes
	for i in 0..<r.num_routes {
		route := &r.routes[i]
		if !route.is_static {
			req.num_params = 0
			if match_dynamic_route(route, req.path, req) {
				if route.method == req.method {
					route.handler(req, res)
					return
				}
				method_matched = true
			}
		}
	}

	if method_matched {
		res.status = .Method_Not_Allowed
		response_set_body_string(res, "405 Method Not Allowed\n", "text/plain; charset=utf-8")
	} else if r.not_found != nil {
		r.not_found(req, res)
	} else {
		default_not_found(req, res)
	}
}
