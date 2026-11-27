#+build windows
package odnetlib

import "core:fmt"
import "core:mem"
import "core:sync"
import "core:thread"
import win "core:sys/windows"

foreign import kernel32 "system:kernel32.lib"

SLIST_ENTRY :: struct #align(16) {
	Next: ^SLIST_ENTRY,
}

SLIST_HEADER :: struct #align(16) {
	Alignment: u128,
}

@(default_calling_convention="stdcall")
foreign kernel32 {
	InitializeSListHead       :: proc(ListHead: ^SLIST_HEADER) ---
	InterlockedPushEntrySList :: proc(ListHead: ^SLIST_HEADER, ListEntry: ^SLIST_ENTRY) -> ^SLIST_ENTRY ---
	InterlockedPopEntrySList  :: proc(ListHead: ^SLIST_HEADER) -> ^SLIST_ENTRY ---
}

SO_UPDATE_ACCEPT_CONTEXT :: 0x700B
NUM_PREPOST_ACCEPTS      :: 128
MAX_GQCS_ENTRIES         :: 64
GQCS_WAIT_TIMEOUT_MS     :: 100

Op_Type :: enum u8 {
	None,
	Accept,
	Read,
	Write,
}

Overlapped_Context :: struct {
	overlapped:  win.OVERLAPPED, // Must be first field
	op:          Op_Type,
	socket:      win.SOCKET,
	wsa_buf:     win.WSABUF,
	conn_id:     int,
	generation:  u64,
	accept_buf:  [128]u8,
}

Win_Conn_Slot :: struct {
	generation:  u64,
	pending_ops: i32,
}

Win_Lifecycle_State :: enum u32 {
	Starting,
	Running,
	Stopping,
	Stopped,
}

Windows_Engine :: struct {
	server:          ^Server,
	iocp:            win.HANDLE,
	listen_socket:   win.SOCKET,
	listen_lock:     sync.RW_Mutex,
	pool:            Connection_Pool,
	slist_head:      SLIST_HEADER,
	slist_entries:   []SLIST_ENTRY,
	conn_slots:      []Win_Conn_Slot,
	read_contexts:   []Overlapped_Context,
	write_contexts:  []Overlapped_Context,
	accept_contexts: [NUM_PREPOST_ACCEPTS]Overlapped_Context,
	workers:         [dynamic]^thread.Thread,
	lock:            sync.Mutex,
	lifecycle:       Win_Lifecycle_State,
	ref_count:       int,
	allocator:       mem.Allocator,
}

context_reset :: proc(ctx: ^Overlapped_Context, op: Op_Type, sock: win.SOCKET, conn_id: int, generation: u64 = 0) {
	ctx.overlapped = {}
	ctx.op = op
	ctx.socket = sock
	ctx.conn_id = conn_id
	ctx.generation = generation
	ctx.wsa_buf = {}
}

win_init_winsock :: proc() -> bool {
	wsa_data: win.WSADATA
	return win.WSAStartup(win.WORD((2 << 8) | 2), &wsa_data) == 0
}

win_set_socket_options :: proc(s: win.SOCKET) -> bool {
	nodelay: win.c_int = 1
	if win.setsockopt(s, win.IPPROTO_TCP, win.TCP_NODELAY, cast(^win.c_char)&nodelay, size_of(nodelay)) != 0 {
		return false
	}
	return true
}

win_set_listen_socket_options :: proc(s: win.SOCKET) -> bool {
	if !win_set_socket_options(s) {
		return false
	}
	reuse: win.c_int = 1
	if win.setsockopt(s, win.SOL_SOCKET, win.SO_REUSEADDR, cast(^win.c_char)&reuse, size_of(reuse)) != 0 {
		return false
	}
	return true
}

win_create_overlapped_socket :: proc() -> win.SOCKET {
	return win.WSASocketW(
		win.AF_INET,
		win.SOCK_STREAM,
		win.IPPROTO_TCP,
		nil,
		0,
		win.WSA_FLAG_OVERLAPPED,
	)
}

win_update_accept_context :: proc(engine: ^Windows_Engine, client: win.SOCKET) -> bool {
	sync.shared_lock(&engine.listen_lock)
	defer sync.shared_unlock(&engine.listen_lock)

	listen_sock := engine.listen_socket
	if listen_sock == 0 || listen_sock == win.INVALID_SOCKET || !sync.atomic_load(&engine.server.running) {
		return false
	}
	return win.setsockopt(
		client,
		win.SOL_SOCKET,
		SO_UPDATE_ACCEPT_CONTEXT,
		cast(^win.c_char)&listen_sock,
		size_of(win.SOCKET),
	) == 0
}

win_acquire_connection :: proc(engine: ^Windows_Engine) -> ^Connection {
	popped := InterlockedPopEntrySList(&engine.slist_head)
	if popped == nil do return nil

	idx := int((cast(uintptr)popped - cast(uintptr)&engine.slist_entries[0]) / size_of(SLIST_ENTRY))
	if idx < 0 || idx >= len(engine.pool.connections) do return nil

	conn := &engine.pool.connections[idx]
	connection_reset_slot(conn)
	slot := &engine.conn_slots[idx]
	sync.atomic_add(&slot.generation, 1)
	// Start at 1 for the active connection reference; each in-flight OVERLAPPED adds 1.
	sync.atomic_store(&slot.pending_ops, 1)
	sync.atomic_store(&conn.state, Connection_State.Accepted)
	return conn
}

win_slot_release_ref :: proc(engine: ^Windows_Engine, conn: ^Connection) {
	slot := &engine.conn_slots[conn.id]
	if sync.atomic_sub(&slot.pending_ops, 1) == 1 {
		// Only recycle the slot once both the connection and all in-flight OVERLAPPED ops have finished.
		sync.atomic_store(&conn.state, Connection_State.Free)
		InterlockedPushEntrySList(&engine.slist_head, &engine.slist_entries[conn.id])
	}
}

win_release_connection :: proc(engine: ^Windows_Engine, conn: ^Connection) {
	if conn == nil do return
	for {
		state := sync.atomic_load(&conn.state)
		if state == .Free || state == .Closing do return
		if _, ok := sync.atomic_compare_exchange_strong(&conn.state, state, Connection_State.Closing); ok {
			break
		}
	}

	if conn.socket != 0 && win.SOCKET(conn.socket) != win.INVALID_SOCKET {
		win.closesocket(win.SOCKET(conn.socket))
	}
	conn.socket = 0
	stats_dec_connection(&engine.server.stats)
	win_slot_release_ref(engine, conn)
}

win_post_accept :: proc(engine: ^Windows_Engine, ctx: ^Overlapped_Context) -> bool {
	sync.shared_lock(&engine.listen_lock)
	defer sync.shared_unlock(&engine.listen_lock)

	listen_sock := engine.listen_socket
	if listen_sock == 0 || listen_sock == win.INVALID_SOCKET || sync.atomic_load(&engine.lifecycle) == .Stopping {
		return false
	}

	client_sock := win_create_overlapped_socket()
	if client_sock == win.INVALID_SOCKET do return false

	context_reset(ctx, .Accept, client_sock, -1)

	bytes_recvd: win.DWORD = 0
	addr_len := win.DWORD(size_of(win.sockaddr_in) + 16)

	success := win.AcceptEx(
		listen_sock,
		client_sock,
		&ctx.accept_buf[0],
		0,
		addr_len,
		addr_len,
		&bytes_recvd,
		&ctx.overlapped,
	)

	if !success {
		err := win.WSAGetLastError()
		if err != win.c_int(win.ERROR_IO_PENDING) {
			win.closesocket(client_sock)
			ctx.socket = win.INVALID_SOCKET
			ctx.op = .None
			return false
		}
	}
	return true
}

win_post_read :: proc(engine: ^Windows_Engine, conn: ^Connection, ctx: ^Overlapped_Context) -> bool {
	prev_state := sync.atomic_load(&conn.state)
	if prev_state == .Free || prev_state == .Closing do return false
	if conn.socket == 0 || win.SOCKET(conn.socket) == win.INVALID_SOCKET do return false

	rem := len(conn.recv_buf) - conn.recv_len
	if rem <= 0 do return false

	slot := &engine.conn_slots[conn.id]
	gen := sync.atomic_load(&slot.generation)
	context_reset(ctx, .Read, win.SOCKET(conn.socket), conn.id, gen)

	ctx.wsa_buf.len = win.ULONG(rem)
	ctx.wsa_buf.buf = cast([^]win.CHAR)&conn.recv_buf[conn.recv_len]

	flags: win.DWORD = 0
	bytes_recvd: win.DWORD = 0

	// Set state and increment pending_ops before WSARecv so another IOCP worker
	// cannot observe the completion before state and refcount reflect the in-flight op.
	if _, ok := sync.atomic_compare_exchange_strong(&conn.state, prev_state, Connection_State.Reading); !ok {
		return false
	}
	sync.atomic_add(&slot.pending_ops, 1)

	res := win.WSARecv(
		ctx.socket,
		&ctx.wsa_buf,
		1,
		&bytes_recvd,
		&flags,
		cast(win.LPWSAOVERLAPPED)&ctx.overlapped,
		nil,
	)

	if res != 0 {
		err := win.WSAGetLastError()
		if err != win.c_int(win.ERROR_IO_PENDING) {
			sync.atomic_compare_exchange_strong(&conn.state, Connection_State.Reading, prev_state)
			win_slot_release_ref(engine, conn)
			return false
		}
	}
	return true
}

win_post_write :: proc(engine: ^Windows_Engine, conn: ^Connection, ctx: ^Overlapped_Context) -> bool {
	prev_state := sync.atomic_load(&conn.state)
	if prev_state == .Free || prev_state == .Closing do return false
	if conn.socket == 0 || win.SOCKET(conn.socket) == win.INVALID_SOCKET do return false

	to_send := conn.send_len - conn.send_pos
	if to_send <= 0 do return false

	slot := &engine.conn_slots[conn.id]
	gen := sync.atomic_load(&slot.generation)
	context_reset(ctx, .Write, win.SOCKET(conn.socket), conn.id, gen)

	ctx.wsa_buf.len = win.ULONG(to_send)
	ctx.wsa_buf.buf = cast([^]win.CHAR)&conn.send_buf[conn.send_pos]

	bytes_sent: win.DWORD = 0

	// Set state and increment pending_ops before WSASend so another IOCP worker
	// cannot observe the completion before state and refcount reflect the in-flight op.
	if _, ok := sync.atomic_compare_exchange_strong(&conn.state, prev_state, Connection_State.Writing); !ok {
		return false
	}
	sync.atomic_add(&slot.pending_ops, 1)

	res := win.WSASend(
		ctx.socket,
		&ctx.wsa_buf,
		1,
		&bytes_sent,
		0,
		cast(win.LPWSAOVERLAPPED)&ctx.overlapped,
		nil,
	)

	if res != 0 {
		err := win.WSAGetLastError()
		if err != win.c_int(win.ERROR_IO_PENDING) {
			sync.atomic_compare_exchange_strong(&conn.state, Connection_State.Writing, prev_state)
			win_slot_release_ref(engine, conn)
			return false
		}
	}
	return true
}

win_process_recv_buffer :: proc(engine: ^Windows_Engine, conn: ^Connection) {
	req: Request
	consumed, status := parse_request(conn.recv_buf[:conn.recv_len], &req)

	switch status {
	case .Incomplete:
		if !win_post_read(engine, conn, &engine.read_contexts[conn.id]) {
			win_release_connection(engine, conn)
		}

	case .Error:
		res: Response
		response_init(&res)
		res.status = .Bad_Request
		res.keep_alive = false
		response_set_body_string(&res, "400 Bad Request\r\n")

		written, ok_ser := serialize_response(&res, conn.send_buf)
		if !ok_ser {
			win_release_connection(engine, conn)
			return
		}
		conn.send_len = written
		conn.send_pos = 0
		conn.keep_alive = false
		if !win_post_write(engine, conn, &engine.write_contexts[conn.id]) {
			win_release_connection(engine, conn)
		}

	case .Complete:
		stats_inc_request(&engine.server.stats)
		conn.request_count += 1

		res: Response
		router_dispatch(&engine.server.router, &req, &res)
		if !req.keep_alive {
			res.keep_alive = false
		}
		conn.keep_alive = res.keep_alive

		written, ok_ser := serialize_response(&res, conn.send_buf)
		if !ok_ser {
			win_release_connection(engine, conn)
			return
		}

		conn.send_len = written
		conn.send_pos = 0

		rem := conn.recv_len - consumed
		if rem > 0 {
			copy(conn.recv_buf[:rem], conn.recv_buf[consumed : conn.recv_len])
		}
		conn.recv_len = rem

		if !win_post_write(engine, conn, &engine.write_contexts[conn.id]) {
			win_release_connection(engine, conn)
		}
	}
}

win_handle_io_completion :: proc(engine: ^Windows_Engine, ctx: ^Overlapped_Context, bytes: int, internal_status: win.ULONG_PTR) {
	if ctx.conn_id < 0 || ctx.conn_id >= len(engine.pool.connections) do return

	conn := &engine.pool.connections[ctx.conn_id]
	slot := &engine.conn_slots[ctx.conn_id]

	// Guard against stale OVERLAPPED completions from an earlier slot generation.
	if ctx.generation != sync.atomic_load(&slot.generation) do return
	defer win_slot_release_ref(engine, conn)

	if bytes == 0 || internal_status != 0 {
		win_release_connection(engine, conn)
		return
	}

	state := sync.atomic_load(&conn.state)
	if state == .Free || state == .Closing {
		return
	}

	switch ctx.op {
	case .Read:
		conn.recv_len += bytes
		stats_add_bytes_recv(&engine.server.stats, bytes)
		win_process_recv_buffer(engine, conn)

	case .Write:
		conn.send_pos += bytes
		stats_add_bytes_sent(&engine.server.stats, bytes)

		if conn.send_pos < conn.send_len {
			if !win_post_write(engine, conn, &engine.write_contexts[conn.id]) {
				win_release_connection(engine, conn)
			}
		} else if conn.keep_alive {
			connection_reset_request(conn)

			// Check if another pipelined request is sitting in the buffer
			if conn.recv_len > 0 {
				win_process_recv_buffer(engine, conn)
			} else if !win_post_read(engine, conn, &engine.read_contexts[conn.id]) {
				win_release_connection(engine, conn)
			}
		} else {
			win_release_connection(engine, conn)
		}

	case .Accept, .None:
	}
}

win_worker_loop :: proc(data: rawptr) {
	engine := cast(^Windows_Engine)data
	entries: [MAX_GQCS_ENTRIES]win.OVERLAPPED_ENTRY
	num_removed: win.c_ulong = 0

	for sync.atomic_load(&engine.server.running) {
		ok := win.GetQueuedCompletionStatusEx(
			engine.iocp,
			&entries[0],
			win.c_ulong(len(entries)),
			&num_removed,
			GQCS_WAIT_TIMEOUT_MS,
			false,
		)

		if !ok {
			if !sync.atomic_load(&engine.server.running) do break
			err := win.GetLastError()
			if err == win.WAIT_TIMEOUT do continue
			break
		}

		for i in 0..<int(num_removed) {
			entry := &entries[i]
			if entry.lpOverlapped == nil {
				if !sync.atomic_load(&engine.server.running) {
					// Re-post any extra shutdown wakeup packets consumed in this batch
					// so other workers waiting in GetQueuedCompletionStatusEx wake immediately.
					for j in i + 1 ..< int(num_removed) {
						if entries[j].lpOverlapped == nil {
							win.PostQueuedCompletionStatus(engine.iocp, 0, 0, nil)
						}
					}
					break
				}
				continue
			}

			ctx := cast(^Overlapped_Context)entry.lpOverlapped
			bytes := int(entry.dwNumberOfBytesTransferred)

			switch ctx.op {
			case .Accept:
				client_sock := ctx.socket
				ctx.socket = win.INVALID_SOCKET
				ctx.op = .None

				if !sync.atomic_load(&engine.server.running) || entry.Internal != 0 {
					if client_sock != 0 && client_sock != win.INVALID_SOCKET {
						win.closesocket(client_sock)
					}
					if sync.atomic_load(&engine.server.running) && !win_post_accept(engine, ctx) {
						if sync.atomic_load(&engine.server.running) {
							fmt.eprintln("[odnetlib:win] Failed to re-post AcceptEx")
						}
					}
					continue
				}

				if !win_update_accept_context(engine, client_sock) || !win_set_socket_options(client_sock) {
					if client_sock != 0 && client_sock != win.INVALID_SOCKET {
						win.closesocket(client_sock)
					}
				} else {
					conn := win_acquire_connection(engine)
					if conn == nil {
						win.closesocket(client_sock)
					} else {
						conn.socket = uintptr(client_sock)
						stats_inc_connection(&engine.server.stats)

						if win.CreateIoCompletionPort(win.HANDLE(client_sock), engine.iocp, win.ULONG_PTR(conn.id), 0) == nil {
							win_release_connection(engine, conn)
						} else if !win_post_read(engine, conn, &engine.read_contexts[conn.id]) {
							win_release_connection(engine, conn)
						}
					}
				}

				if sync.atomic_load(&engine.server.running) && !win_post_accept(engine, ctx) {
					if sync.atomic_load(&engine.server.running) {
						fmt.eprintln("[odnetlib:win] Failed to re-post AcceptEx")
					}
				}

			case .Read, .Write:
				win_handle_io_completion(engine, ctx, bytes, entry.Internal)

			case .None:
			}
		}
	}
}

win_cleanup_engine :: proc(engine: ^Windows_Engine) {
	if engine == nil do return

	alloc := engine.allocator
	if alloc.procedure != nil {
		context.allocator = alloc
	}

	sync.lock(&engine.listen_lock)
	if engine.listen_socket != 0 && engine.listen_socket != win.INVALID_SOCKET {
		win.closesocket(engine.listen_socket)
		engine.listen_socket = win.INVALID_SOCKET
	}
	sync.unlock(&engine.listen_lock)

	if engine.iocp != nil && engine.iocp != win.INVALID_HANDLE_VALUE {
		win.CloseHandle(engine.iocp)
		engine.iocp = nil
	}

	for i in 0..<NUM_PREPOST_ACCEPTS {
		sock := engine.accept_contexts[i].socket
		if sock != 0 && sock != win.INVALID_SOCKET {
			win.closesocket(sock)
			engine.accept_contexts[i].socket = win.INVALID_SOCKET
		}
		engine.accept_contexts[i].op = .None
	}

	for i in 0..<len(engine.pool.connections) {
		conn := &engine.pool.connections[i]
		if conn.socket != 0 && win.SOCKET(conn.socket) != win.INVALID_SOCKET {
			win.closesocket(win.SOCKET(conn.socket))
			conn.socket = 0
		}
	}

	connection_pool_destroy(&engine.pool)

	if engine.slist_entries != nil {
		delete(engine.slist_entries)
		engine.slist_entries = nil
	}
	if engine.conn_slots != nil {
		delete(engine.conn_slots)
		engine.conn_slots = nil
	}
	if engine.read_contexts != nil {
		delete(engine.read_contexts)
		engine.read_contexts = nil
	}
	if engine.write_contexts != nil {
		delete(engine.write_contexts)
		engine.write_contexts = nil
	}
	if engine.workers != nil {
		for t in engine.workers {
			if t != nil {
				thread.destroy(t)
			}
		}
		delete(engine.workers)
		engine.workers = nil
	}

	free(engine)
	win.WSACleanup()
}

win_retain_engine :: proc(server: ^Server) -> ^Windows_Engine {
	if server == nil do return nil
	sync.lock(&server.platform_lock)
	defer sync.unlock(&server.platform_lock)

	engine := cast(^Windows_Engine)sync.atomic_load(&server.platform_data)
	if engine == nil do return nil
	sync.atomic_add(&engine.ref_count, 1)
	return engine
}

win_release_engine :: proc(engine: ^Windows_Engine) {
	if engine == nil do return
	if sync.atomic_sub(&engine.ref_count, 1) == 1 {
		win_cleanup_engine(engine)
	}
}

win_detach_and_cleanup :: proc(server: ^Server, engine: ^Windows_Engine) {
	sync.lock(&engine.lock)
	sync.atomic_store(&server.running, false)
	sync.atomic_store(&engine.lifecycle, Win_Lifecycle_State.Stopped)
	sync.unlock(&engine.lock)

	sync.lock(&server.platform_lock)
	if sync.atomic_load(&server.platform_data) == rawptr(engine) {
		sync.atomic_store(&server.platform_data, nil)
	}
	sync.unlock(&server.platform_lock)

	win_release_engine(engine)
}

start_windows_server :: proc(server: ^Server) {
	if server == nil do return

	if !win_init_winsock() {
		fmt.eprintln("[odnetlib:win] Failed to initialize Winsock")
		return
	}

	engine := new(Windows_Engine)
	engine.server = server
	engine.listen_socket = win.INVALID_SOCKET
	engine.allocator = context.allocator
	sync.atomic_store(&engine.lifecycle, Win_Lifecycle_State.Starting)
	sync.atomic_store(&engine.ref_count, 1)

	sync.lock(&server.platform_lock)
	sync.atomic_store(&server.platform_data, rawptr(engine))
	sync.unlock(&server.platform_lock)

	engine.iocp = win.CreateIoCompletionPort(win.INVALID_HANDLE_VALUE, nil, 0, 0)
	if engine.iocp == nil {
		fmt.eprintln("[odnetlib:win] Failed to create IOCP")
		win_detach_and_cleanup(server, engine)
		return
	}

	// Create listen socket
	listen_sock := win_create_overlapped_socket()
	if listen_sock == win.INVALID_SOCKET {
		fmt.eprintln("[odnetlib:win] Failed to create listen socket")
		win_detach_and_cleanup(server, engine)
		return
	}

	sync.lock(&engine.lock)
	if sync.atomic_load(&engine.lifecycle) == .Stopping || sync.atomic_load(&server.state) == .Stopping {
		sync.unlock(&engine.lock)
		win.closesocket(listen_sock)
		win_detach_and_cleanup(server, engine)
		return
	}
	engine.listen_socket = listen_sock
	sync.unlock(&engine.lock)

	if !win_set_listen_socket_options(listen_sock) {
		win_detach_and_cleanup(server, engine)
		return
	}

	addr: win.sockaddr_in
	addr.sin_family = win.ADDRESS_FAMILY(win.AF_INET)
	addr.sin_port = u16be(server.config.port)
	addr.sin_addr.s_addr = 0 // INADDR_ANY

	if win.bind(listen_sock, cast(^win.SOCKADDR_STORAGE_LH)&addr, size_of(addr)) != 0 {
		fmt.eprintln("[odnetlib:win] Failed to bind to port", server.config.port)
		win_detach_and_cleanup(server, engine)
		return
	}

	if win.listen(listen_sock, win.c_int(server.config.backlog)) != 0 {
		fmt.eprintln("[odnetlib:win] Failed to listen on socket")
		win_detach_and_cleanup(server, engine)
		return
	}

	if win.CreateIoCompletionPort(win.HANDLE(listen_sock), engine.iocp, 0, 0) == nil {
		fmt.eprintln("[odnetlib:win] Failed to bind listen socket to IOCP")
		win_detach_and_cleanup(server, engine)
		return
	}

	// Initialize Connection Pool
	engine.pool = connection_pool_create(
		server.config.max_connections,
		server.config.recv_buffer_size,
		server.config.send_buffer_size,
		4096,
	)

	InitializeSListHead(&engine.slist_head)
	engine.slist_entries = make([]SLIST_ENTRY, server.config.max_connections)
	for i := server.config.max_connections - 1; i >= 0; i -= 1 {
		InterlockedPushEntrySList(&engine.slist_head, &engine.slist_entries[i])
	}

	engine.conn_slots = make([]Win_Conn_Slot, server.config.max_connections)
	engine.read_contexts = make([]Overlapped_Context, server.config.max_connections)
	engine.write_contexts = make([]Overlapped_Context, server.config.max_connections)

	num_workers := server.config.num_workers
	if num_workers <= 0 {
		sys_info: win.SYSTEM_INFO
		win.GetSystemInfo(&sys_info)
		num_workers = int(sys_info.dwNumberOfProcessors)
		if num_workers < 1 do num_workers = 1
	}

	fmt.printf("[odnetlib:win] Spawning %d IOCP worker threads on port %d\n", num_workers, server.config.port)

	posted_accepts := 0
	for i in 0..<NUM_PREPOST_ACCEPTS {
		if win_post_accept(engine, &engine.accept_contexts[i]) {
			posted_accepts += 1
		}
	}
	if posted_accepts == 0 {
		fmt.eprintln("[odnetlib:win] Failed to pre-post any AcceptEx sockets")
		win_detach_and_cleanup(server, engine)
		return
	}
	fmt.printf("[odnetlib:win] Pre-posted %d AcceptEx sockets in kernel queue\n", posted_accepts)

	sync.lock(&engine.lock)
	_, ok := sync.atomic_compare_exchange_strong(&server.state, Server_State.Starting, Server_State.Running)
	if !ok || sync.atomic_load(&engine.lifecycle) == .Stopping {
		sync.unlock(&engine.lock)
		win_detach_and_cleanup(server, engine)
		return
	}
	sync.atomic_store(&server.running, true)
	sync.atomic_store(&engine.lifecycle, Win_Lifecycle_State.Running)
	engine.workers = make([dynamic]^thread.Thread, 0, num_workers)
	for i in 0..<num_workers {
		t := thread.create_and_start_with_data(engine, win_worker_loop)
		if t != nil {
			append(&engine.workers, t)
		}
	}
	sync.unlock(&engine.lock)

	fmt.printf("[odnetlib:win] Server running at http://127.0.0.1:%d/\n", server.config.port)

	for t in engine.workers {
		if t != nil {
			thread.join(t)
		}
	}

	win_detach_and_cleanup(server, engine)
}

stop_windows_server :: proc(server: ^Server) {
	if server == nil do return
	engine := win_retain_engine(server)
	if engine == nil do return
	defer win_release_engine(engine)

	sync.lock(&engine.lock)
	defer sync.unlock(&engine.lock)

	prev := sync.atomic_load(&engine.lifecycle)
	if prev == .Stopping || prev == .Stopped {
		return
	}
	sync.atomic_store(&engine.lifecycle, Win_Lifecycle_State.Stopping)
	sync.atomic_store(&server.running, false)

	sync.lock(&engine.listen_lock)
	if engine.listen_socket != 0 && engine.listen_socket != win.INVALID_SOCKET {
		win.closesocket(engine.listen_socket)
		engine.listen_socket = win.INVALID_SOCKET
	}
	sync.unlock(&engine.listen_lock)

	if engine.iocp != nil && engine.iocp != win.INVALID_HANDLE_VALUE {
		for _ in 0..<len(engine.workers) {
			win.PostQueuedCompletionStatus(engine.iocp, 0, 0, nil)
		}
	}
}
