#+build linux
package odnetlib

Static_Mount_Watcher :: struct {}

start_static_mount_watcher :: proc(mount: ^Static_Mount) {
	// No-op stub on Linux: recursive directory watching requires walking all subdirectories
	// with inotify (or fanotify) and tracking newly created directories.
	// Disk-backed mounts (in_memory = false) fall back to per-request stat/mtime validation in static.odin.
	// In-memory mounts (in_memory = true) are static snapshots on Linux and do not auto-invalidate on disk changes.
	_ = mount
}

stop_static_mount_watcher :: proc(mount: ^Static_Mount) {
	_ = mount
}
