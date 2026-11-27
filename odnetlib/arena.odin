package odnetlib

// Fast Linear/Bump Allocator for zero runtime allocation lifecycles.
// Single-owner and NOT thread-safe: callers must not share a Bump_Arena
// across threads without external synchronization.
Bump_Arena :: struct {
	backing:   []u8,
	offset:    int,
	peak_used: int,
}

// Initializes `arena` with `backing_memory` and resets `offset` and `peak_used` to 0.
// Not thread-safe; intended for single-owner use.
bump_arena_init :: proc(arena: ^Bump_Arena, backing_memory: []u8) {
	if arena == nil {
		return
	}
	arena.backing = backing_memory
	arena.offset = 0
	arena.peak_used = 0
}

// Allocates `size` bytes aligned to `alignment` (must be a positive power of two)
// using the actual virtual memory address of the current bump pointer.
// Returns `nil` for `size <= 0` without advancing `offset` or consuming alignment padding,
// or if the arena is `nil`, parameters are invalid, or capacity is insufficient.
// Not thread-safe; intended for single-owner use.
bump_arena_alloc :: proc(arena: ^Bump_Arena, size: int, alignment: int = 8) -> []u8 {
	if arena == nil || size <= 0 || alignment <= 0 || (alignment & (alignment - 1)) != 0 {
		return nil
	}
	if arena.offset < 0 || arena.offset > len(arena.backing) {
		return nil
	}

	curr_addr := uintptr(raw_data(arena.backing)) + uintptr(arena.offset)
	align_mask := uintptr(alignment - 1)
	misalignment := curr_addr & align_mask
	padding := int((uintptr(alignment) - misalignment) & align_mask)

	remaining := len(arena.backing) - arena.offset
	if padding > remaining || size > remaining - padding {
		return nil
	}

	aligned_offset := arena.offset + padding
	end_offset := aligned_offset + size
	res := arena.backing[aligned_offset:end_offset]
	arena.offset = end_offset
	if arena.offset > arena.peak_used {
		arena.peak_used = arena.offset
	}
	return res
}

// Resets `arena.offset` to 0 for reuse while preserving `peak_used`.
// Not thread-safe; intended for single-owner use.
bump_arena_reset :: proc(arena: ^Bump_Arena) {
	if arena == nil {
		return
	}
	arena.offset = 0
}
