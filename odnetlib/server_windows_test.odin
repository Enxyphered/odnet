#+build windows
package odnetlib

import "base:runtime"
import "core:sync"
import "core:testing"
import "core:thread"
import win "core:sys/windows"

@(test)
test_windows_stop_and_detach_race :: proc(t: ^testing.T) {
	ITERATIONS :: 100

	// Use the thread-safe process heap allocator rather than the test runner's
	// per-thread rollback stack allocator since cleanup may run on either thread.
	saved_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = saved_alloc

	for _ in 0..<ITERATIONS {
		s: Server
		server_init(&s)

		testing.expect(t, win_init_winsock(), "win_init_winsock should succeed")

		engine := new(Windows_Engine)
		engine.server = &s
		engine.listen_socket = win.INVALID_SOCKET
		engine.allocator = context.allocator
		sync.atomic_store(&engine.lifecycle, Win_Lifecycle_State.Running)
		sync.atomic_store(&engine.ref_count, 1)

		sync.lock(&s.platform_lock)
		sync.atomic_store(&s.platform_data, rawptr(engine))
		sync.unlock(&s.platform_lock)
		sync.atomic_store(&s.running, true)

		ready := false
		Stop_Ctx :: struct {
			server: ^Server,
			ready:  ^bool,
		}
		ctx := Stop_Ctx{
			server = &s,
			ready  = &ready,
		}

		stopper := thread.create_and_start_with_data(&ctx, proc(data: rawptr) {
			c := cast(^Stop_Ctx)data
			sync.atomic_store(c.ready, true)
			stop_windows_server(c.server)
		})
		testing.expect(t, stopper != nil, "stopper thread should start")

		for !sync.atomic_load(&ready) {
			thread.yield()
		}

		win_detach_and_cleanup(&s, engine)
		thread.join(stopper)
		thread.destroy(stopper)

		testing.expect(t, sync.atomic_load(&s.platform_data) == nil, "platform_data should be nil after detach")
		testing.expect(t, !sync.atomic_load(&s.running), "running should be false after detach")
	}
}
