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
	request_count:  int,
	last_active_ns: i64,
}

connection_init :: proc(conn: ^Connection, id: int, recv_mem: []u8, send_mem: []u8, scratch_mem: []u8) {
	conn.id = id
	conn.state = .Free
	conn.socket = 0
	conn.recv_buf = recv_mem
	conn.send_buf = send_mem
	conn.scratch_buf = scratch_mem
	bump_arena_init(&conn.arena, scratch_mem)
	connection_reset_slot(conn)
}

// Resets per-request state while preserving unconsumed pipelined bytes in recv_buf/recv_len.
connection_reset_request :: proc(conn: ^Connection) {
	conn.send_len = 0
	conn.send_pos = 0
	bump_arena_reset(&conn.arena)
}

// Resets all per-connection slot state when acquiring or initializing a pool slot.
connection_reset_slot :: proc(conn: ^Connection) {
	conn.recv_len = 0
	conn.send_len = 0
	conn.send_pos = 0
	bump_arena_reset(&conn.arena)
	conn.keep_alive = true
	conn.request_count = 0
	conn.last_active_ns = 0
}

// Pre-allocated connection pool
Connection_Pool :: struct {
	connections: []Connection,
	raw_memory:  []u8,
	capacity:    int,
}

connection_pool_create :: proc(capacity: int, recv_size: int, send_size: int, scratch_size: int) -> Connection_Pool {
	if capacity <= 0 || recv_size <= 0 || send_size <= 0 || scratch_size <= 0 {
		return Connection_Pool{}
	}

	slot_size := recv_size + send_size + scratch_size
	total_mem := capacity * slot_size
	raw_buf := make([]u8, total_mem)
	conns := make([]Connection, capacity)

	offset := 0
	for i in 0..<capacity {
		recv_mem := raw_buf[offset : offset + recv_size]
		offset += recv_size
		send_mem := raw_buf[offset : offset + send_size]
		offset += send_size
		scratch_mem := raw_buf[offset : offset + scratch_size]
		offset += scratch_size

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
