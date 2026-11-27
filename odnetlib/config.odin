package odnetlib

// Server runtime configuration
Config :: struct {
	port:             int,
	host:             string,
	backlog:          int,
	num_workers:      int, // 0 = auto-detect logical CPU core count
	max_connections:  int,
	recv_buffer_size: int,
	send_buffer_size: int,
	keep_alive_secs:  int,
}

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
	out.port = clamp(out.port, 1, 65535)
	if out.backlog <= 0 do out.backlog = DEFAULT_CONFIG.backlog
	if out.max_connections <= 0 do out.max_connections = DEFAULT_CONFIG.max_connections
	if out.recv_buffer_size <= 0 do out.recv_buffer_size = DEFAULT_CONFIG.recv_buffer_size
	if out.send_buffer_size <= 0 do out.send_buffer_size = DEFAULT_CONFIG.send_buffer_size
	if out.keep_alive_secs < 0 do out.keep_alive_secs = DEFAULT_CONFIG.keep_alive_secs
	return out
}
