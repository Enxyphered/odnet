package odnetlib

import "core:time"

Date_Cache :: struct {
	buffer:   [30]u8,
	date_str: string,
	last_sec: i64,
}

@(rodata)
DAYS := [7]string{"Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"}
@(rodata)
MONTHS := [12]string{"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}

@(thread_local)
tl_date_cache: Date_Cache

format_two_digits :: #force_inline proc(buf: []u8, offset: int, val: int) {
	v := clamp(val, 0, 99)
	buf[offset]     = u8('0' + (v / 10) % 10)
	buf[offset + 1] = u8('0' + v % 10)
}

format_four_digits :: #force_inline proc(buf: []u8, offset: int, val: int) {
	v := clamp(val, 0, 9999)
	buf[offset]     = u8('0' + (v / 1000) % 10)
	buf[offset + 1] = u8('0' + (v / 100) % 10)
	buf[offset + 2] = u8('0' + (v / 10) % 10)
	buf[offset + 3] = u8('0' + v % 10)
}

format_http_date_time :: proc(t: time.Time, buf: []u8) -> string {
	if len(buf) < 29 do return ""

	y, m, d := time.date(t)
	w := time.weekday(t)
	h, min, s := time.clock(t)

	day_str := DAYS[int(w)]
	buf[0] = day_str[0]
	buf[1] = day_str[1]
	buf[2] = day_str[2]
	buf[3] = ','
	buf[4] = ' '

	format_two_digits(buf, 5, d)
	buf[7] = ' '

	month_str := MONTHS[int(m) - 1]
	buf[8]  = month_str[0]
	buf[9]  = month_str[1]
	buf[10] = month_str[2]
	buf[11] = ' '

	format_four_digits(buf, 12, y)
	buf[16] = ' '

	format_two_digits(buf, 17, h)
	buf[19] = ':'
	format_two_digits(buf, 20, min)
	buf[22] = ':'
	format_two_digits(buf, 23, s)
	buf[25] = ' '

	buf[26] = 'G'
	buf[27] = 'M'
	buf[28] = 'T'

	return string(buf[:29])
}

// Returns the current UTC HTTP-date string cached per thread for the current second.
// Note: the returned string aliases thread-local storage (tl_date_cache.buffer) and
// is invalidated on the next call to update_date_cache() on the same thread when the
// second rolls over; callers that need to retain it beyond immediate use must clone it.
update_date_cache :: proc() -> string {
	now := time.now()
	sec := time.to_unix_nanoseconds(now) / 1_000_000_000

	if sec != tl_date_cache.last_sec || len(tl_date_cache.date_str) == 0 {
		tl_date_cache.date_str = format_http_date_time(now, tl_date_cache.buffer[:])
		tl_date_cache.last_sec = sec
	}

	return tl_date_cache.date_str
}
