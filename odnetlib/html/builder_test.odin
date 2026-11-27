package odnet_html

import "core:strings"
import "core:testing"
import http "../"

@(test)
test_escape_html :: proc(t: ^testing.T) {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)

	escape_html(&b, "<script>alert(\"XSS & 'hello'\");</script>")
	result := strings.to_string(b)
	expected := "&lt;script&gt;alert(&quot;XSS &amp; &#39;hello&#39;&quot;);&lt;/script&gt;"

	testing.expect_value(t, result, expected)

	// Edge cases: empty string, pre-escaped entities, multi-byte UTF-8
	strings.builder_reset(&b)
	escape_html(&b, "")
	testing.expect_value(t, strings.to_string(b), "")

	strings.builder_reset(&b)
	escape_html(&b, "&amp;")
	testing.expect_value(t, strings.to_string(b), "&amp;amp;")

	strings.builder_reset(&b)
	escape_html(&b, "héllo 🌍 & <world>")
	testing.expect_value(t, strings.to_string(b), "héllo 🌍 &amp; &lt;world&gt;")
}

@(test)
test_escape_string :: proc(t: ^testing.T) {
	res := escape_string("Safe String 123")
	defer delete(res)
	testing.expect_value(t, res, "Safe String 123")

	defer free_all(context.temp_allocator)
	escaped := escape_string("<div class=\"box\">&'hi'</div>", context.temp_allocator)
	testing.expect_value(t, escaped, "&lt;div class=&quot;box&quot;&gt;&amp;&#39;hi&#39;&lt;/div&gt;")

	testing.expect_value(t, escape_string(""), "")
	escape_html(nil, "ignored")
	write_raw(nil, "ignored")
	write_escaped(nil, "ignored")
	testing.expect_value(t, escape_string("", context.temp_allocator), "")
	testing.expect_value(t, escape_string("&amp;", context.temp_allocator), "&amp;amp;")
	testing.expect_value(t, escape_string("café 🚀 \"ok\"", context.temp_allocator), "café 🚀 &quot;ok&quot;")
}

@(test)
test_write_raw_and_escaped :: proc(t: ^testing.T) {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)

	write_raw(&b, "<p>")
	write_escaped(&b, "a < b & c > d \"e\" 'f'")
	write_raw(&b, "</p>")

	testing.expect_value(t, strings.to_string(b), "<p>a &lt; b &amp; c &gt; d &quot;e&quot; &#39;f&#39;</p>")
}

@(test)
test_response_set_html :: proc(t: ^testing.T) {
	res: http.Response
	http.response_init(&res)
	res.status = http.Status_Code(0)

	response_set_html(&res, "<h1>Hello</h1>")
	testing.expect_value(t, res.status, http.Status_Code.OK)
	testing.expect_value(t, res.content_type, "text/html; charset=utf-8")
	testing.expect_value(t, string(res.body), "<h1>Hello</h1>")

	// Preserve non-zero status code
	res_created: http.Response
	http.response_init(&res_created)
	res_created.status = http.Status_Code.Created

	response_set_html(&res_created, "<p>Created</p>")
	testing.expect_value(t, res_created.status, http.Status_Code.Created)
	testing.expect_value(t, res_created.content_type, "text/html; charset=utf-8")
	testing.expect_value(t, string(res_created.body), "<p>Created</p>")
}
