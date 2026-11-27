package odnetlib

import "core:testing"

dummy_handler :: proc(req: ^Request, res: ^Response) {}

@(test)
test_duplicate_static_routes :: proc(t: ^testing.T) {
	r: Router
	router_init(&r)

	router_add(&r, .GET, "/plaintext", dummy_handler)

	conflicting, has_conflict := router_check_collision(&r, .GET, "/plaintext")
	testing.expect(t, has_conflict, "Expected duplicate static route to be detected")
	testing.expect_value(t, conflicting, "/plaintext")
}

@(test)
test_duplicate_dynamic_routes :: proc(t: ^testing.T) {
	r: Router
	router_init(&r)

	router_add(&r, .GET, "/books/{shortId}/delete", dummy_handler)

	conflicting, has_conflict := router_check_collision(&r, .GET, "/books/{bookId}/delete")
	testing.expect(t, has_conflict, "Expected dynamic route collision between {shortId} and {bookId}")
	testing.expect_value(t, conflicting, "/books/{shortId}/delete")
}

@(test)
test_different_methods_do_not_collide :: proc(t: ^testing.T) {
	r: Router
	router_init(&r)

	router_add(&r, .GET, "/books/{id}", dummy_handler)

	_, has_conflict := router_check_collision(&r, .DELETE, "/books/{id}")
	testing.expect(t, !has_conflict, "Expected GET and DELETE routes on same path not to collide")
}

@(test)
test_static_override_does_not_collide :: proc(t: ^testing.T) {
	r: Router
	router_init(&r)

	router_add(&r, .GET, "/books/{shortId}/delete", dummy_handler)

	_, has_conflict := router_check_collision(&r, .GET, "/books/admin/delete")
	testing.expect(t, !has_conflict, "Expected specific static override not to collide with generic dynamic pattern")
}

handle_root :: proc(req: ^Request, res: ^Response) {
	response_set_body_string(res, "root")
}

handle_home :: proc(req: ^Request, res: ^Response) {
	response_set_body_string(res, "home")
}

handle_catchall :: proc(req: ^Request, res: ^Response) {
	response_set_body_string(res, "catchall")
}

@(test)
test_wildcard_fallback_behavior :: proc(t: ^testing.T) {
	r: Router
	router_init(&r)

	// User defines / and /home and then /*
	router_add(&r, .GET, "/", handle_root)
	router_add(&r, .GET, "/home", handle_home)
	router_add(&r, .GET, "/*", handle_catchall)

	// 1. Test / -> should hit handle_root
	{
		req := Request{method = .GET, path = "/"}
		res: Response
		router_dispatch(&r, &req, &res)
		testing.expect_value(t, string(res.body), "root")
	}

	// 2. Test /home -> should hit handle_home
	{
		req := Request{method = .GET, path = "/home"}
		res: Response
		router_dispatch(&r, &req, &res)
		testing.expect_value(t, string(res.body), "home")
	}

	// 3. Test /other (e.g. /about, /books/123) -> should hit handle_catchall
	{
		req := Request{method = .GET, path = "/about"}
		res: Response
		router_dispatch(&r, &req, &res)
		testing.expect_value(t, string(res.body), "catchall")
	}

	{
		req := Request{method = .GET, path = "/dashboard/settings"}
		res: Response
		router_dispatch(&r, &req, &res)
		testing.expect_value(t, string(res.body), "catchall")
	}
}

handle_user_post :: proc(req: ^Request, res: ^Response) {
	response_set_body_string(res, "user_post")
}

handle_static_override :: proc(req: ^Request, res: ^Response) {
	response_set_body_string(res, "static_override")
}

handle_dynamic_book :: proc(req: ^Request, res: ^Response) {
	response_set_body_string(res, "dynamic_book")
}

handle_users :: proc(req: ^Request, res: ^Response) {
	response_set_body_string(res, "users")
}

handle_posts :: proc(req: ^Request, res: ^Response) {
	response_set_body_string(res, "posts")
}

handle_item_param :: proc(req: ^Request, res: ^Response) {
	response_set_body_string(res, "item_param")
}

@(test)
test_dispatch_param_extraction :: proc(t: ^testing.T) {
	r: Router
	router_init(&r)

	testing.expect(t, router_add(&r, .GET, "/users/{id}/posts/:postId", handle_user_post))

	req := Request{method = .GET, path = "/users/42/posts/hello-world"}
	res: Response
	router_dispatch(&r, &req, &res)

	testing.expect_value(t, res.status, Status_Code.OK)
	testing.expect_value(t, string(res.body), "user_post")
	testing.expect_value(t, req.num_params, 2)
	testing.expect_value(t, req.params[0].key, "id")
	testing.expect_value(t, req.params[0].value, "42")
	testing.expect_value(t, req.params[1].key, "postId")
	testing.expect_value(t, req.params[1].value, "hello-world")
}

@(test)
test_dispatch_not_found_and_method_not_allowed :: proc(t: ^testing.T) {
	r: Router
	router_init(&r)

	testing.expect(t, router_add(&r, .GET, "/items", handle_users))
	testing.expect(t, router_add(&r, .POST, "/items/{id}", handle_item_param))

	{
		req := Request{method = .GET, path = "/does-not-exist"}
		res: Response
		router_dispatch(&r, &req, &res)
		testing.expect_value(t, res.status, Status_Code.Not_Found)
	}

	{
		req := Request{method = .DELETE, path = "/items"}
		res: Response
		router_dispatch(&r, &req, &res)
		testing.expect_value(t, res.status, Status_Code.Method_Not_Allowed)
	}

	{
		req := Request{method = .GET, path = "/items/123"}
		res: Response
		router_dispatch(&r, &req, &res)
		testing.expect_value(t, res.status, Status_Code.Method_Not_Allowed)
	}
}

@(test)
test_dispatch_static_override_priority :: proc(t: ^testing.T) {
	r: Router
	router_init(&r)

	testing.expect(t, router_add(&r, .GET, "/books/{id}", handle_dynamic_book))
	testing.expect(t, router_add(&r, .GET, "/books/new", handle_static_override))

	{
		req := Request{method = .GET, path = "/books/new"}
		res: Response
		router_dispatch(&r, &req, &res)
		testing.expect_value(t, res.status, Status_Code.OK)
		testing.expect_value(t, string(res.body), "static_override")
	}

	{
		req := Request{method = .GET, path = "/books/99"}
		res: Response
		router_dispatch(&r, &req, &res)
		testing.expect_value(t, res.status, Status_Code.OK)
		testing.expect_value(t, string(res.body), "dynamic_book")
		testing.expect_value(t, req.num_params, 1)
		testing.expect_value(t, req.params[0].value, "99")
	}
}

@(test)
test_dispatch_trailing_slash_consistency :: proc(t: ^testing.T) {
	r: Router
	router_init(&r)

	testing.expect(t, router_add(&r, .GET, "/users", handle_users))
	testing.expect(t, router_add(&r, .GET, "/posts/", handle_posts))
	testing.expect(t, router_add(&r, .GET, "/items/{id}/", handle_item_param))

	for path in ([]string{"/users", "/users/", "//users//"}) {
		req := Request{method = .GET, path = path}
		res: Response
		router_dispatch(&r, &req, &res)
		testing.expect_value(t, res.status, Status_Code.OK)
		testing.expect_value(t, string(res.body), "users")
	}

	for path in ([]string{"/posts", "/posts/"}) {
		req := Request{method = .GET, path = path}
		res: Response
		router_dispatch(&r, &req, &res)
		testing.expect_value(t, res.status, Status_Code.OK)
		testing.expect_value(t, string(res.body), "posts")
	}

	for path in ([]string{"/items/7", "/items/7/", "/items//7/"}) {
		req := Request{method = .GET, path = path}
		res: Response
		router_dispatch(&r, &req, &res)
		testing.expect_value(t, res.status, Status_Code.OK)
		testing.expect_value(t, string(res.body), "item_param")
		testing.expect_value(t, req.num_params, 1)
		testing.expect_value(t, req.params[0].key, "id")
		testing.expect_value(t, req.params[0].value, "7")
	}
}

@(test)
test_router_add_validation_and_limits :: proc(t: ^testing.T) {
	r: Router
	router_init(&r)

	testing.expect(t, !router_add(&r, .GET, "/users/{}", dummy_handler), "Expected empty {} param to fail")
	testing.expect(t, !router_add(&r, .GET, "/users/:", dummy_handler), "Expected empty : param to fail")
	testing.expect(t, !router_add(&r, .GET, "/*/edit", dummy_handler), "Expected non-terminal wildcard to fail")

	too_many := "/1/2/3/4/5/6/7/8/9/10/11/12/13/14/15/16/17"
	testing.expect(t, !router_add(&r, .GET, too_many, dummy_handler), "Expected > MAX_SEGMENTS to fail")

	exact_max := "/1/2/3/4/5/6/7/8/9/10/11/12/13/14/15/16"
	testing.expect(t, router_add(&r, .GET, exact_max, dummy_handler), "Expected == MAX_SEGMENTS to succeed")

	// Wildcard shadowing detection
	testing.expect(t, router_add(&r, .GET, "/files/*", dummy_handler))
	_, shadows_param := router_check_collision(&r, .GET, "/files/{id}")
	testing.expect(t, shadows_param, "Expected /files/* to shadow /files/{id}")

	_, shadows_deeper := router_check_collision(&r, .GET, "/files/{id}/edit")
	testing.expect(t, shadows_deeper, "Expected /files/* to shadow /files/{id}/edit")

	_, static_ok := router_check_collision(&r, .GET, "/files/logo.png")
	testing.expect(t, !static_ok, "Expected static override /files/logo.png not to collide with /files/*")
}
