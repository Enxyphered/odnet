package odnetlib

Connection_State :: enum u8 {
	Free,
	Accepted,
	Reading,
	Processing,
	Writing,
	Closing,
}

// Connection represents an isolated client socket slot in the pre-allocated pool.
Connection :: struct {
	id:             int,
	state:          Connection_State,
	socket:         uintptr, // Native socket handle (SOCKET on Windows, Fd on Linux)
	
	// Pre-allocated receive buffer
	recv_buf:       []u8,
	recv_len:       int,
	
	// Pre-allocated send buffer
	send_buf:       []u8,
	send_len:       int,
	send_pos:       int,
	
	// Scratch memory arena for request parsing & handling
	arena:          Bump_Arena,
	scratch_buf:    []u8,
	
	keep_alive:     bool,
	recv_pending:   bool,
	request_count:  int,
	last_active_ns: i64,
}

connection_init :: proc(conn: ^Connection, id: int, recv_mem: []u8, send_mem: []u8, scratch_mem: []u8) {
	if conn == nil do return
	conn.id = id
	conn.recv_buf = recv_mem
	conn.send_buf = send_mem
	conn.scratch_buf = scratch_mem
	bump_arena_init(&conn.arena, scratch_mem)
	connection_reset_slot(conn)
}

// Resets per-request state while preserving unconsumed pipelined bytes in recv_buf/recv_len.
connection_reset_request :: proc(conn: ^Connection) {
	if conn == nil do return
	conn.send_len = 0
	conn.send_pos = 0
	bump_arena_reset(&conn.arena)
}

// Resets all per-connection slot state when acquiring or initializing a pool slot.
connection_reset_slot :: proc(conn: ^Connection) {
	if conn == nil do return
	conn.state = .Free
	when ODIN_OS == .Linux {
		conn.socket = ~uintptr(0)
	} else {
		conn.socket = 0
	}
	conn.recv_len = 0
	conn.send_len = 0
	conn.send_pos = 0
	bump_arena_reset(&conn.arena)
	conn.arena.peak_used = 0
	conn.keep_alive = true
	conn.recv_pending = false
	conn.request_count = 0
	conn.last_active_ns = 0
}

// Pre-allocated connection pool
Connection_Pool :: struct {
	connections: []Connection,
	raw_memory:  []u8,
	capacity:    int,
}

@(private = "file")
align_up_checked :: proc(size: int, align: int) -> (int, bool) {
	if size <= 0 || align <= 0 || (align & (align - 1)) != 0 {
		return 0, false
	}
	if size > max(int) - (align - 1) {
		return 0, false
	}
	return (size + align - 1) &~ (align - 1), true
}

connection_pool_create :: proc(capacity: int, recv_size: int, send_size: int, scratch_size: int) -> Connection_Pool {
	if capacity <= 0 || recv_size <= 0 || send_size <= 0 || scratch_size <= 0 {
		return Connection_Pool{}
	}

	SLOT_ALIGN :: 16
	aligned_recv, ok_recv := align_up_checked(recv_size, SLOT_ALIGN)
	aligned_send, ok_send := align_up_checked(send_size, SLOT_ALIGN)
	aligned_scratch, ok_scratch := align_up_checked(scratch_size, SLOT_ALIGN)
	if !ok_recv || !ok_send || !ok_scratch {
		return Connection_Pool{}
	}

	if aligned_recv > max(int) - aligned_send {
		return Connection_Pool{}
	}
	slot_size := aligned_recv + aligned_send
	if slot_size > max(int) - aligned_scratch {
		return Connection_Pool{}
	}
	slot_size += aligned_scratch

	if capacity > max(int) / slot_size {
		return Connection_Pool{}
	}
	total_mem := capacity * slot_size

	raw_buf := make([]u8, total_mem)
	conns := make([]Connection, capacity)

	offset := 0
	for i in 0..<capacity {
		recv_mem := raw_buf[offset : offset + aligned_recv]
		offset += aligned_recv
		send_mem := raw_buf[offset : offset + aligned_send]
		offset += aligned_send
		scratch_mem := raw_buf[offset : offset + aligned_scratch]
		offset += aligned_scratch

		connection_init(&conns[i], i, recv_mem, send_mem, scratch_mem)
	}

	return Connection_Pool{
		connections = conns,
		raw_memory  = raw_buf,
		capacity    = capacity,
	}
}

connection_pool_destroy :: proc(pool: ^Connection_Pool) {
	if pool == nil do return
	if pool.raw_memory != nil {
		delete(pool.raw_memory)
		pool.raw_memory = nil
	}
	if pool.connections != nil {
		delete(pool.connections)
		pool.connections = nil
	}
	pool.capacity = 0
}
