package odnetlib

import "core:testing"

@(test)
test_connection_pool_alignment :: proc(t: ^testing.T) {
	pool := connection_pool_create(3, 13, 17, 21)
	defer connection_pool_destroy(&pool)

	testing.expect_value(t, pool.capacity, 3)
	testing.expect_value(t, len(pool.connections), 3)

	for i in 0..<pool.capacity {
		conn := &pool.connections[i]
		testing.expect_value(t, conn.id, i)
		testing.expect_value(t, conn.state, Connection_State.Free)
		testing.expect_value(t, len(conn.recv_buf), 16)
		testing.expect_value(t, len(conn.send_buf), 32)
		testing.expect_value(t, len(conn.scratch_buf), 32)
		base := uintptr(raw_data(pool.raw_memory))
		testing.expect(t, (uintptr(raw_data(conn.recv_buf)) - base) % 16 == 0, "recv_buf offset should be 16-byte aligned")
		testing.expect(t, (uintptr(raw_data(conn.send_buf)) - base) % 16 == 0, "send_buf offset should be 16-byte aligned")
		testing.expect(t, (uintptr(raw_data(conn.scratch_buf)) - base) % 16 == 0, "scratch_buf offset should be 16-byte aligned")
		testing.expect(t, uintptr(raw_data(conn.scratch_buf)) % 8 == 0, "scratch_buf should be at least 8-byte aligned")
	}
}

@(test)
test_connection_pool_overflow_guards :: proc(t: ^testing.T) {
	// Invalid non-positive arguments
	p0 := connection_pool_create(0, 64, 64, 64)
	testing.expect_value(t, p0.capacity, 0)
	testing.expect(t, p0.connections == nil, "Expected nil connections for zero capacity")

	// Alignment overflow on individual size
	p1 := connection_pool_create(1, max(int), 64, 64)
	testing.expect_value(t, p1.capacity, 0)
	testing.expect(t, p1.connections == nil, "Expected nil connections on align overflow")

	// Slot size sum overflow
	p2 := connection_pool_create(1, max(int) / 2, max(int) / 2, 1024)
	testing.expect_value(t, p2.capacity, 0)
	testing.expect(t, p2.connections == nil, "Expected nil connections on slot_size overflow")

	// Total memory multiplication overflow
	p3 := connection_pool_create(max(int) / 64, 64, 64, 64)
	testing.expect_value(t, p3.capacity, 0)
	testing.expect(t, p3.connections == nil, "Expected nil connections on total_mem overflow")
}

@(test)
test_connection_nil_guards :: proc(t: ^testing.T) {
	connection_init(nil, 0, nil, nil, nil)
	connection_reset_request(nil)
	connection_reset_slot(nil)
}

@(test)
test_connection_reset_slot_and_request :: proc(t: ^testing.T) {
	pool := connection_pool_create(1, 64, 64, 64)
	defer connection_pool_destroy(&pool)

	conn := &pool.connections[0]
	conn.state = .Processing
	conn.socket = 42
	conn.recv_len = 12
	conn.send_len = 24
	conn.send_pos = 8
	conn.keep_alive = false
	conn.request_count = 5
	conn.last_active_ns = 123456
	allocated := bump_arena_alloc(&conn.arena, 16)
	testing.expect_value(t, len(allocated), 16)
	testing.expect(t, conn.arena.peak_used >= 16, "Expected peak_used >= 16")

	// Per-request reset preserves recv_len and peak_used
	connection_reset_request(conn)
	testing.expect_value(t, conn.send_len, 0)
	testing.expect_value(t, conn.send_pos, 0)
	testing.expect_value(t, conn.arena.offset, 0)
	testing.expect_value(t, conn.recv_len, 12)
	testing.expect(t, conn.arena.peak_used >= 16, "Expected peak_used preserved across request reset")

	// Slot reset clears everything including state, socket, and peak_used
	connection_reset_slot(conn)
	testing.expect_value(t, conn.state, Connection_State.Free)
	when ODIN_OS == .Linux {
		testing.expect_value(t, conn.socket, ~uintptr(0))
	} else {
		testing.expect_value(t, conn.socket, uintptr(0))
	}
	testing.expect_value(t, conn.recv_len, 0)
	testing.expect_value(t, conn.send_len, 0)
	testing.expect_value(t, conn.send_pos, 0)
	testing.expect_value(t, conn.arena.offset, 0)
	testing.expect_value(t, conn.arena.peak_used, 0)
	testing.expect_value(t, conn.keep_alive, true)
	testing.expect_value(t, conn.request_count, 0)
	testing.expect_value(t, conn.last_active_ns, i64(0))
}
