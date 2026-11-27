package odnetlib

import "core:fmt"
import "core:sync"

Server :: struct {
	config:        Config,
	router:        Router,
	stats:         Server_Stats,
	platform_data: rawptr,
	platform_lock: sync.Mutex,
	running:       bool,
}

server_init :: proc(s: ^Server, cfg: Config = DEFAULT_CONFIG) {
	if s == nil do return
	s.config = config_validate(cfg)
	router_init(&s.router)
	s.stats = {}
	s.platform_data = nil
	s.platform_lock = {}
	sync.atomic_store(&s.running, false)
}

server_add_route :: #force_inline proc(s: ^Server, method: Method, pattern: string, handler: Handler_Proc) -> bool {
	if s == nil || sync.atomic_load(&s.running) do return false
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
	if s == nil || sync.atomic_load(&s.running) do return
	s.router.not_found = handler != nil ? handler : default_not_found
}

// Starts the server using the platform-optimized kernel engine (IOCP on Windows, epoll on Linux).
server_start :: proc(s: ^Server) {
	if s == nil || sync.atomic_load(&s.running) do return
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
	if !sync.atomic_exchange(&s.running, false) do return
	when ODIN_OS == .Windows {
		stop_windows_server(s)
	} else when ODIN_OS == .Linux {
		stop_linux_server(s)
	}
}
