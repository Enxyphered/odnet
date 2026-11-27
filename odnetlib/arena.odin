package odnetlib

// Fast Linear/Bump Allocator for zero runtime allocation lifecycles.
Bump_Arena :: struct {
	backing:   []u8,
	offset:    int,
	peak_used: int,
}

bump_arena_init :: proc(arena: ^Bump_Arena, backing_memory: []u8) {
	if arena == nil {
		return
	}
	arena.backing = backing_memory
	arena.offset = 0
	arena.peak_used = 0
}

bump_arena_alloc :: proc(arena: ^Bump_Arena, size: int, alignment: int = 8) -> []u8 {
	if arena == nil || size < 0 || alignment <= 0 || (alignment & (alignment - 1)) != 0 {
		return nil
	}
	if arena.offset < 0 || arena.offset > len(arena.backing) || (alignment - 1) > len(arena.backing) - arena.offset {
		return nil
	}
	aligned_offset := (arena.offset + (alignment - 1)) &~ (alignment - 1)
	if aligned_offset > len(arena.backing) || size > len(arena.backing) - aligned_offset {
		return nil
	}
	end_offset := aligned_offset + size
	res := arena.backing[aligned_offset:end_offset]
	arena.offset = end_offset
	if arena.offset > arena.peak_used {
		arena.peak_used = arena.offset
	}
	return res
}

bump_arena_reset :: proc(arena: ^Bump_Arena) {
	if arena == nil {
		return
	}
	arena.offset = 0
}
