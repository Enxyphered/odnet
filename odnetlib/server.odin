package odnetlib

import "core:fmt"
import "core:sync"

Server_State :: enum u32 {
	Stopped,
	Starting,
	Running,
	Stopping,
}

Server :: struct {
	config:        Config,
	router:        Router,
	stats:         Server_Stats,
	platform_data: rawptr,
	platform_lock: sync.Mutex,
	running:       bool,
	state:         Server_State,
}

server_init :: proc(s: ^Server, cfg: Config = DEFAULT_CONFIG) {
	if s == nil do return
	s.config = config_validate(cfg)
	router_init(&s.router)
	s.stats = {}
	s.platform_data = nil
	s.platform_lock = {}
	sync.atomic_store(&s.running, false)
	sync.atomic_store(&s.state, Server_State.Stopped)
}

server_is_active :: #force_inline proc(s: ^Server) -> bool {
	return sync.atomic_load(&s.state) != .Stopped || sync.atomic_load(&s.running)
}

server_add_route :: #force_inline proc(s: ^Server, method: Method, pattern: string, handler: Handler_Proc) -> bool {
	if s == nil || server_is_active(s) do return false
	return router_add(&s.router, method, pattern, handler)
}

server_get :: proc(s: ^Server, pattern: string, handler: Handler_Proc) -> bool {
	return server_add_route(s, .GET, pattern, handler)
}

server_head :: proc(s: ^Server, pattern: string, handler: Handler_Proc) -> bool {
	return server_add_route(s, .HEAD, pattern, handler)
}

server_post :: proc(s: ^Server, pattern: string, handler: Handler_Proc) -> bool {
	return server_add_route(s, .POST, pattern, handler)
}

server_put :: proc(s: ^Server, pattern: string, handler: Handler_Proc) -> bool {
	return server_add_route(s, .PUT, pattern, handler)
}

server_delete :: proc(s: ^Server, pattern: string, handler: Handler_Proc) -> bool {
	return server_add_route(s, .DELETE, pattern, handler)
}

server_options :: proc(s: ^Server, pattern: string, handler: Handler_Proc) -> bool {
	return server_add_route(s, .OPTIONS, pattern, handler)
}

server_patch :: proc(s: ^Server, pattern: string, handler: Handler_Proc) -> bool {
	return server_add_route(s, .PATCH, pattern, handler)
}

server_not_found :: proc(s: ^Server, handler: Handler_Proc) {
	if s == nil || server_is_active(s) do return
	s.router.not_found = handler != nil ? handler : default_not_found
}

// Starts the server using the platform-optimized kernel engine (IOCP on Windows, epoll on Linux).
server_start :: proc(s: ^Server) {
	if s == nil || sync.atomic_load(&s.running) do return
	_, ok := sync.atomic_compare_exchange_strong(&s.state, Server_State.Stopped, Server_State.Starting)
	if !ok do return
	defer {
		sync.atomic_store(&s.running, false)
		sync.atomic_store(&s.state, Server_State.Stopped)
	}

	when ODIN_OS == .Windows {
		start_windows_server(s)
	} else when ODIN_OS == .Linux {
		start_linux_server(s)
	} else {
		fmt.eprintln("[odnetlib] Unsupported operating system")
	}
}

// Signals the server to stop accepting and wake worker threads.
server_stop :: proc(s: ^Server) {
	if s == nil do return

	for {
		state := sync.atomic_load(&s.state)
		switch state {
		case .Stopped:
			if !sync.atomic_exchange(&s.running, false) do return
			when ODIN_OS == .Windows {
				stop_windows_server(s)
			} else when ODIN_OS == .Linux {
				stop_linux_server(s)
			}
			return
		case .Stopping:
			return
		case .Starting, .Running:
			_, ok := sync.atomic_compare_exchange_strong(&s.state, state, Server_State.Stopping)
			if ok {
				sync.atomic_store(&s.running, false)
				when ODIN_OS == .Windows {
					stop_windows_server(s)
				} else when ODIN_OS == .Linux {
					stop_linux_server(s)
				}
				return
			}
		}
	}
}

// Stops the server if running and releases router/static-mount resources.
server_destroy :: proc(s: ^Server) {
	if s == nil do return
	server_stop(s)
	router_destroy(&s.router)
}
