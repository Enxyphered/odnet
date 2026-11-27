#+build windows
package odnetlib

import "core:strings"
import "core:sync"
import "core:thread"
import win "core:sys/windows"

static_path_matches_mount :: proc(file_path, norm_mount: string) -> bool {
	if len(norm_mount) == 0 do return true
	if len(file_path) < len(norm_mount) do return false
	if !strings.equal_fold(file_path[:len(norm_mount)], norm_mount) do return false
	return len(file_path) == len(norm_mount) || file_path[len(norm_mount)] == '/'
}

static_watcher_worker :: proc(data: rawptr) {
	mount := cast(^Static_Mount)data
	w_dir := win.utf8_to_wstring(mount.fs_dir, context.allocator)
	if w_dir == nil do return
	defer delete(w_dir, context.allocator)

	handle := win.FindFirstChangeNotificationW(
		cast(^u16)w_dir,
		win.TRUE,
		win.FILE_NOTIFY_CHANGE_LAST_WRITE | win.FILE_NOTIFY_CHANGE_FILE_NAME | win.FILE_NOTIFY_CHANGE_SIZE,
	)
	if handle == win.INVALID_HANDLE_VALUE do return
	defer win.FindCloseChangeNotification(handle)

	norm_mount := strings.clone(strings.trim_right(normalize_static_path(mount.fs_dir), "/"), context.allocator)
	defer delete(norm_mount, context.allocator)
	free_all(context.temp_allocator)

	for {
		wait_res := win.WaitForSingleObject(handle, 200)
		if wait_res == win.WAIT_FAILED do break
		if wait_res == win.WAIT_OBJECT_0 {
			sync.rw_mutex_lock(&global_static_cache.rw_lock)
			global_static_cache.version += 1
			for i in 0 ..< global_static_cache.num_files {
				f := &global_static_cache.files[i]
				if static_path_matches_mount(f.path, norm_mount) {
					f.valid = false
				}
			}
			sync.rw_mutex_unlock(&global_static_cache.rw_lock)
			if !bool(win.FindNextChangeNotification(handle)) do break
		}
		free_all(context.temp_allocator)
	}
}

start_static_mount_watcher :: proc(mount: ^Static_Mount) {
	thread.create_and_start_with_data(mount, static_watcher_worker)
}
