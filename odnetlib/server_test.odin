package odnetlib

import "core:sync"
import "core:testing"

@(test)
test_config_validate_defaults_and_bounds :: proc(t: ^testing.T) {
	// Zero-initialized config should receive sensible defaults (not port 1)
	zero_cfg := config_validate(Config{})
	testing.expect_value(t, zero_cfg.port, DEFAULT_CONFIG.port)
	testing.expect_value(t, zero_cfg.host, DEFAULT_CONFIG.host)
	testing.expect_value(t, zero_cfg.backlog, DEFAULT_CONFIG.backlog)
	testing.expect_value(t, zero_cfg.num_workers, 0)
	testing.expect_value(t, zero_cfg.max_connections, DEFAULT_CONFIG.max_connections)
	testing.expect_value(t, zero_cfg.recv_buffer_size, DEFAULT_CONFIG.recv_buffer_size)
	testing.expect_value(t, zero_cfg.send_buffer_size, DEFAULT_CONFIG.send_buffer_size)
	testing.expect_value(t, zero_cfg.keep_alive_secs, 0)

	// Negative / out-of-range values and tiny buffers
	bad_cfg := config_validate(Config{
		port             = -5,
		host             = "",
		backlog          = -10,
		num_workers      = -3,
		max_connections  = 0,
		recv_buffer_size = 1,
		send_buffer_size = 64,
		keep_alive_secs  = -1,
	})
	testing.expect_value(t, bad_cfg.port, DEFAULT_CONFIG.port)
	testing.expect_value(t, bad_cfg.host, DEFAULT_CONFIG.host)
	testing.expect_value(t, bad_cfg.backlog, DEFAULT_CONFIG.backlog)
	testing.expect_value(t, bad_cfg.num_workers, 0)
	testing.expect_value(t, bad_cfg.max_connections, DEFAULT_CONFIG.max_connections)
	testing.expect_value(t, bad_cfg.recv_buffer_size, MIN_BUFFER_SIZE)
	testing.expect_value(t, bad_cfg.send_buffer_size, MIN_BUFFER_SIZE)
	testing.expect_value(t, bad_cfg.keep_alive_secs, DEFAULT_CONFIG.keep_alive_secs)

	// Port > 65535 clamps to 65535; valid values are preserved
	high_cfg := config_validate(Config{
		port             = 99999,
		host             = "127.0.0.1",
		backlog          = 128,
		num_workers      = 2,
		max_connections  = 256,
		recv_buffer_size = 512,
		send_buffer_size = 1024,
		keep_alive_secs  = 30,
	})
	testing.expect_value(t, high_cfg.port, 65535)
	testing.expect_value(t, high_cfg.host, "127.0.0.1")
	testing.expect_value(t, high_cfg.backlog, 128)
	testing.expect_value(t, high_cfg.num_workers, 2)
	testing.expect_value(t, high_cfg.max_connections, 256)
	testing.expect_value(t, high_cfg.recv_buffer_size, 512)
	testing.expect_value(t, high_cfg.send_buffer_size, 1024)
	testing.expect_value(t, high_cfg.keep_alive_secs, 30)
}

@(test)
test_server_nil_guards :: proc(t: ^testing.T) {
	server_init(nil)
	testing.expect(t, !server_get(nil, "/", dummy_handler), "server_get(nil) should return false")
	testing.expect(t, !server_head(nil, "/", dummy_handler), "server_head(nil) should return false")
	testing.expect(t, !server_post(nil, "/", dummy_handler), "server_post(nil) should return false")
	testing.expect(t, !server_put(nil, "/", dummy_handler), "server_put(nil) should return false")
	testing.expect(t, !server_delete(nil, "/", dummy_handler), "server_delete(nil) should return false")
	testing.expect(t, !server_options(nil, "/", dummy_handler), "server_options(nil) should return false")
	testing.expect(t, !server_patch(nil, "/", dummy_handler), "server_patch(nil) should return false")
	server_not_found(nil, dummy_handler)
	server_start(nil)
	server_stop(nil)
}

@(test)
test_server_not_found_and_running_guards :: proc(t: ^testing.T) {
	s: Server
	server_init(&s)

	// Setting nil not_found handler falls back to default_not_found
	server_not_found(&s, dummy_handler)
	testing.expect(t, s.router.not_found == dummy_handler, "Expected custom not_found handler")
	server_not_found(&s, nil)
	testing.expect(t, s.router.not_found == default_not_found, "Expected fallback to default_not_found")

	// Simulate running server: route mutations and double-start must be rejected
	sync.atomic_store(&s.running, true)
	testing.expect(t, !server_get(&s, "/g", dummy_handler), "server_get while running should return false")
	testing.expect(t, !server_head(&s, "/h", dummy_handler), "server_head while running should return false")
	testing.expect(t, !server_post(&s, "/p", dummy_handler), "server_post while running should return false")
	testing.expect(t, !server_put(&s, "/u", dummy_handler), "server_put while running should return false")
	testing.expect(t, !server_delete(&s, "/d", dummy_handler), "server_delete while running should return false")
	testing.expect(t, !server_options(&s, "/o", dummy_handler), "server_options while running should return false")
	testing.expect(t, !server_patch(&s, "/a", dummy_handler), "server_patch while running should return false")
	testing.expect_value(t, s.router.num_routes, 0)

	server_not_found(&s, dummy_handler)
	testing.expect(t, s.router.not_found == default_not_found, "server_not_found while running should be ignored")

	// server_start should return immediately when already running
	server_start(&s)

	// server_stop should be idempotent
	server_stop(&s)
	testing.expect(t, !sync.atomic_load(&s.running), "Expected running to be false after server_stop")
	server_stop(&s)
	testing.expect(t, !sync.atomic_load(&s.running), "Expected running to remain false on second server_stop")
}

@(test)
test_server_startup_state_guards_and_stop_during_startup :: proc(t: ^testing.T) {
	s: Server
	server_init(&s)
	testing.expect_value(t, sync.atomic_load(&s.state), Server_State.Stopped)

	// Simulate startup in progress before s.running becomes true
	sync.atomic_store(&s.state, Server_State.Starting)
	testing.expect(t, !server_get(&s, "/during-start", dummy_handler), "server_get during startup should return false")
	testing.expect_value(t, s.router.num_routes, 0)

	server_not_found(&s, dummy_handler)
	testing.expect(t, s.router.not_found == default_not_found, "server_not_found during startup should be ignored")

	// Concurrent server_start during startup must return immediately without mutating state
	server_start(&s)
	testing.expect_value(t, sync.atomic_load(&s.state), Server_State.Starting)

	// server_stop during startup must record Stopping instead of dropping the signal
	server_stop(&s)
	testing.expect_value(t, sync.atomic_load(&s.state), Server_State.Stopping)
	testing.expect(t, !sync.atomic_load(&s.running), "Expected running to remain false")

	// Route mutations and server_start while Stopping must also be rejected
	testing.expect(t, !server_post(&s, "/during-stop", dummy_handler), "server_post while stopping should return false")
	server_start(&s)
	testing.expect_value(t, sync.atomic_load(&s.state), Server_State.Stopping)

	// Idempotent second server_stop while Stopping
	server_stop(&s)
	testing.expect_value(t, sync.atomic_load(&s.state), Server_State.Stopping)
}
