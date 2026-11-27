#+build windows
package odnetlib

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:thread"
import win "core:sys/windows"

static_path_matches_mount :: proc(file_path, norm_mount: string) -> bool {
	if len(norm_mount) == 0 || norm_mount == "." do return true

	mount_slashes := 0
	for i in 0 ..< len(norm_mount) {
		if norm_mount[i] == '/' {
			mount_slashes += 1
		}
	}

	// Count '/' boundaries in file_path to slice only on ASCII '/' (safe for multi-byte UTF-8)
	slashes_seen := 0
	for i in 0 ..< len(file_path) {
		if file_path[i] == '/' {
			if slashes_seen == mount_slashes {
				return strings.equal_fold(file_path[:i], norm_mount)
			}
			slashes_seen += 1
		}
	}

	return slashes_seen == mount_slashes && strings.equal_fold(file_path, norm_mount)
}

Static_Mount_Watcher :: struct {
	thread:     ^thread.Thread,
	stop_event: win.HANDLE,
	fs_dir:     string,
}

static_watcher_worker :: proc(data: rawptr) {
	defer free_all(context.temp_allocator)

	watcher := cast(^Static_Mount_Watcher)data
	if watcher == nil do return

	w_dir := win.utf8_to_wstring(watcher.fs_dir, context.allocator)
	if w_dir == nil do return
	defer delete(w_dir, context.allocator)

	handle := win.FindFirstChangeNotificationW(
		cast(^u16)w_dir,
		win.TRUE,
		win.FILE_NOTIFY_CHANGE_LAST_WRITE | win.FILE_NOTIFY_CHANGE_FILE_NAME | win.FILE_NOTIFY_CHANGE_SIZE,
	)
	if handle == win.INVALID_HANDLE_VALUE {
		fmt.eprintln("[odnetlib] ERROR: FindFirstChangeNotificationW failed for", watcher.fs_dir, "err:", win.GetLastError())
		return
	}
	defer win.FindCloseChangeNotification(handle)

	norm_mount := strings.clone(strings.trim_right(normalize_static_path(watcher.fs_dir), "/"), context.allocator)
	defer delete(norm_mount, context.allocator)
	free_all(context.temp_allocator)

	handles := [2]win.HANDLE{watcher.stop_event, handle}
	for {
		wait_res := win.WaitForMultipleObjects(2, &handles[0], win.FALSE, win.INFINITE)
		if wait_res != win.WAIT_OBJECT_0 + 1 do break

		if !bool(win.FindNextChangeNotification(handle)) {
			fmt.eprintln("[odnetlib] ERROR: FindNextChangeNotification failed for", watcher.fs_dir, "err:", win.GetLastError())
			break
		}

		sync.rw_mutex_lock(&global_static_cache.rw_lock)
		global_static_cache.version += 1
		for i in 0 ..< global_static_cache.num_files {
			f := &global_static_cache.files[i]
			if static_path_matches_mount(f.path, norm_mount) {
				f.valid = false
			}
		}
		sync.rw_mutex_unlock(&global_static_cache.rw_lock)
		free_all(context.temp_allocator)
	}
}

start_static_mount_watcher :: proc(mount: ^Static_Mount) {
	if mount == nil do return

	stop_event := win.CreateEventW(nil, win.TRUE, win.FALSE, nil)
	if stop_event == nil {
		fmt.eprintln("[odnetlib] ERROR: Failed to create stop event for static mount watcher:", mount.fs_dir)
		return
	}

	watcher := new(Static_Mount_Watcher)
	watcher.stop_event = stop_event
	watcher.fs_dir = strings.clone(mount.fs_dir)

	t := thread.create_and_start_with_data(watcher, static_watcher_worker, self_cleanup = false)
	if t == nil {
		fmt.eprintln("[odnetlib] ERROR: Failed to start static mount watcher thread for", watcher.fs_dir)
		delete(watcher.fs_dir)
		win.CloseHandle(stop_event)
		free(watcher)
		return
	}
	watcher.thread = t
	mount.watcher = watcher
}

stop_static_mount_watcher :: proc(mount: ^Static_Mount) {
	if mount == nil || mount.watcher == nil do return
	watcher := mount.watcher
	mount.watcher = nil

	if watcher.stop_event != nil {
		win.SetEvent(watcher.stop_event)
	}
	if watcher.thread != nil {
		thread.join(watcher.thread)
		thread.destroy(watcher.thread)
	}
	if watcher.stop_event != nil {
		win.CloseHandle(watcher.stop_event)
	}
	if len(watcher.fs_dir) > 0 {
		delete(watcher.fs_dir)
	}
	free(watcher)
}
