local HttpRouter = require("helper.http_router")

describe("helper.http_router", function()
    describe("decode_component", function()
        it("安全解码合法百分号转义并在路径模式下保留 + 原义", function()
            assert.are.equal("hello+world 100%", HttpRouter.decode_component("hello+world%20100%25"))
            assert.are.equal("中文/测试", HttpRouter.decode_component("%E4%B8%AD%E6%96%87%2F%E6%B5%8B%E8%AF%95"))
            assert.are.equal("%20", HttpRouter.decode_component("%2520"))
            assert.are.equal("plain", HttpRouter.decode_component("plain"))
        end)

        it("query 模式将 + 视为空格并保留 %2B 为字面 +", function()
            assert.are.equal("a b+c", HttpRouter.decode_component("a+b%2Bc", true))
            assert.are.equal("hello world", HttpRouter.decode_component("hello+world", true))
        end)

        it("遇到非法或截断百分号转义返回 nil 与 invalid_escape 而不崩溃", function()
            local cases = { "%ZZ", "%2G", "%", "%A", "ok%1", "%-1", "%+1", "% 1", "%%20" }
            for _, raw in ipairs(cases) do
                local decoded, err = HttpRouter.decode_component(raw)
                assert.is_nil(decoded)
                assert.are.equal("invalid_escape", err)
            end
        end)
    end)

    describe("parse_query", function()
        it("解析空查询串、常规键值、标志位、等号值与重复键数组", function()
            assert.same({}, HttpRouter.parse_query(nil))
            assert.same({}, HttpRouter.parse_query(""))
            assert.same({
                a = "1",
                msg = "hello world+ok",
                flag = "",
                token = "abc=def==",
                tag = { "x", "y", "z" },
            }, HttpRouter.parse_query("&a=1&&msg=hello+world%2Bok&flag&token=abc=def==&tag=x&tag=y&tag=z&"))
        end)

        it("query 键或值包含非法百分号转义时返回 nil 与 invalid_escape", function()
            local q1, err1 = HttpRouter.parse_query("a=%ZZ")
            assert.is_nil(q1)
            assert.are.equal("invalid_escape", err1)

            local q2, err2 = HttpRouter.parse_query("%2=1")
            assert.is_nil(q2)
            assert.are.equal("invalid_escape", err2)
        end)
    end)

    describe("routing", function()
        it("支持静态路由、动态 :param 路由、方法便捷注册与静态优先匹配", function()
            local router = HttpRouter:new()
            local root_fn = function() return "root" end
            local health_fn = function() return "health" end
            local me_fn = function() return "me" end
            local get_user_fn = function() return "get_user" end
            local post_user_fn = function() return "post_user" end
            local put_item_fn = function() return "put_item" end
            local del_item_fn = function() return "del_item" end

            assert.are.equal(router, router:get("/", root_fn))
            router:get("/healthz", health_fn)
                :get("/users/me", me_fn)
                :get("/users/:id", get_user_fn)
                :post("/users/:id", post_user_fn)
                :put("/orgs/:org_id/items/:item_id", put_item_fn)
                :delete("/orgs/:org_id/items/:item_id", del_item_fn)

            local fn, params = router:match("get", "/")
            assert.are.equal(root_fn, fn)
            assert.same({}, params)

            fn, params = router:match("GET", "/healthz")
            assert.are.equal(health_fn, fn)
            assert.same({}, params)

            -- 静态路由优先于动态 :id 路由
            fn, params = router:match("GET", "/users/me")
            assert.are.equal(me_fn, fn)
            assert.same({}, params)

            -- 同路径不同方法仍能落到匹配的动态路由
            fn, params = router:match("POST", "/users/me")
            assert.are.equal(post_user_fn, fn)
            assert.same({ id = "me" }, params)

            fn, params = router:match("PUT", "/orgs/alpha/items/42")
            assert.are.equal(put_item_fn, fn)
            assert.same({ org_id = "alpha", item_id = "42" }, params)

            fn, params = router:match("DELETE", "/orgs/alpha/items/42")
            assert.are.equal(del_item_fn, fn)
            assert.same({ org_id = "alpha", item_id = "42" }, params)
        end)

        it("正确处理路径中的百分号编码、%2F 与字面 +，并拒绝非法转义", function()
            local router = HttpRouter:new()
            local health_fn = function() end
            local static_nested_fn = function() end
            local dyn_fn = function() end

            router:get("/healthz", health_fn)
                :get("/users/a/b", static_nested_fn)
                :get("/users/:id", dyn_fn)

            local fn, params = router:match("GET", "/health%7A")
            assert.are.equal(health_fn, fn)
            assert.same({}, params)

            fn, params = router:match("GET", "/users/alice%20smith")
            assert.are.equal(dyn_fn, fn)
            assert.same({ id = "alice smith" }, params)

            fn, params = router:match("GET", "/users/alice+smith")
            assert.are.equal(dyn_fn, fn)
            assert.same({ id = "alice+smith" }, params)

            -- %2F 留在单段参数内，不误命中 /users/a/b
            fn, params = router:match("GET", "/users/a%2Fb")
            assert.are.equal(dyn_fn, fn)
            assert.same({ id = "a/b" }, params)

            local bad_fn, bad_params, status, detail = router:match("GET", "/users/%ZZ")
            assert.is_nil(bad_fn)
            assert.is_nil(bad_params)
            assert.are.equal(400, status)
            assert.are.equal("invalid_escape", detail)
        end)

        it("严格区分 404 与 405 Method Not Allowed 并返回排序后的 Allow 列表", function()
            local router = HttpRouter:new()
            router:post("/users/me", function() end)
                :get("/users/:id", function() end)
                :put("/users/:id", function() end)

            local fn, params, status, allow = router:match("GET", "/missing")
            assert.is_nil(fn)
            assert.is_nil(params)
            assert.are.equal(404, status)
            assert.is_nil(allow)

            -- 空段不匹配 :id
            fn, params, status = router:match("GET", "/users/")
            assert.is_nil(fn)
            assert.is_nil(params)
            assert.are.equal(404, status)

            -- 非 / 开头路径返回 404
            fn, params, status = router:match("GET", "relative")
            assert.is_nil(fn)
            assert.is_nil(params)
            assert.are.equal(404, status)

            -- /users/me 合并静态 POST 与动态 GET/PUT
            fn, params, status, allow = router:match("DELETE", "/users/me")
            assert.is_nil(fn)
            assert.is_nil(params)
            assert.are.equal(405, status)
            assert.same({ "GET", "POST", "PUT" }, allow)
        end)

        it("拒绝非法路由模板和重复路由注册", function()
            local router = HttpRouter:new()
            local noop = function() end
            router:get("/healthz", noop)
            router:get("/users/:id", noop)

            assert.has_error(function() router:get("/healthz", noop) end)
            assert.has_error(function() router:get("/users/:id", noop) end)
            assert.has_error(function() router:add("", "/a", noop) end)
            assert.has_error(function() router:get("no-slash", noop) end)
            assert.has_error(function() router:get("/with?query=1", noop) end)
            assert.has_error(function() router:get("/bad/:123", noop) end)
            assert.has_error(function() router:get("/dup/:id/:id", noop) end)
            assert.has_error(function()
                ---@diagnostic disable-next-line: param-type-mismatch
                router:get("/bad", "not-a-fn")
            end)
        end)
    end)
end)
