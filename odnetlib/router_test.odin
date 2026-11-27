package odnetlib

import "core:fmt"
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
		testing.expect_value(t, res.status, Status_Code.OK)
		testing.expect_value(t, string(res.body), "root")
	}

	// 2. Test /home -> should hit handle_home
	{
		req := Request{method = .GET, path = "/home"}
		res: Response
		router_dispatch(&r, &req, &res)
		testing.expect_value(t, res.status, Status_Code.OK)
		testing.expect_value(t, string(res.body), "home")
	}

	// 3. Test /other (e.g. /about, /books/123) -> should hit handle_catchall
	{
		req := Request{method = .GET, path = "/about"}
		res: Response
		router_dispatch(&r, &req, &res)
		testing.expect_value(t, res.status, Status_Code.OK)
		testing.expect_value(t, string(res.body), "catchall")
		testing.expect_value(t, req.num_params, 1)
		testing.expect_value(t, req.params[0].key, "*")
		testing.expect_value(t, req.params[0].value, "about")
	}

	{
		req := Request{method = .GET, path = "/dashboard/settings"}
		res: Response
		router_dispatch(&r, &req, &res)
		testing.expect_value(t, res.status, Status_Code.OK)
		testing.expect_value(t, string(res.body), "catchall")
		testing.expect_value(t, req.num_params, 1)
		testing.expect_value(t, req.params[0].key, "*")
		testing.expect_value(t, req.params[0].value, "dashboard/settings")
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

	// Nil handler and malformed brace patterns
	testing.expect(t, !router_add(&r, .GET, "/nil-handler", nil), "Expected nil handler to fail")
	testing.expect(t, !router_add(&r, .GET, "/users/{a}{b}", dummy_handler), "Expected malformed {a}{b} param to fail")
	testing.expect(t, !router_add(&r, .GET, "/users/{id", dummy_handler), "Expected unclosed {id param to fail")
	testing.expect(t, !router_add(&r, .GET, "/users/id}", dummy_handler), "Expected stray closing brace id} to fail")
}

@(test)
test_reverse_wildcard_and_mixed_param_collisions :: proc(t: ^testing.T) {
	// Reverse-order wildcard collision: /files/{id} then /files/*
	{
		r: Router
		router_init(&r)

		testing.expect(t, router_add(&r, .GET, "/files/{id}", dummy_handler))
		conflicting, has_conflict := router_check_collision(&r, .GET, "/files/*")
		testing.expect(t, has_conflict, "Expected /files/{id} then /files/* to collide")
		testing.expect_value(t, conflicting, "/files/{id}")
	}

	// Mixed {id} vs :userId collision
	{
		r: Router
		router_init(&r)

		testing.expect(t, router_add(&r, .GET, "/users/{id}", dummy_handler))
		conflicting, has_conflict := router_check_collision(&r, .GET, "/users/:userId")
		testing.expect(t, has_conflict, "Expected {id} and :userId on same segment to collide")
		testing.expect_value(t, conflicting, "/users/{id}")
	}
}

@(test)
test_param_rollback_on_partial_dynamic_match :: proc(t: ^testing.T) {
	r: Router
	router_init(&r)

	testing.expect(t, router_add(&r, .GET, "/users/{id}/settings", handle_users))
	testing.expect(t, router_add(&r, .GET, "/users/{userId}/profile", handle_user_post))

	{
		req := Request{method = .GET, path = "/users/42/profile"}
		res: Response
		router_dispatch(&r, &req, &res)

		testing.expect_value(t, res.status, Status_Code.OK)
		testing.expect_value(t, string(res.body), "user_post")
		testing.expect_value(t, req.num_params, 1)
		testing.expect_value(t, req.params[0].key, "userId")
		testing.expect_value(t, req.params[0].value, "42")
	}

	{
		req := Request{method = .GET, path = "/users/42/unknown"}
		res: Response
		router_dispatch(&r, &req, &res)

		testing.expect_value(t, res.status, Status_Code.Not_Found)
		testing.expect_value(t, req.num_params, 0)
	}
}

@(test)
test_router_max_routes_and_max_params_boundaries :: proc(t: ^testing.T) {
	// MAX_ROUTES boundary
	{
		defer free_all(context.temp_allocator)
		r: Router
		router_init(&r)

		for i in 0..<MAX_ROUTES {
			pattern := fmt.tprintf("/r/%d", i)
			testing.expect(t, router_add(&r, .GET, pattern, dummy_handler), "Expected route within MAX_ROUTES to succeed")
		}
		testing.expect_value(t, r.num_routes, MAX_ROUTES)
		testing.expect(t, !router_add(&r, .GET, "/r/overflow", dummy_handler), "Expected route exceeding MAX_ROUTES to fail")
	}

	// MAX_PARAMS boundary (16 params)
	{
		r: Router
		router_init(&r)

		pattern := "/{p1}/{p2}/{p3}/{p4}/{p5}/{p6}/{p7}/{p8}/{p9}/{p10}/{p11}/{p12}/{p13}/{p14}/{p15}/{p16}"
		testing.expect(t, router_add(&r, .GET, pattern, handle_item_param))

		req := Request{method = .GET, path = "/v1/v2/v3/v4/v5/v6/v7/v8/v9/v10/v11/v12/v13/v14/v15/v16"}
		res: Response
		router_dispatch(&r, &req, &res)

		testing.expect_value(t, res.status, Status_Code.OK)
		testing.expect_value(t, req.num_params, MAX_PARAMS)
		testing.expect_value(t, req.params[0].key, "p1")
		testing.expect_value(t, req.params[0].value, "v1")
		testing.expect_value(t, req.params[MAX_PARAMS-1].key, "p16")
		testing.expect_value(t, req.params[MAX_PARAMS-1].value, "v16")
	}

	// nil not_found guard in router_dispatch
	{
		r: Router
		router_init(&r)
		r.not_found = nil

		req := Request{method = .GET, path = "/missing"}
		res: Response
		router_dispatch(&r, &req, &res)
		testing.expect_value(t, res.status, Status_Code.Not_Found)
	}
}

@(test)
test_dynamic_route_shadowing_and_ambiguity :: proc(t: ^testing.T) {
	// Wildcard shadowing across param vs static prefix: /{tenant}/* and /admin/{id}
	{
		r: Router
		router_init(&r)

		testing.expect(t, router_add(&r, .GET, "/{tenant}/*", dummy_handler))
		conflicting, has_conflict := router_check_collision(&r, .GET, "/admin/{id}")
		testing.expect(t, has_conflict, "Expected /{tenant}/* to shadow /admin/{id}")
		testing.expect_value(t, conflicting, "/{tenant}/*")
	}

	// Reverse order: /admin/{id} then /{tenant}/*
	{
		r: Router
		router_init(&r)

		testing.expect(t, router_add(&r, .GET, "/admin/{id}", dummy_handler))
		conflicting, has_conflict := router_check_collision(&r, .GET, "/{tenant}/*")
		testing.expect(t, has_conflict, "Expected /{tenant}/* to conflict with /admin/{id}")
		testing.expect_value(t, conflicting, "/admin/{id}")
	}

	// Ambiguous dynamic routes with static/param crossover: /users/{id}/settings and /users/admin/{tab}
	{
		r: Router
		router_init(&r)

		testing.expect(t, router_add(&r, .GET, "/users/{id}/settings", dummy_handler))
		conflicting, has_conflict := router_check_collision(&r, .GET, "/users/admin/{tab}")
		testing.expect(t, has_conflict, "Expected /users/{id}/settings and /users/admin/{tab} to conflict")
		testing.expect_value(t, conflicting, "/users/{id}/settings")
	}

	// Non-conflicting dynamic routes (differing static segment or differing segment count)
	{
		r: Router
		router_init(&r)

		testing.expect(t, router_add(&r, .GET, "/users/{id}/settings", dummy_handler))

		_, diff_static := router_check_collision(&r, .GET, "/users/admin/profile")
		testing.expect(t, !diff_static, "Expected static route /users/admin/profile not to conflict with dynamic route")

		_, diff_len := router_check_collision(&r, .GET, "/users/admin/{tab}/extra")
		testing.expect(t, !diff_len, "Expected different segment count /users/admin/{tab}/extra not to conflict")

		_, diff_prefix := router_check_collision(&r, .GET, "/posts/admin/{tab}")
		testing.expect(t, !diff_prefix, "Expected different static prefix /posts/admin/{tab} not to conflict")
	}
}
