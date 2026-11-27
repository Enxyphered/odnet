package odnetlib

import "core:testing"

@(test)
test_bump_arena_virtual_address_alignment :: proc(t: ^testing.T) {
	raw: [64]u8
	// Force an unaligned starting address by slicing from an odd offset relative to an 8-byte boundary.
	base := uintptr(raw_data(raw[:]))
	start_idx := int((8 - (base & 7)) & 7) + 3 // guaranteed misaligned for 8 and 16
	backing := raw[start_idx : start_idx+32]

	arena: Bump_Arena
	bump_arena_init(&arena, backing)

	a := bump_arena_alloc(&arena, 4, 8)
	testing.expect(t, a != nil, "Expected 8-byte aligned allocation from misaligned backing to succeed")
	testing.expect_value(t, len(a), 4)
	testing.expect(t, uintptr(raw_data(a))%8 == 0, "Expected returned slice address to be 8-byte aligned")

	b := bump_arena_alloc(&arena, 8, 16)
	testing.expect(t, b != nil, "Expected 16-byte aligned allocation to succeed")
	testing.expect_value(t, len(b), 8)
	testing.expect(t, uintptr(raw_data(b))%16 == 0, "Expected returned slice address to be 16-byte aligned")
}

@(test)
test_bump_arena_near_end_of_buffer :: proc(t: ^testing.T) {
	// Create a backing slice whose start is 8-byte aligned and has length 12.
	raw: [32]u8
	base := uintptr(raw_data(raw[:]))
	aligned_start := int((8 - (base & 7)) & 7)
	backing := raw[aligned_start : aligned_start+12]

	arena: Bump_Arena
	bump_arena_init(&arena, backing)

	first := bump_arena_alloc(&arena, 6, 1)
	testing.expect(t, first != nil, "Expected initial 6-byte allocation to succeed")
	testing.expect_value(t, arena.offset, 6)

	// Remaining = 6 < (alignment - 1) = 7, yet actual padding is 2 (6 -> 8), leaving 4 bytes.
	second := bump_arena_alloc(&arena, 4, 8)
	testing.expect(t, second != nil, "Expected aligned allocation near end of buffer to succeed")
	testing.expect_value(t, len(second), 4)
	testing.expect(t, uintptr(raw_data(second))%8 == 0, "Expected near-end slice to be 8-byte aligned")
	testing.expect_value(t, arena.offset, 12)
	testing.expect_value(t, arena.peak_used, 12)

	// No space left for any further positive allocation.
	third := bump_arena_alloc(&arena, 1, 1)
	testing.expect(t, third == nil, "Expected allocation past end of buffer to return nil")
}

@(test)
test_bump_arena_zero_size_and_invalid_inputs :: proc(t: ^testing.T) {
	raw: [32]u8
	arena: Bump_Arena
	bump_arena_init(&arena, raw[:])

	first := bump_arena_alloc(&arena, 3, 1)
	testing.expect(t, first != nil, "Expected initial allocation to succeed")
	offset_before := arena.offset
	peak_before := arena.peak_used

	zero := bump_arena_alloc(&arena, 0, 16)
	testing.expect(t, zero == nil, "Expected size == 0 to return nil")
	testing.expect_value(t, arena.offset, offset_before)
	testing.expect_value(t, arena.peak_used, peak_before)

	testing.expect(t, bump_arena_alloc(nil, 4, 8) == nil, "Expected nil arena to return nil")
	testing.expect(t, bump_arena_alloc(&arena, -1, 8) == nil, "Expected negative size to return nil")
	testing.expect(t, bump_arena_alloc(&arena, 4, 0) == nil, "Expected zero alignment to return nil")
	testing.expect(t, bump_arena_alloc(&arena, 4, 6) == nil, "Expected non-power-of-two alignment to return nil")
	testing.expect_value(t, arena.offset, offset_before)

	bump_arena_reset(&arena)
	testing.expect_value(t, arena.offset, 0)
	testing.expect_value(t, arena.peak_used, peak_before)
}
