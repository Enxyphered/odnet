package odnetlib

// Server runtime configuration
Config :: struct {
	port:             int,
	host:             string, // Currently unused; both Windows and Linux bind to 0.0.0.0 (INADDR_ANY)
	backlog:          int,
	num_workers:      int,    // 0 = auto-detect logical CPU core count on Windows; defaults to 4 on Linux
	max_connections:  int,
	recv_buffer_size: int,
	send_buffer_size: int,
	keep_alive_secs:  int,    // Currently unused (no idle keep-alive timeout enforced)
}

MIN_BUFFER_SIZE :: 512

DEFAULT_CONFIG :: Config{
	port             = 8080,
	host             = "0.0.0.0",
	backlog          = 4096,
	num_workers      = 0,
	max_connections  = 16384,
	recv_buffer_size = 16384, // 16KB per connection
	send_buffer_size = 16384,
	keep_alive_secs  = 15,
}

// Validates and normalizes runtime configuration bounds.
config_validate :: proc(cfg: Config) -> Config {
	out := cfg
	if out.port <= 0 {
		out.port = DEFAULT_CONFIG.port
	} else if out.port > 65535 {
		out.port = 65535
	}
	if len(out.host) == 0 do out.host = DEFAULT_CONFIG.host
	if out.backlog <= 0 do out.backlog = DEFAULT_CONFIG.backlog
	if out.num_workers < 0 do out.num_workers = 0
	if out.max_connections <= 0 do out.max_connections = DEFAULT_CONFIG.max_connections
	if out.recv_buffer_size <= 0 {
		out.recv_buffer_size = DEFAULT_CONFIG.recv_buffer_size
	} else if out.recv_buffer_size < MIN_BUFFER_SIZE {
		out.recv_buffer_size = MIN_BUFFER_SIZE
	}
	if out.send_buffer_size <= 0 {
		out.send_buffer_size = DEFAULT_CONFIG.send_buffer_size
	} else if out.send_buffer_size < MIN_BUFFER_SIZE {
		out.send_buffer_size = MIN_BUFFER_SIZE
	}
	if out.keep_alive_secs < 0 do out.keep_alive_secs = DEFAULT_CONFIG.keep_alive_secs
	return out
}
