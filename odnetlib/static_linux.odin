#+build linux
package odnetlib

start_static_mount_watcher :: proc(mount: ^Static_Mount) {
	// No-op stub on Linux: recursive directory watching requires walking all subdirectories
	// with inotify (or fanotify) and tracking newly created directories.
	// Disk-backed mounts fall back to per-request stat/mtime validation in static.odin.
	_ = mount
}
