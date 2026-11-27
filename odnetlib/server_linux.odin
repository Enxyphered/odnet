#+build linux
package odnetlib

import "core:fmt"
import "core:sync"
import "core:thread"
import "core:sys/linux"

MAX_EPOLL_EVENTS  :: 64
LISTENER_TOKEN    :: u64(0xFFFF_FFFF_FFFF_FFFF)
WAKEUP_TOKEN      :: u64(0xFFFF_FFFF_FFFF_FFFE)
INVALID_SOCKET_FD :: ~uintptr(0)

Linux_Worker :: struct {
	id:           int,
	epfd:         linux.Fd,
	listen_fd:    linux.Fd,
	wakeup_fd:    linux.Fd,
	wakeup_mutex: sync.Mutex,
	engine:       ^Linux_Engine,
	running:      bool,
}

Linux_Engine :: struct {
	server:        ^Server,
	pool:          Connection_Pool,
	pool_mutex:    sync.Mutex,
	free_slots:    [dynamic]int,
	workers:       [dynamic]^thread.Thread,
	worker_states: [dynamic]Linux_Worker,
	stop_finished: bool,
}

lin_set_socket_options :: proc(fd: linux.Fd) -> bool {
	one: i32 = 1
	if linux.setsockopt_tcp(fd, linux.SOL_TCP, .NODELAY, &one) != .NONE {
		return false
	}
	if linux.setsockopt_sock(fd, linux.SOL_SOCKET, .KEEPALIVE, &one) != .NONE {
		return false
	}
	return true
}

lin_create_reuseport_listener :: proc(port: int, backlog: int) -> (linux.Fd, bool) {
	fd, err := linux.socket(.INET, .STREAM, {.NONBLOCK, .CLOEXEC}, .TCP)
	if err != .NONE do return -1, false

	one: i32 = 1
	if linux.setsockopt_sock(fd, linux.SOL_SOCKET, .REUSEPORT, &one) != .NONE {
		linux.close(fd)
		return -1, false
	}
	if linux.setsockopt_sock(fd, linux.SOL_SOCKET, .REUSEADDR, &one) != .NONE {
		linux.close(fd)
		return -1, false
	}
	if linux.setsockopt_tcp(fd, linux.SOL_TCP, .NODELAY, &one) != .NONE {
		linux.close(fd)
		return -1, false
	}

	defer_accept_secs: i32 = 1
	_ = linux.setsockopt_tcp(fd, linux.SOL_TCP, .DEFER_ACCEPT, &defer_accept_secs)

	addr: linux.Sock_Addr_In
	addr.sin_family = linux.Address_Family(linux.Protocol_Family.INET)
	addr.sin_port = u16be(port)
	addr.sin_addr = [4]u8{0, 0, 0, 0}

	if linux.bind(fd, &addr) != .NONE {
		linux.close(fd)
		return -1, false
	}

	if linux.listen(fd, i32(backlog)) != .NONE {
		linux.close(fd)
		return -1, false
	}

	return fd, true
}

lin_create_epoll_instance :: proc() -> (linux.Fd, bool) {
	epfd, err := linux.epoll_create1({.FDCLOEXEC})
	if err != .NONE do return -1, false
	return epfd, true
}

lin_acquire_connection :: proc(engine: ^Linux_Engine) -> ^Connection {
	sync.lock(&engine.pool_mutex)
	defer sync.unlock(&engine.pool_mutex)
	if len(engine.free_slots) == 0 do return nil
	idx := pop(&engine.free_slots)
	conn := &engine.pool.connections[idx]
	connection_reset_slot(conn)
	conn.socket = INVALID_SOCKET_FD
	conn.state = .Accepted
	return conn
}

lin_release_connection :: proc(engine: ^Linux_Engine, conn: ^Connection) {
	if conn == nil do return
	prev := sync.atomic_exchange(&conn.state, Connection_State.Free)
	if prev == .Free do return

	if conn.socket != INVALID_SOCKET_FD {
		linux.close(linux.Fd(conn.socket))
		conn.socket = INVALID_SOCKET_FD
	}
	stats_dec_connection(&engine.server.stats)
	sync.lock(&engine.pool_mutex)
	append(&engine.free_slots, conn.id)
	sync.unlock(&engine.pool_mutex)
}

lin_close_connection :: proc(worker: ^Linux_Worker, engine: ^Linux_Engine, conn: ^Connection, client_fd: linux.Fd) {
	_ = linux.epoll_ctl(worker.epfd, .DEL, client_fd, nil)
	lin_release_connection(engine, conn)
}

lin_flush_send_buf :: proc(worker: ^Linux_Worker, engine: ^Linux_Engine, conn: ^Connection, client_fd: linux.Fd) -> bool {
	for conn.send_pos < conn.send_len {
		wn, w_err := linux.send(client_fd, conn.send_buf[conn.send_pos : conn.send_len], {.NOSIGNAL})
		if w_err == .EINTR do continue
		if w_err == .EAGAIN || w_err == .EWOULDBLOCK {
			conn.state = .Writing
			mod_ev: linux.EPoll_Event
			mod_ev.events = {.IN, .OUT, .ET, .RDHUP}
			mod_ev.data.u64 = u64(conn.id)
			if linux.epoll_ctl(worker.epfd, .MOD, client_fd, &mod_ev) != .NONE {
				lin_close_connection(worker, engine, conn, client_fd)
			}
			return false
		}
		if w_err != .NONE || wn <= 0 {
			lin_close_connection(worker, engine, conn, client_fd)
			return false
		}
		conn.send_pos += wn
		stats_add_bytes_sent(&engine.server.stats, wn)
	}
	return true
}

lin_send_error_response :: proc(worker: ^Linux_Worker, engine: ^Linux_Engine, conn: ^Connection, client_fd: linux.Fd, status: Status_Code, body: string) {
	res: Response
	response_init(&res)
	res.status = status
	res.keep_alive = false
	response_set_body_string(&res, body)
	conn.keep_alive = false

	written, ok_ser := serialize_response(&res, conn.send_buf)
	if !ok_ser {
		lin_close_connection(worker, engine, conn, client_fd)
		return
	}
	conn.send_len = written
	conn.send_pos = 0

	if lin_flush_send_buf(worker, engine, conn, client_fd) {
		lin_close_connection(worker, engine, conn, client_fd)
	}
}

lin_process_recv_buffer :: proc(worker: ^Linux_Worker, engine: ^Linux_Engine, conn: ^Connection, client_fd: linux.Fd) {
	if conn.state == .Writing || conn.send_pos < conn.send_len do return

	for conn.recv_len > 0 && conn.state != .Free {
		req: Request
		consumed, status := parse_request(conn.recv_buf[:conn.recv_len], &req)

		switch status {
		case .Incomplete:
			if conn.recv_len >= len(conn.recv_buf) {
				lin_send_error_response(worker, engine, conn, client_fd, .Payload_Too_Large, "413 Payload Too Large\r\n")
			}
			return

		case .Error:
			lin_send_error_response(worker, engine, conn, client_fd, .Bad_Request, "400 Bad Request\r\n")
			return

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
			free_all(context.temp_allocator)
			if !ok_ser {
				lin_close_connection(worker, engine, conn, client_fd)
				return
			}

			conn.send_len = written
			conn.send_pos = 0

			rem := conn.recv_len - consumed
			if rem > 0 {
				copy(conn.recv_buf[:rem], conn.recv_buf[consumed : conn.recv_len])
			}
			conn.recv_len = rem

			if !lin_flush_send_buf(worker, engine, conn, client_fd) {
				return
			}

			if conn.keep_alive {
				conn.state = .Reading
				connection_reset_request(conn)
			} else {
				lin_close_connection(worker, engine, conn, client_fd)
				return
			}
		}
	}
}

lin_read_and_process :: proc(worker: ^Linux_Worker, engine: ^Linux_Engine, conn: ^Connection, client_fd: linux.Fd) {
	read_err := false
	peer_closed := false
	for conn.state != .Free {
		buffer_full := false
		for {
			rem := len(conn.recv_buf) - conn.recv_len
			if rem <= 0 {
				buffer_full = true
				conn.recv_pending = true
				break
			}

			n, r_err := linux.read(client_fd, conn.recv_buf[conn.recv_len:])
			if r_err == .EINTR do continue
			if r_err == .EAGAIN || r_err == .EWOULDBLOCK {
				conn.recv_pending = false
				break
			}
			if r_err != .NONE {
				read_err = true
				break
			}
			if n == 0 {
				conn.recv_pending = false
				peer_closed = true
				break
			}
			conn.recv_len += n
			stats_add_bytes_recv(&engine.server.stats, n)
		}

		if read_err {
			lin_close_connection(worker, engine, conn, client_fd)
			return
		}

		if conn.recv_len > 0 && conn.state != .Writing && conn.send_pos >= conn.send_len {
			lin_process_recv_buffer(worker, engine, conn, client_fd)
		}

		if conn.state == .Free || peer_closed {
			break
		}

		// Drain remaining kernel buffer data if recv_buf filled before EAGAIN and space was freed.
		if buffer_full && conn.state != .Writing && conn.recv_len < len(conn.recv_buf) {
			continue
		}
		break
	}

	if conn.state == .Free {
		return
	}

	if peer_closed {
		if conn.send_pos >= conn.send_len {
			lin_close_connection(worker, engine, conn, client_fd)
			return
		}
		conn.keep_alive = false
	}
}

lin_worker_reactor_proc :: proc(data: rawptr) {
	worker := cast(^Linux_Worker)data
	engine := worker.engine
	events: [MAX_EPOLL_EVENTS]linux.EPoll_Event

	defer {
		if worker.listen_fd >= 0 {
			linux.close(worker.listen_fd)
			worker.listen_fd = -1
		}
		if worker.epfd >= 0 {
			linux.close(worker.epfd)
			worker.epfd = -1
		}
		sync.lock(&worker.wakeup_mutex)
		wfd := sync.atomic_exchange(&worker.wakeup_fd, linux.Fd(-1))
		if wfd >= 0 {
			linux.close(wfd)
		}
		sync.unlock(&worker.wakeup_mutex)
		free_all(context.temp_allocator)
	}

	reactor_loop: for sync.atomic_load(&worker.running) && sync.atomic_load(&engine.server.running) {
		nfds, err := linux.epoll_wait(worker.epfd, raw_data(&events), i32(len(events)), -1)
		if err != .NONE {
			if !sync.atomic_load(&worker.running) || !sync.atomic_load(&engine.server.running) do break
			if err == .EINTR do continue
			fmt.eprintf("[odnetlib:linux] epoll_wait failed for worker %d: %v\n", worker.id, err)
			break
		}

		for i in 0..<int(nfds) {
			defer free_all(context.temp_allocator)
			ev := &events[i]
			token := ev.data.u64

			if token == WAKEUP_TOKEN {
				buf: [8]u8
				wfd := sync.atomic_load(&worker.wakeup_fd)
				if wfd >= 0 {
					_, _ = linux.read(wfd, buf[:])
				}
				if !sync.atomic_load(&worker.running) || !sync.atomic_load(&engine.server.running) {
					break reactor_loop
				}
				continue
			}

			if token == LISTENER_TOKEN {
				// Drain accept queue
				for {
					client_addr: linux.Sock_Addr_In
					client_fd, acc_err := linux.accept(worker.listen_fd, &client_addr, {.NONBLOCK, .CLOEXEC})
					if acc_err == .EINTR || acc_err == .ECONNABORTED || acc_err == .EPROTO || acc_err == .ENETDOWN || acc_err == .EHOSTUNREACH {
						continue
					}
					if acc_err == .EAGAIN || acc_err == .EWOULDBLOCK do break
					if acc_err != .NONE do break

					if !lin_set_socket_options(client_fd) {
						linux.close(client_fd)
						continue
					}

					conn := lin_acquire_connection(engine)
					if conn == nil {
						linux.close(client_fd)
						continue
					}

					conn.socket = uintptr(client_fd)
					stats_inc_connection(&engine.server.stats)

					con_ev: linux.EPoll_Event
					con_ev.events = {.IN, .ET, .RDHUP}
					con_ev.data.u64 = u64(conn.id)
					if linux.epoll_ctl(worker.epfd, .ADD, client_fd, &con_ev) != .NONE {
						lin_release_connection(engine, conn)
					}
				}
				continue
			}

			conn_idx := int(token)
			if conn_idx < 0 || conn_idx >= len(engine.pool.connections) do continue
			conn := &engine.pool.connections[conn_idx]
			if conn.state == .Free do continue
			client_fd := linux.Fd(conn.socket)

			if .ERR in ev.events {
				lin_close_connection(worker, engine, conn, client_fd)
				continue
			}

			if .IN in ev.events {
				lin_read_and_process(worker, engine, conn, client_fd)
				if conn.state == .Free {
					continue
				}
			}

			if .OUT in ev.events && conn.state != .Free {
				if lin_flush_send_buf(worker, engine, conn, client_fd) {
					if conn.keep_alive {
						mod_ev: linux.EPoll_Event
						mod_ev.events = {.IN, .ET, .RDHUP}
						mod_ev.data.u64 = u64(conn.id)
						if linux.epoll_ctl(worker.epfd, .MOD, client_fd, &mod_ev) != .NONE {
							lin_close_connection(worker, engine, conn, client_fd)
							continue
						}

						conn.state = .Reading
						connection_reset_request(conn)
						if conn.recv_len > 0 {
							lin_process_recv_buffer(worker, engine, conn, client_fd)
						}
						if conn.state != .Free && conn.state != .Writing && conn.recv_pending && conn.recv_len < len(conn.recv_buf) {
							lin_read_and_process(worker, engine, conn, client_fd)
						}
					} else {
						lin_close_connection(worker, engine, conn, client_fd)
					}
				}
			}

			if conn.state != .Free && (.RDHUP in ev.events || .HUP in ev.events) {
				if conn.send_pos < conn.send_len && .HUP not_in ev.events {
					conn.keep_alive = false
				} else {
					lin_close_connection(worker, engine, conn, client_fd)
				}
			}
		}
	}
}

lin_destroy_engine :: proc(server: ^Server, engine: ^Linux_Engine) {
	if engine == nil do return

	if server != nil {
		sync.atomic_store(&server.running, false)
		if sync.atomic_exchange(&server.platform_data, rawptr(nil)) == nil {
			for !sync.atomic_load(&engine.stop_finished) {
				thread.yield()
			}
		}
	}

	for t in engine.workers {
		thread.destroy(t)
	}

	for i in 0..<len(engine.pool.connections) {
		conn := &engine.pool.connections[i]
		if conn.state != .Free && conn.socket != INVALID_SOCKET_FD {
			linux.close(linux.Fd(conn.socket))
			conn.socket = INVALID_SOCKET_FD
			conn.state = .Free
		}
	}

	connection_pool_destroy(&engine.pool)
	delete(engine.free_slots)
	delete(engine.workers)
	delete(engine.worker_states)

	free(engine)
}

start_linux_server :: proc(server: ^Server) {
	engine := new(Linux_Engine)
	engine.server = server
	engine.stop_finished = true

	engine.pool = connection_pool_create(
		server.config.max_connections,
		server.config.recv_buffer_size,
		server.config.send_buffer_size,
		4096,
	)
	for i in 0..<len(engine.pool.connections) {
		engine.pool.connections[i].socket = INVALID_SOCKET_FD
	}

	engine.free_slots = make([dynamic]int, 0, server.config.max_connections)
	for i := server.config.max_connections - 1; i >= 0; i -= 1 {
		append(&engine.free_slots, i)
	}

	num_workers := server.config.num_workers
	if num_workers <= 0 do num_workers = 4

	fmt.printf("[odnetlib:linux] Spawning %d epoll multi-reactors with SO_REUSEPORT on port %d\n", num_workers, server.config.port)

	engine.workers = make([dynamic]^thread.Thread, 0, num_workers)
	engine.worker_states = make([dynamic]Linux_Worker, 0, num_workers)

	for i in 0..<num_workers {
		epfd, ep_ok := lin_create_epoll_instance()
		if !ep_ok {
			fmt.eprintln("[odnetlib:linux] Failed to create epoll instance for worker", i)
			continue
		}

		listen_fd, l_ok := lin_create_reuseport_listener(server.config.port, server.config.backlog)
		if !l_ok {
			fmt.eprintln("[odnetlib:linux] Failed to bind SO_REUSEPORT listener for worker", i)
			linux.close(epfd)
			continue
		}

		l_ev: linux.EPoll_Event
		// Level-triggered so transient accept errors (e.g. EMFILE/ENFILE) don't permanently stall the listener
		l_ev.events = {.IN}
		l_ev.data.u64 = LISTENER_TOKEN
		if linux.epoll_ctl(epfd, .ADD, listen_fd, &l_ev) != .NONE {
			fmt.eprintln("[odnetlib:linux] Failed to register listener on epoll for worker", i)
			linux.close(listen_fd)
			linux.close(epfd)
			continue
		}

		wakeup_fd, w_err := linux.eventfd(0, {.NONBLOCK, .CLOEXEC})
		if w_err != .NONE {
			fmt.eprintln("[odnetlib:linux] Failed to create eventfd for worker", i)
			linux.close(listen_fd)
			linux.close(epfd)
			continue
		}

		w_ev: linux.EPoll_Event
		w_ev.events = {.IN}
		w_ev.data.u64 = WAKEUP_TOKEN
		if linux.epoll_ctl(epfd, .ADD, wakeup_fd, &w_ev) != .NONE {
			fmt.eprintln("[odnetlib:linux] Failed to register eventfd on epoll for worker", i)
			linux.close(wakeup_fd)
			linux.close(listen_fd)
			linux.close(epfd)
			continue
		}

		worker := Linux_Worker{
			id        = i,
			epfd      = epfd,
			listen_fd = listen_fd,
			wakeup_fd = wakeup_fd,
			engine    = engine,
			running   = true,
		}
		append(&engine.worker_states, worker)
	}

	if len(engine.worker_states) == 0 {
		fmt.eprintln("[odnetlib:linux] Failed to bind any worker listeners; aborting startup")
		lin_destroy_engine(server, engine)
		return
	}

	sync.atomic_store(&engine.stop_finished, false)
	sync.atomic_store(&server.platform_data, rawptr(engine))
	sync.atomic_store(&server.running, true)
	_, ok := sync.atomic_compare_exchange_strong(&server.state, Server_State.Starting, Server_State.Running)
	if !ok {
		sync.atomic_store(&server.running, false)
		lin_destroy_engine(server, engine)
		return
	}
	for i in 0..<len(engine.worker_states) {
		t := thread.create_and_start_with_data(&engine.worker_states[i], lin_worker_reactor_proc)
		append(&engine.workers, t)
	}

	fmt.printf("[odnetlib:linux] Server listening at http://0.0.0.0:%d/\n", server.config.port)

	for t in engine.workers {
		thread.join(t)
	}

	lin_destroy_engine(server, engine)
}

stop_linux_server :: proc(server: ^Server) {
	if server == nil do return
	engine := cast(^Linux_Engine)sync.atomic_exchange(&server.platform_data, rawptr(nil))
	if engine == nil do return
	defer sync.atomic_store(&engine.stop_finished, true)

	for i in 0..<len(engine.worker_states) {
		w := &engine.worker_states[i]
		sync.atomic_store(&w.running, false)
		sync.lock(&w.wakeup_mutex)
		wfd := sync.atomic_load(&w.wakeup_fd)
		if wfd >= 0 {
			val: u64 = 1
			val_bytes := (^[8]u8)(&val)
			_, _ = linux.write(wfd, val_bytes[:])
		}
		sync.unlock(&w.wakeup_mutex)
	}
}
