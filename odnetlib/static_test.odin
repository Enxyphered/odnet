package odnetlib

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

@(private="file")
test_static_cache_mutex: sync.Mutex

@(test)
test_mime_lookup :: proc(t: ^testing.T) {
	testing.expect_value(t, mime_lookup("styles.css"), "text/css; charset=utf-8")
	testing.expect_value(t, mime_lookup("index.html"), "text/html; charset=utf-8")
	testing.expect_value(t, mime_lookup("app.js"), "text/javascript; charset=utf-8")
	testing.expect_value(t, mime_lookup("logo.svg"), "image/svg+xml")
	testing.expect_value(t, mime_lookup("image.png"), "image/png")
	testing.expect_value(t, mime_lookup("font.woff2"), "font/woff2")
	testing.expect_value(t, mime_lookup("data.json"), "application/json")
	testing.expect_value(t, mime_lookup("unknown.xyz123"), "application/octet-stream")
}

@(test)
test_clean_relative_path_security :: proc(t: ^testing.T) {
	clean, ok := clean_relative_path("css/Styles.css")
	testing.expect(t, ok, "Expected clean path to be valid")
	testing.expect_value(t, clean, "css/Styles.css")

	_, ok_traversal := clean_relative_path("../../windows/system32/cmd.exe")
	testing.expect(t, !ok_traversal, "Expected directory traversal with .. to be rejected")

	_, ok_drive := clean_relative_path("C:/secret.txt")
	testing.expect(t, !ok_drive, "Expected drive letter to be rejected")

	_, ok_backslash_traversal := clean_relative_path("..\\..\\windows\\system32\\cmd.exe")
	testing.expect(t, !ok_backslash_traversal, "Expected backslash directory traversal to be rejected")

	_, ok_null := clean_relative_path("css/styles.css\x00.png")
	testing.expect(t, !ok_null, "Expected null byte in path to be rejected")

	clean_leading, ok_leading := clean_relative_path("/\\css/app.css")
	testing.expect(t, ok_leading, "Expected leading slashes to be stripped cleanly")
	testing.expect_value(t, clean_leading, "css/app.css")

	_, ok_mid_traversal := clean_relative_path("css/../../secret.txt")
	testing.expect(t, !ok_mid_traversal, "Expected mid-path .. traversal to be rejected")

	_, ok_trailing_traversal := clean_relative_path("css/..")
	testing.expect(t, !ok_trailing_traversal, "Expected trailing .. traversal to be rejected")

	_, ok_exact_dotdot := clean_relative_path("..")
	testing.expect(t, !ok_exact_dotdot, "Expected exact .. to be rejected")

	clean_double_dot, ok_double_dot := clean_relative_path("v1..2.css")
	testing.expect(t, ok_double_dot, "Expected filename containing .. to be valid")
	testing.expect_value(t, clean_double_dot, "v1..2.css")

	clean_dot, ok_dot := clean_relative_path(".")
	testing.expect(t, ok_dot, "Expected single dot path to be valid")
	testing.expect_value(t, clean_dot, ".")

	clean_empty, ok_empty := clean_relative_path("")
	testing.expect(t, ok_empty, "Expected empty path to be valid")
	testing.expect_value(t, clean_empty, "")

	clean_slashes, ok_slashes := clean_relative_path("/\\//")
	testing.expect(t, ok_slashes, "Expected slash-only path to normalize to empty")
	testing.expect_value(t, clean_slashes, "")

	_, ok_colon := clean_relative_path("foo:bar.txt")
	testing.expect(t, !ok_colon, "Expected colon in path to be rejected")
}

@(test)
test_serve_file_caching_and_304 :: proc(t: ^testing.T) {
	sync.guard(&test_static_cache_mutex)
	defer free_all(context.temp_allocator)
	defer reset_static_cache()
	test_file := "test_static_caching_304.txt"
	write_err := os.write_entire_file(test_file, transmute([]u8)string("initial content"))
	testing.expect(t, write_err == nil, "write_entire_file should succeed")
	if write_err != nil do return
	defer {
		rm_err := os.remove(test_file)
		testing.expect(t, rm_err == nil, "cleanup should remove test file")
	}

	// 1. Initial request -> 200 OK with ETag, Last-Modified, Cache-Control
	req := Request{method = .GET, path = "/test_static_caching_304.txt"}
	res: Response
	ok := serve_file(&req, &res, test_file)
	testing.expect(t, ok, "serve_file should succeed")
	testing.expect_value(t, res.status, Status_Code.OK)
	testing.expect_value(t, res.content_type, "text/plain; charset=utf-8")
	testing.expect_value(t, string(res.body), "initial content")

	etag, has_etag := "", false
	last_mod, has_last_mod := "", false
	cache_ctrl, has_cache_ctrl := "", false

	for i in 0 ..< res.num_headers {
		h := res.headers[i]
		if h.name == "ETag" { etag = h.value; has_etag = true }
		if h.name == "Last-Modified" { last_mod = h.value; has_last_mod = true }
		if h.name == "Cache-Control" { cache_ctrl = h.value; has_cache_ctrl = true }
	}

	testing.expect(t, has_etag, "Expected ETag header")
	testing.expect(t, has_last_mod, "Expected Last-Modified header")
	testing.expect(t, has_cache_ctrl, "Expected Cache-Control header")
	testing.expect_value(t, cache_ctrl, "public, max-age=3600")

	// 2. Conditional request with matching If-None-Match -> 304 Not Modified
	req_cached := Request{method = .GET, path = "/test_static_caching_304.txt"}
	req_cached.headers[0] = Header{name = "If-None-Match", value = etag}
	req_cached.num_headers = 1
	res_cached: Response

	ok_cached := serve_file(&req_cached, &res_cached, test_file)
	testing.expect(t, ok_cached, "serve_file should succeed for 304")
	testing.expect_value(t, res_cached.status, Status_Code.Not_Modified)
	testing.expect(t, res_cached.body == nil, "304 body should be empty")

	// 2b. Conditional request with If-None-Match: "*" -> 304 Not Modified
	req_wildcard := Request{method = .GET, path = "/test_static_caching_304.txt"}
	req_wildcard.headers[0] = Header{name = "If-None-Match", value = "*"}
	req_wildcard.num_headers = 1
	res_wildcard: Response

	ok_wildcard := serve_file(&req_wildcard, &res_wildcard, test_file)
	testing.expect(t, ok_wildcard, "serve_file should succeed for If-None-Match: *")
	testing.expect_value(t, res_wildcard.status, Status_Code.Not_Modified)
	testing.expect(t, res_wildcard.body == nil, "304 body should be empty for wildcard")

	// 3. Conditional request with matching If-Modified-Since -> 304 Not Modified
	req_ims := Request{method = .GET, path = "/test_static_caching_304.txt"}
	req_ims.headers[0] = Header{name = "If-Modified-Since", value = last_mod}
	req_ims.num_headers = 1
	res_ims: Response

	ok_ims := serve_file(&req_ims, &res_ims, test_file)
	testing.expect(t, ok_ims, "serve_file should succeed for 304 on IMS")
	testing.expect_value(t, res_ims.status, Status_Code.Not_Modified)

	// 4. File updated on disk -> server detects change and serves new 200 OK
	update_err := os.write_entire_file(test_file, transmute([]u8)string("updated content v2"))
	testing.expect(t, update_err == nil, "updated write_entire_file should succeed")
	if update_err != nil do return

	req_after_update := Request{method = .GET, path = "/test_static_caching_304.txt"}
	req_after_update.headers[0] = Header{name = "If-None-Match", value = etag} // sends OLD etag
	req_after_update.num_headers = 1
	res_after_update: Response

	ok_after := serve_file(&req_after_update, &res_after_update, test_file)
	testing.expect(t, ok_after, "serve_file should succeed after update")
	testing.expect_value(t, res_after_update.status, Status_Code.OK)
	testing.expect_value(t, string(res_after_update.body), "updated content v2")

	new_etag, has_new_etag := "", false
	for i in 0 ..< res_after_update.num_headers {
		if res_after_update.headers[i].name == "ETag" {
			new_etag = res_after_update.headers[i].value
			has_new_etag = true
			break
		}
	}
	testing.expect(t, has_new_etag, "Expected ETag header after update")
	testing.expect(t, new_etag != etag, "Expected rotated ETag after file update")
}

@(test)
test_in_memory_static_caching :: proc(t: ^testing.T) {
	sync.guard(&test_static_cache_mutex)
	defer free_all(context.temp_allocator)
	defer reset_static_cache()
	test_file := "test_static_memory_cached.css"
	write_err := os.write_entire_file(test_file, transmute([]u8)string(".btn { color: red; }"))
	testing.expect(t, write_err == nil, "write_entire_file should succeed")
	if write_err != nil do return
	defer { _ = os.remove(test_file) }

	opts := DEFAULT_STATIC_OPTIONS
	opts.in_memory = true

	// Preload into memory cache
	ok_preload := static_cache_preload_file(test_file)
	testing.expect(t, ok_preload, "static_cache_preload_file should succeed")

	// Even if file is deleted from disk, in_memory mode serves directly from RAM!
	rm_err := os.remove(test_file)
	testing.expect(t, rm_err == nil, "os.remove should succeed")

	req := Request{method = .GET, path = "/test_static_memory_cached.css"}
	res: Response
	ok_serve := serve_file(&req, &res, test_file, opts)
	testing.expect(t, ok_serve, "serve_file should succeed from in-memory cache even without file on disk")
	testing.expect_value(t, res.status, Status_Code.OK)
	testing.expect_value(t, string(res.body), ".btn { color: red; }")
	testing.expect_value(t, res.content_type, "text/css; charset=utf-8")

	// Extract ETag and verify in_memory 304 Not Modified
	etag := ""
	for i in 0 ..< res.num_headers {
		if res.headers[i].name == "ETag" {
			etag = res.headers[i].value
			break
		}
	}
	testing.expect(t, len(etag) > 0, "Expected ETag header from in-memory response")

	req_304 := Request{method = .GET, path = "/test_static_memory_cached.css"}
	req_304.headers[0] = Header{name = "If-None-Match", value = etag}
	req_304.num_headers = 1
	res_304: Response
	ok_304 := serve_file(&req_304, &res_304, test_file, opts)
	testing.expect(t, ok_304, "serve_file in_memory should succeed for 304")
	testing.expect_value(t, res_304.status, Status_Code.Not_Modified)
	testing.expect(t, res_304.body == nil, "in_memory 304 body should be nil")
}

@(test)
test_serve_file_head_and_missing :: proc(t: ^testing.T) {
	sync.guard(&test_static_cache_mutex)
	defer free_all(context.temp_allocator)
	defer reset_static_cache()

	// Missing file returns false
	req_missing := Request{method = .GET, path = "/nonexistent_static_file_xyz.txt"}
	res_missing: Response
	ok_missing := serve_file(&req_missing, &res_missing, "nonexistent_static_file_xyz.txt")
	testing.expect(t, !ok_missing, "serve_file should return false for missing file")

	// HEAD request returns 200 OK with nil body and proper content_type/cache headers
	test_file := "test_static_head.txt"
	write_err := os.write_entire_file(test_file, transmute([]u8)string("head payload"))
	testing.expect(t, write_err == nil, "write_entire_file should succeed")
	if write_err != nil do return
	defer {
		rm_err := os.remove(test_file)
		testing.expect(t, rm_err == nil, "cleanup should remove head test file")
	}

	req_head := Request{method = .HEAD, path = "/test_static_head.txt"}
	res_head: Response
	ok_head := serve_file(&req_head, &res_head, test_file)
	testing.expect(t, ok_head, "serve_file should succeed for HEAD")
	testing.expect_value(t, res_head.status, Status_Code.OK)
	testing.expect(t, res_head.body == nil, "HEAD response body should be nil")
	testing.expect_value(t, res_head.content_type, "text/plain; charset=utf-8")

	has_etag := false
	content_length, has_content_length := "", false
	for i in 0 ..< res_head.num_headers {
		h := res_head.headers[i]
		if h.name == "ETag" {
			has_etag = true
		}
		if h.name == "Content-Length" {
			content_length = h.value
			has_content_length = true
		}
	}
	testing.expect(t, has_etag, "HEAD response should include ETag header")
	testing.expect(t, has_content_length, "HEAD response should include Content-Length header")
	testing.expect_value(t, content_length, "12")
}

@(test)
test_serve_file_directory_index :: proc(t: ^testing.T) {
	sync.guard(&test_static_cache_mutex)
	defer free_all(context.temp_allocator)
	defer reset_static_cache()

	test_dir := "test_static_index_dir"
	index_file := "test_static_index_dir/index.html"

	mk_err := os.make_directory(test_dir)
	testing.expect(t, mk_err == nil, "make_directory should succeed")
	if mk_err != nil do return
	defer {
		_ = os.remove(index_file)
		rm_dir_err := os.remove(test_dir)
		testing.expect(t, rm_dir_err == nil, "cleanup should remove test directory")
	}

	write_err := os.write_entire_file(index_file, transmute([]u8)string("<h1>Index</h1>"))
	testing.expect(t, write_err == nil, "write_entire_file for index.html should succeed")
	if write_err != nil do return

	// 1. Default index_file ("index.html") resolves directory to index.html
	req := Request{method = .GET, path = "/"}
	res: Response
	ok := serve_file(&req, &res, test_dir)
	testing.expect(t, ok, "serve_file should resolve directory index.html")
	testing.expect_value(t, res.status, Status_Code.OK)
	testing.expect_value(t, string(res.body), "<h1>Index</h1>")
	testing.expect_value(t, res.content_type, "text/html; charset=utf-8")

	// 2. Empty index_file disables directory resolution
	opts_no_index := DEFAULT_STATIC_OPTIONS
	opts_no_index.index_file = ""
	res_no_index: Response
	ok_no_index := serve_file(&req, &res_no_index, test_dir, opts_no_index)
	testing.expect(t, !ok_no_index, "serve_file should return false when index_file is empty")

	// 3. Missing custom index_file returns false
	opts_missing_index := DEFAULT_STATIC_OPTIONS
	opts_missing_index.index_file = "missing.html"
	res_missing_index: Response
	ok_missing_index := serve_file(&req, &res_missing_index, test_dir, opts_missing_index)
	testing.expect(t, !ok_missing_index, "serve_file should return false when custom index_file does not exist")
}

@(test)
test_static_cache_in_memory_eviction_protection :: proc(t: ^testing.T) {
	sync.guard(&test_static_cache_mutex)
	defer free_all(context.temp_allocator)
	defer reset_static_cache()

	// Fill MAX_CACHED_FILES - 1 slots with in_memory = true and 1 slot with in_memory = false
	setup_ok := (proc(t: ^testing.T) -> bool {
		sync.rw_mutex_lock(&global_static_cache.rw_lock)
		defer sync.rw_mutex_unlock(&global_static_cache.rw_lock)

		for i in 0 ..< MAX_CACHED_FILES - 1 {
			idx := static_cache_alloc_slot()
			testing.expect_value(t, idx, i)
			if idx < 0 do return false
			global_static_cache.files[idx] = Cached_File{
				path      = fmt.aprintf("in_mem_%d.txt", i),
				in_memory = true,
				valid     = true,
			}
		}
		evictable_idx := static_cache_alloc_slot()
		testing.expect_value(t, evictable_idx, MAX_CACHED_FILES - 1)
		if evictable_idx < 0 do return false
		global_static_cache.files[evictable_idx] = Cached_File{
			path      = strings.clone("evictable.txt"),
			in_memory = false,
			valid     = true,
		}

		// Subsequent allocations must skip all in_memory slots and only return evictable_idx
		for _ in 0 ..< 5 {
			got := static_cache_alloc_slot()
			testing.expect_value(t, got, evictable_idx)
		}

		// Mark the last slot as in_memory too -> alloc must return -1
		global_static_cache.files[evictable_idx].in_memory = true
		testing.expect_value(t, static_cache_alloc_slot(), -1)
		return true
	})(t)
	if !setup_ok do return

	// serve_file must fall back to uncached serving without evicting any in_memory slot
	test_file := "test_static_uncached_fallback.txt"
	write_err := os.write_entire_file(test_file, transmute([]u8)string("uncached fallback"))
	testing.expect(t, write_err == nil, "write_entire_file should succeed")
	if write_err != nil do return
	defer { _ = os.remove(test_file) }

	req := Request{method = .GET, path = "/test_static_uncached_fallback.txt"}
	res: Response
	ok := serve_file(&req, &res, test_file)
	testing.expect(t, ok, "serve_file should succeed via uncached fallback when all slots are in_memory")
	testing.expect_value(t, res.status, Status_Code.OK)
	testing.expect_value(t, string(res.body), "uncached fallback")

	// Verify all MAX_CACHED_FILES slots are still in_memory
	sync.rw_mutex_shared_lock(&global_static_cache.rw_lock)
	for i in 0 ..< MAX_CACHED_FILES {
		testing.expect(t, global_static_cache.files[i].in_memory, "in_memory slot must not be evicted")
	}
	sync.rw_mutex_shared_unlock(&global_static_cache.rw_lock)
}

@(test)
test_static_cache_preload_dir_preserves_temp_allocator :: proc(t: ^testing.T) {
	sync.guard(&test_static_cache_mutex)
	defer reset_static_cache()

	test_dir := "test_preload_temp_guard_dir"
	test_file := "test_preload_temp_guard_dir/sample.txt"
	mk_err := os.make_directory(test_dir)
	testing.expect(t, mk_err == nil, "make_directory should succeed")
	if mk_err != nil do return
	defer {
		_ = os.remove(test_file)
		_ = os.remove(test_dir)
	}

	write_err := os.write_entire_file(test_file, transmute([]u8)string("preload data"))
	testing.expect(t, write_err == nil, "write_entire_file should succeed")
	if write_err != nil do return

	caller_temp := fmt.tprintf("caller-temp-%d", 42)
	static_cache_preload_dir(test_dir)

	// Allocate another temp string; if free_all had run, caller_temp's backing memory would be overwritten
	_ = fmt.tprintf("overwrite-check-%d", 999999)
	testing.expect_value(t, caller_temp, "caller-temp-42")
}

@(test)
test_static_cache_preload_dir_capacity_truncation :: proc(t: ^testing.T) {
	sync.guard(&test_static_cache_mutex)
	defer free_all(context.temp_allocator)
	defer reset_static_cache()

	testing.expect(t, !static_cache_preload_dir("non_existent_preload_dir_xyz"), "preload should return false for missing directory")

	test_dir := "test_preload_capacity_dir"
	mk_err := os.make_directory(test_dir)
	testing.expect(t, mk_err == nil, "make_directory should succeed")
	if mk_err != nil do return

	file_paths := [3]string{
		"test_preload_capacity_dir/a.txt",
		"test_preload_capacity_dir/b.txt",
		"test_preload_capacity_dir/c.txt",
	}
	defer {
		for p in file_paths {
			_ = os.remove(p)
		}
		_ = os.remove(test_dir)
	}

	for p in file_paths {
		write_err := os.write_entire_file(p, transmute([]u8)string("data"))
		testing.expect(t, write_err == nil, "write_entire_file should succeed")
		if write_err != nil do return
	}

	// Happy path: all 3 files fit in empty cache
	testing.expect(t, static_cache_preload_dir(test_dir), "preload should return true when all files fit")
	testing.expect_value(t, global_static_cache.num_files, 3)

	// Reset and fill MAX_CACHED_FILES - 2 slots with in_memory entries so only 2 slots remain
	reset_static_cache()
	sync.rw_mutex_lock(&global_static_cache.rw_lock)
	for i in 0 ..< MAX_CACHED_FILES - 2 {
		idx := static_cache_alloc_slot()
		testing.expect_value(t, idx, i)
		global_static_cache.files[idx] = Cached_File{
			path      = fmt.aprintf("preexisting_%d.txt", i),
			in_memory = true,
			valid     = true,
		}
	}
	sync.rw_mutex_unlock(&global_static_cache.rw_lock)

	// Preloading 3 files with only 2 slots free must return false and fill up to MAX_CACHED_FILES
	testing.expect(t, !static_cache_preload_dir(test_dir), "preload should return false when cache capacity is exceeded")
	testing.expect_value(t, global_static_cache.num_files, MAX_CACHED_FILES)
}

@(test)
test_normalize_static_path :: proc(t: ^testing.T) {
	testing.expect_value(t, normalize_static_path(".\\css//./app.css"), "css/app.css")
	testing.expect_value(t, normalize_static_path("static//css/./styles.css"), "static/css/styles.css")
	testing.expect_value(t, normalize_static_path("./index.html"), "index.html")
	testing.expect_value(t, normalize_static_path("."), ".")
	testing.expect_value(t, normalize_static_path(""), "")
}

@(test)
test_if_none_match_lists_and_weak_etags :: proc(t: ^testing.T) {
	sync.guard(&test_static_cache_mutex)
	defer reset_static_cache()
	test_file := "test_static_inm_list.txt"
	write_err := os.write_entire_file(test_file, transmute([]u8)string("inm list content"))
	testing.expect(t, write_err == nil, "write_entire_file should succeed")
	if write_err != nil do return
	defer { _ = os.remove(test_file) }

	req := Request{method = .GET, path = "/test_static_inm_list.txt"}
	res: Response
	testing.expect(t, serve_file(&req, &res, test_file), "initial serve_file should succeed")

	etag := ""
	for i in 0 ..< res.num_headers {
		if res.headers[i].name == "ETag" {
			etag = res.headers[i].value
			break
		}
	}
	testing.expect(t, len(etag) > 0, "Expected ETag header")

	// Weak ETag match: W/"..."
	weak_hdr := string(append_bytes_temp("W/", etag))
	req_weak := Request{method = .GET, path = "/test_static_inm_list.txt"}
	req_weak.headers[0] = Header{name = "If-None-Match", value = weak_hdr}
	req_weak.num_headers = 1
	res_weak: Response
	testing.expect(t, serve_file(&req_weak, &res_weak, test_file), "serve_file should succeed for weak ETag")
	testing.expect_value(t, res_weak.status, Status_Code.Not_Modified)

	// Comma-separated list with weak ETag
	list_hdr := string(append_bytes_temp("\"other-etag\", ", weak_hdr, ", \"another\""))
	req_list := Request{method = .GET, path = "/test_static_inm_list.txt"}
	req_list.headers[0] = Header{name = "If-None-Match", value = list_hdr}
	req_list.num_headers = 1
	res_list: Response
	testing.expect(t, serve_file(&req_list, &res_list, test_file), "serve_file should succeed for ETag list")
	testing.expect_value(t, res_list.status, Status_Code.Not_Modified)

	// Non-matching list returns 200 OK
	req_miss := Request{method = .GET, path = "/test_static_inm_list.txt"}
	req_miss.headers[0] = Header{name = "If-None-Match", value = "\"nope\", W/\"also-nope\""}
	req_miss.num_headers = 1
	res_miss: Response
	testing.expect(t, serve_file(&req_miss, &res_miss, test_file), "serve_file should succeed on non-matching ETag list")
	testing.expect_value(t, res_miss.status, Status_Code.OK)
}

append_bytes_temp :: proc(parts: ..string) -> []u8 {
	total := 0
	for p in parts do total += len(p)
	buf := make([]u8, total, context.temp_allocator)
	offset := 0
	for p in parts {
		copy(buf[offset:], p)
		offset += len(p)
	}
	return buf
}

@(test)
test_windows_case_insensitive_cache_and_mount_matching :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows {
		sync.guard(&test_static_cache_mutex)
		defer reset_static_cache()

		// Mount matching edge cases: ".", non-ASCII, and prefix boundaries
		testing.expect(t, static_path_matches_mount("css/app.css", "."), "dot mount should match relative paths")
		testing.expect(t, static_path_matches_mount("Static/css/app.css", "static"), "case-insensitive mount match")
		testing.expect(t, !static_path_matches_mount("static_other/app.css", "static"), "must not match partial segment")
		testing.expect(t, static_path_matches_mount("ü/app.css", "Ü"), "non-ASCII case-insensitive mount match")
		testing.expect(t, !static_path_matches_mount("stätic/app.css", "static"), "non-ASCII non-matching segment must not slice mid-rune")
		testing.expect(t, static_path_matches_mount("a/b/c.txt", "A/B"), "multi-segment mount match")

		// Case-insensitive cache key lookup on Windows
		test_file := "test_Case_Cache.txt"
		write_err := os.write_entire_file(test_file, transmute([]u8)string("case cache"))
		testing.expect(t, write_err == nil, "write_entire_file should succeed")
		if write_err != nil do return
		defer { _ = os.remove(test_file) }

		opts := DEFAULT_STATIC_OPTIONS
		opts.in_memory = true
		testing.expect(t, static_cache_preload_file(test_file), "preload should succeed")
		_ = os.remove(test_file)

		req := Request{method = .GET, path = "/TEST_CASE_CACHE.TXT"}
		res: Response
		testing.expect(t, serve_file(&req, &res, "TEST_CASE_CACHE.TXT", opts), "in_memory serve_file should match case-insensitively on Windows")
		testing.expect_value(t, res.status, Status_Code.OK)
		testing.expect_value(t, string(res.body), "case cache")
	}
}

@(test)
test_serve_file_non_matching_if_none_match :: proc(t: ^testing.T) {
	sync.guard(&test_static_cache_mutex)
	defer free_all(context.temp_allocator)
	defer reset_static_cache()

	test_file := "test_static_inm_mismatch.txt"
	write_err := os.write_entire_file(test_file, transmute([]u8)string("fresh body"))
	testing.expect(t, write_err == nil, "write_entire_file should succeed")
	if write_err != nil do return
	defer {
		rm_err := os.remove(test_file)
		testing.expect(t, rm_err == nil, "cleanup should remove test file")
	}

	req := Request{method = .GET, path = "/test_static_inm_mismatch.txt"}
	req.headers[0] = Header{name = "If-None-Match", value = "\"non-matching-etag\""}
	req.num_headers = 1
	res: Response

	ok := serve_file(&req, &res, test_file)
	testing.expect(t, ok, "serve_file should succeed on non-matching If-None-Match")
	testing.expect_value(t, res.status, Status_Code.OK)
	testing.expect_value(t, string(res.body), "fresh body")
}

@(test)
test_serve_file_immutable_cache_control :: proc(t: ^testing.T) {
	sync.guard(&test_static_cache_mutex)
	defer free_all(context.temp_allocator)
	defer reset_static_cache()

	test_file := "test_static_immutable.css"
	write_err := os.write_entire_file(test_file, transmute([]u8)string("body { margin: 0; }"))
	testing.expect(t, write_err == nil, "write_entire_file should succeed")
	if write_err != nil do return
	defer {
		rm_err := os.remove(test_file)
		testing.expect(t, rm_err == nil, "cleanup should remove test file")
	}

	opts := DEFAULT_STATIC_OPTIONS
	opts.immutable = true

	req := Request{method = .GET, path = "/test_static_immutable.css"}
	res: Response
	ok := serve_file(&req, &res, test_file, opts)
	testing.expect(t, ok, "serve_file should succeed with immutable option")
	testing.expect_value(t, res.status, Status_Code.OK)

	cache_ctrl, has_cache_ctrl := "", false
	for i in 0 ..< res.num_headers {
		if res.headers[i].name == "Cache-Control" {
			cache_ctrl = res.headers[i].value
			has_cache_ctrl = true
			break
		}
	}
	testing.expect(t, has_cache_ctrl, "Expected Cache-Control header")
	testing.expect_value(t, cache_ctrl, "public, max-age=3600, immutable")
}

@(test)
test_static_mount_watcher_lifecycle :: proc(t: ^testing.T) {
	sync.guard(&test_static_cache_mutex)
	defer free_all(context.temp_allocator)
	defer reset_static_cache()

	// Nil and idempotent guards
	router_destroy(nil)
	server_destroy(nil)
	stop_static_mount_watcher(nil)

	test_dir := "test_static_watcher_lifecycle_dir"
	test_file := "test_static_watcher_lifecycle_dir/app.txt"
	mk_err := os.make_directory(test_dir)
	testing.expect(t, mk_err == nil, "make_directory should succeed")
	if mk_err != nil do return
	defer {
		_ = os.remove(test_file)
		_ = os.remove(test_dir)
	}

	write_err := os.write_entire_file(test_file, transmute([]u8)string("watcher lifecycle"))
	testing.expect(t, write_err == nil, "write_entire_file should succeed")
	if write_err != nil do return

	r: Router
	router_init(&r)
	ok := router_add_static_mount(&r, "/static/", test_dir)
	testing.expect(t, ok, "router_add_static_mount should succeed")
	testing.expect_value(t, r.num_static_mounts, 1)
	when ODIN_OS == .Windows {
		testing.expect(t, r.static_mounts[0].watcher != nil, "Expected Windows watcher to be created")
	}

	router_destroy(&r)
	testing.expect_value(t, r.num_static_mounts, 0)
	testing.expect(t, r.static_mounts[0].watcher == nil, "Expected watcher to be cleared after destroy")
	// Second destroy must be a safe no-op
	router_destroy(&r)

	// Server lifecycle with non-existent mount directory (worker exits early) + valid mount
	s: Server
	server_init(&s)
	testing.expect(t, server_static(&s, "/missing", "nonexistent_watcher_dir_xyz"), "server_static should register mount")
	testing.expect(t, server_static(&s, "/assets", test_dir), "server_static should register valid mount")
	server_destroy(&s)
	testing.expect_value(t, s.router.num_static_mounts, 0)
	server_destroy(&s)
}

@(test)
test_in_memory_directory_index_after_disk_removal :: proc(t: ^testing.T) {
	sync.guard(&test_static_cache_mutex)
	defer free_all(context.temp_allocator)
	defer reset_static_cache()

	test_dir := "test_in_mem_index_dir"
	index_file := "test_in_mem_index_dir/index.html"

	mk_err := os.make_directory(test_dir)
	testing.expect(t, mk_err == nil, "make_directory should succeed")
	if mk_err != nil do return
	defer {
		_ = os.remove(index_file)
		_ = os.remove(test_dir)
	}

	write_err := os.write_entire_file(index_file, transmute([]u8)string("<h1>In-Memory Index</h1>"))
	testing.expect(t, write_err == nil, "write_entire_file for index.html should succeed")
	if write_err != nil do return

	ok_preload := static_cache_preload_file(index_file)
	testing.expect(t, ok_preload, "static_cache_preload_file should succeed")

	// Remove both index.html and its parent directory from disk
	testing.expect(t, os.remove(index_file) == nil, "os.remove(index_file) should succeed")
	testing.expect(t, os.remove(test_dir) == nil, "os.remove(test_dir) should succeed")

	opts := DEFAULT_STATIC_OPTIONS
	opts.in_memory = true

	// Directory path without trailing slash resolves preloaded index.html from RAM
	req := Request{method = .GET, path = "/"}
	res: Response
	ok := serve_file(&req, &res, test_dir, opts)
	testing.expect(t, ok, "serve_file should serve preloaded index.html from RAM after directory removal")
	testing.expect_value(t, res.status, Status_Code.OK)
	testing.expect_value(t, string(res.body), "<h1>In-Memory Index</h1>")
	testing.expect_value(t, res.content_type, "text/html; charset=utf-8")

	// Directory path with trailing slash also resolves preloaded index.html from RAM
	res_slash: Response
	ok_slash := serve_file(&req, &res_slash, "test_in_mem_index_dir/", opts)
	testing.expect(t, ok_slash, "serve_file with trailing slash should serve preloaded index.html from RAM")
	testing.expect_value(t, res_slash.status, Status_Code.OK)
	testing.expect_value(t, string(res_slash.body), "<h1>In-Memory Index</h1>")

	// Empty index_file disables directory index resolution in in_memory mode as well
	opts_no_index := opts
	opts_no_index.index_file = ""
	res_no_index: Response
	ok_no_index := serve_file(&req, &res_no_index, test_dir, opts_no_index)
	testing.expect(t, !ok_no_index, "serve_file should return false when index_file is empty")
}
