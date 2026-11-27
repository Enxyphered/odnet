package odnetlib

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

Static_Options :: struct {
	max_age_seconds: int,
	immutable:       bool,
	index_file:      string,
	in_memory:       bool, // When true, all files under this mount are loaded into memory and served without per-request disk stats
}

DEFAULT_STATIC_OPTIONS :: Static_Options{
	max_age_seconds = 3600,
	immutable       = false,
	index_file      = "index.html",
	in_memory       = false,
}

MAX_STATIC_MOUNTS :: 8
MAX_CACHED_FILES  :: 128

Static_Mount :: struct {
	route_prefix: string,
	fs_dir:       string,
	options:      Static_Options,
	watcher:      ^Static_Mount_Watcher,
}

Cached_File :: struct {
	path:          string,
	content:       []u8,
	content_type:  string,
	etag:          string,
	last_mod_str:  string,
	mod_time:      time.Time,
	size:          i64,
	cache_version: u64,
	valid:         bool,
	in_memory:     bool,
}

Static_Cache :: struct {
	files:          [MAX_CACHED_FILES]Cached_File,
	num_files:      int,
	next_evict_idx: int,
	version:        u64,
	rw_lock:        sync.RW_Mutex,
}

global_static_cache: Static_Cache

// Normalize static paths to consistent forward slashes with collapsed . and // segments
normalize_static_path :: proc(p: string, allocator := context.temp_allocator) -> string {
	if len(p) == 0 do return ""
	slash_path, _ := strings.replace_all(p, "\\", "/", context.temp_allocator)
	cleaned, _ := filepath.clean(slash_path, context.temp_allocator)
	res, replaced := strings.replace_all(cleaned, "\\", "/", allocator)
	if !replaced {
		return strings.clone(res, allocator)
	}
	return res
}

// Compare normalized cache keys (case-insensitive on Windows, case-sensitive elsewhere)
static_cache_paths_equal :: proc(a, b: string) -> bool {
	when ODIN_OS == .Windows {
		return strings.equal_fold(a, b)
	} else {
		return a == b
	}
}

// Strip optional RFC 9110 weak ETag prefix ("W/") and surrounding whitespace
strip_weak_etag :: proc(tag: string) -> string {
	t := strings.trim_space(tag)
	if strings.has_prefix(t, "W/") {
		t = t[2:]
	}
	return t
}

// Check whether an If-None-Match header value matches the entry's ETag (supports *, comma-separated lists, and W/"..." weak comparison)
if_none_match_matches :: proc(inm, etag: string) -> bool {
	inm_trimmed := strings.trim_space(inm)
	if inm_trimmed == "*" {
		return true
	}

	target := strip_weak_etag(etag)
	i := 0
	for i < len(inm_trimmed) {
		for i < len(inm_trimmed) && (inm_trimmed[i] == ' ' || inm_trimmed[i] == '\t' || inm_trimmed[i] == ',') {
			i += 1
		}
		if i >= len(inm_trimmed) do break

		start := i
		in_quotes := false
		for i < len(inm_trimmed) {
			c := inm_trimmed[i]
			if c == '"' {
				in_quotes = !in_quotes
			} else if c == ',' && !in_quotes {
				break
			}
			i += 1
		}

		token := strings.trim_space(inm_trimmed[start:i])
		if token == "*" || strip_weak_etag(token) == target {
			return true
		}
	}
	return false
}

// Clean and validate relative file path to prevent directory traversal attacks
clean_relative_path :: proc(rel: string) -> (string, bool) {
	s := rel
	for len(s) > 0 && (s[0] == '/' || s[0] == '\\') {
		s = s[1:]
	}

	// Reject Windows volume letters or root slashes
	if strings.contains(s, ":") {
		return "", false
	}
	// Reject null bytes
	if strings.contains_rune(s, 0) {
		return "", false
	}

	// Reject directory traversal per path segment (allows filenames like v1..2.css)
	start := 0
	for i := 0; i <= len(s); i += 1 {
		if i == len(s) || s[i] == '/' || s[i] == '\\' {
			if s[start:i] == ".." {
				return "", false
			}
			start = i + 1
		}
	}

	return s, true
}

// Find cache slot index by normalized path (caller must hold shared or write lock)
static_cache_find_slot :: proc(norm_target: string) -> int {
	for i in 0 ..< global_static_cache.num_files {
		if static_cache_paths_equal(global_static_cache.files[i].path, norm_target) {
			return i
		}
	}
	return -1
}

// Check whether a cached entry needs to be reloaded from disk
static_cache_entry_is_dirty :: proc(entry: ^Cached_File, fi: os.File_Info) -> bool {
	return !entry.valid ||
		entry.size != fi.size ||
		time.diff(entry.mod_time, fi.modification_time) != 0 ||
		entry.cache_version < global_static_cache.version
}

// Allocate or round-robin evict a non-in-memory cache slot (caller must hold write lock).
// Returns -1 if all slots are occupied by in_memory entries.
static_cache_alloc_slot :: proc() -> int {
	if global_static_cache.num_files < MAX_CACHED_FILES {
		idx := global_static_cache.num_files
		global_static_cache.num_files += 1
		return idx
	}
	for _ in 0 ..< MAX_CACHED_FILES {
		idx := global_static_cache.next_evict_idx
		global_static_cache.next_evict_idx = (global_static_cache.next_evict_idx + 1) % MAX_CACHED_FILES
		if !global_static_cache.files[idx].in_memory {
			return idx
		}
	}
	return -1
}

// Populate a cache slot with file contents and metadata (caller must hold write lock).
// Takes ownership of `data`.
static_cache_populate_entry :: proc(
	entry: ^Cached_File,
	norm_target: string,
	target_path: string,
	data: []u8,
	fi: os.File_Info,
	in_mem: bool,
) {
	content_type := mime_lookup(target_path)
	etag := fmt.aprintf("\"%x-%x\"", fi.size, time.to_unix_nanoseconds(fi.modification_time))

	date_buf: [32]u8
	last_mod := format_http_date_time(fi.modification_time, date_buf[:])
	last_mod_str := strings.clone(last_mod)

	if entry.content != nil do delete(entry.content)
	if len(entry.path) > 0 do delete(entry.path)
	if len(entry.etag) > 0 do delete(entry.etag)
	if len(entry.last_mod_str) > 0 do delete(entry.last_mod_str)

	entry.path = strings.clone(norm_target)
	entry.content = data
	entry.content_type = content_type
	entry.etag = etag
	entry.last_mod_str = last_mod_str
	entry.mod_time = fi.modification_time
	entry.size = fi.size
	entry.cache_version = global_static_cache.version
	entry.valid = true
	entry.in_memory = in_mem
}

// Internal helper to load/update a file into the static cache (caller must hold write lock)
static_cache_load_file_internal :: proc(file_path: string, in_mem: bool) -> bool {
	norm_target := normalize_static_path(file_path)

	fi, stat_err := os.stat(file_path, context.temp_allocator)
	if stat_err != nil || fi.type == .Directory {
		return false
	}

	data, read_err := os.read_entire_file(file_path, context.allocator)
	if read_err != nil {
		return false
	}

	cached_idx := static_cache_find_slot(norm_target)
	if cached_idx < 0 {
		cached_idx = static_cache_alloc_slot()
	}
	if cached_idx < 0 {
		delete(data)
		return false
	}

	static_cache_populate_entry(&global_static_cache.files[cached_idx], norm_target, file_path, data, fi, in_mem)
	return true
}

// Preload an individual file directly into in-memory cache
static_cache_preload_file :: proc(file_path: string) -> bool {
	sync.rw_mutex_lock(&global_static_cache.rw_lock)
	defer sync.rw_mutex_unlock(&global_static_cache.rw_lock)
	return static_cache_load_file_internal(file_path, true)
}

// Recursively preload all files within a directory into in-memory cache.
// Returns true if all discovered files were preloaded, false if the directory
// could not be walked or any file failed to load (e.g., cache capacity exceeded).
static_cache_preload_dir :: proc(fs_dir: string) -> bool {
	if !os.exists(fs_dir) || !os.is_dir(fs_dir) do return false

	w := os.walker_create(fs_dir)
	defer os.walker_destroy(&w)

	sync.rw_mutex_lock(&global_static_cache.rw_lock)
	defer sync.rw_mutex_unlock(&global_static_cache.rw_lock)

	all_loaded := true
	capacity_warned := false
	skipped_count := 0

	for info in os.walker_walk(&w) {
		if _, err := os.walker_error(&w); err != nil {
			all_loaded = false
			continue
		}
		if info.type == .Directory do continue

		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		if !static_cache_load_file_internal(info.fullpath, true) {
			all_loaded = false
			skipped_count += 1
			if global_static_cache.num_files >= MAX_CACHED_FILES && !capacity_warned {
				capacity_warned = true
				fmt.eprintln(
					"[odnetlib] WARNING: Static cache capacity reached (",
					MAX_CACHED_FILES,
					"files) while preloading",
					fs_dir,
					"- remaining new files will not be preloaded",
				)
			}
		}
	}

	if skipped_count > 0 && !capacity_warned {
		fmt.eprintln("[odnetlib] WARNING: Failed to preload", skipped_count, "file(s) from", fs_dir)
	}

	return all_loaded
}

// Populate response from a cached entry while caller holds global_static_cache.rw_lock
serve_cached_entry :: proc(req: ^Request, res: ^Response, entry: ^Cached_File, options: Static_Options) -> bool {
	etag := strings.clone(entry.etag, context.temp_allocator)
	last_mod_str := strings.clone(entry.last_mod_str, context.temp_allocator)

	response_add_header(res, "ETag", etag)
	response_add_header(res, "Last-Modified", last_mod_str)

	max_age := max(options.max_age_seconds, 0)
	cache_val: string
	if options.immutable {
		cache_val = fmt.tprintf("public, max-age=%d, immutable", max_age)
	} else {
		cache_val = fmt.tprintf("public, max-age=%d", max_age)
	}
	response_add_header(res, "Cache-Control", cache_val)

	// HTTP/1.1 Conditional Cache validation (304 Not Modified)
	// Per RFC 9110 §13.1.3, ignore If-Modified-Since when If-None-Match is present
	if inm, ok := get_header(req, "If-None-Match"); ok {
		if if_none_match_matches(inm, etag) {
			res.status = .Not_Modified
			res.content_type = entry.content_type
			res.body = nil
			return true
		}
	} else if ims, ok := get_header(req, "If-Modified-Since"); ok {
		if ims == last_mod_str {
			res.status = .Not_Modified
			res.content_type = entry.content_type
			res.body = nil
			return true
		}
	}

	if req.method == .HEAD {
		res.status = .OK
		res.content_type = entry.content_type
		res.body = nil
		response_add_header(res, "Content-Length", fmt.tprintf("%d", entry.size))
		return true
	}

	res.status = .OK
	body := slice.clone(entry.content, context.temp_allocator)
	response_set_body(res, body, entry.content_type)
	return true
}

// Serve a static file from memory cache or disk with full HTTP/1.1 cache headers
serve_file :: proc(req: ^Request, res: ^Response, file_path: string, options := DEFAULT_STATIC_OPTIONS) -> bool {
	// 1. FAST PATH: If in_memory is enabled, check in-memory cache with concurrent shared reader lock (zero disk I/O)
	if options.in_memory {
		norm_file := normalize_static_path(file_path)
		norm_index := ""
		if len(options.index_file) > 0 {
			if index_path, join_err := filepath.join({file_path, options.index_file}, context.temp_allocator); join_err == .None {
				norm_index = normalize_static_path(index_path)
			}
		}

		sync.rw_mutex_shared_lock(&global_static_cache.rw_lock)
		cached_idx := static_cache_find_slot(norm_file)
		if (cached_idx < 0 || !global_static_cache.files[cached_idx].valid) && len(norm_index) > 0 {
			cached_idx = static_cache_find_slot(norm_index)
		}
		if cached_idx >= 0 && global_static_cache.files[cached_idx].valid {
			ok := serve_cached_entry(req, res, &global_static_cache.files[cached_idx], options)
			sync.rw_mutex_shared_unlock(&global_static_cache.rw_lock)
			return ok
		}
		sync.rw_mutex_shared_unlock(&global_static_cache.rw_lock)
	}

	// 2. SLOW PATH: Cache miss or disk-verified mode (options.in_memory == false)
	target_path := file_path
	if os.is_dir(file_path) {
		if len(options.index_file) == 0 do return false
		index_path, join_err := filepath.join({file_path, options.index_file}, context.temp_allocator)
		if join_err != .None || !os.exists(index_path) || os.is_dir(index_path) do return false
		target_path = index_path
	}

	norm_target := normalize_static_path(target_path)
	fi, stat_err := os.stat(target_path, context.temp_allocator)
	if stat_err != nil || fi.type == .Directory {
		return false
	}

	// Check cache under shared reader lock first to avoid disk read and exclusive lock on cache hit
	sync.rw_mutex_shared_lock(&global_static_cache.rw_lock)
	if cached_idx := static_cache_find_slot(norm_target); cached_idx >= 0 {
		entry := &global_static_cache.files[cached_idx]
		if !static_cache_entry_is_dirty(entry, fi) {
			ok := serve_cached_entry(req, res, entry, options)
			sync.rw_mutex_shared_unlock(&global_static_cache.rw_lock)
			return ok
		}
	}
	sync.rw_mutex_shared_unlock(&global_static_cache.rw_lock)

	// Read file into memory outside any lock so disk I/O does not block concurrent readers/writers
	data, read_err := os.read_entire_file(target_path, context.allocator)
	if read_err != nil {
		return false
	}

	sync.rw_mutex_lock(&global_static_cache.rw_lock)
	defer sync.rw_mutex_unlock(&global_static_cache.rw_lock)

	// Re-check if another thread populated/updated this slot while we were reading from disk
	cached_idx := static_cache_find_slot(norm_target)
	if cached_idx >= 0 && !static_cache_entry_is_dirty(&global_static_cache.files[cached_idx], fi) {
		delete(data)
		return serve_cached_entry(req, res, &global_static_cache.files[cached_idx], options)
	}

	if cached_idx < 0 {
		cached_idx = static_cache_alloc_slot()
	}

	if cached_idx < 0 {
		// All cache slots are pinned as in_memory; serve uncached without evicting preloaded entries
		defer delete(data)
		date_buf: [32]u8
		tmp_entry := Cached_File{
			content      = data,
			content_type = mime_lookup(target_path),
			etag         = fmt.tprintf("\"%x-%x\"", fi.size, time.to_unix_nanoseconds(fi.modification_time)),
			last_mod_str = format_http_date_time(fi.modification_time, date_buf[:]),
			size         = fi.size,
		}
		return serve_cached_entry(req, res, &tmp_entry, options)
	}

	static_cache_populate_entry(&global_static_cache.files[cached_idx], norm_target, target_path, data, fi, options.in_memory)
	return serve_cached_entry(req, res, &global_static_cache.files[cached_idx], options)
}

// Register a static mount on Router
router_add_static_mount :: proc(r: ^Router, route_prefix: string, fs_dir: string, options := DEFAULT_STATIC_OPTIONS) -> bool {
	if r.num_static_mounts >= MAX_STATIC_MOUNTS {
		fmt.eprintln("[odnetlib] ERROR: Maximum static mount limit reached:", MAX_STATIC_MOUNTS)
		return false
	}

	clean_prefix := route_prefix
	if len(clean_prefix) > 1 && strings.has_suffix(clean_prefix, "/") {
		clean_prefix = clean_prefix[:len(clean_prefix) - 1]
	}

	mount := Static_Mount{
		route_prefix = strings.clone(clean_prefix),
		fs_dir       = strings.clone(fs_dir),
		options      = options,
	}

	r.static_mounts[r.num_static_mounts] = mount
	r.num_static_mounts += 1

	// If in_memory caching is enabled, preload all files under this directory into RAM
	if options.in_memory {
		static_cache_preload_dir(mount.fs_dir)
	}

	// Spawn OS file watcher for real-time change detection
	start_static_mount_watcher(&r.static_mounts[r.num_static_mounts - 1])

	return true
}

// Register a static directory on Server (e.g. s, "/static", "odnetdemo/static")
server_static :: proc(s: ^Server, route_prefix: string, fs_dir: string, options := DEFAULT_STATIC_OPTIONS) -> bool {
	return router_add_static_mount(&s.router, route_prefix, fs_dir, options)
}

// Clear all cached files and reset the static cache (useful for clean teardown and unit tests)
reset_static_cache :: proc() {
	sync.rw_mutex_lock(&global_static_cache.rw_lock)
	defer sync.rw_mutex_unlock(&global_static_cache.rw_lock)
	for i in 0 ..< global_static_cache.num_files {
		entry := &global_static_cache.files[i]
		if entry.content != nil do delete(entry.content)
		if len(entry.path) > 0 do delete(entry.path)
		if len(entry.etag) > 0 do delete(entry.etag)
		if len(entry.last_mod_str) > 0 do delete(entry.last_mod_str)
		entry^ = {}
	}
	global_static_cache.num_files = 0
	global_static_cache.next_evict_idx = 0
	global_static_cache.version = 0
}
