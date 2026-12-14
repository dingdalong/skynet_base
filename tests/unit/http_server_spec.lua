local Scope = require("testkit.modules")
local HttpRouter = require("helper.http_router")

local has_real_cjson, real_cjson = pcall(require, "cjson.safe")

---在未编译本地 cjson.so 的开发机上提供轻量 JSON 替身；Docker Linux 下直接使用真实 cjson.safe。
---@return table
local function make_stub_cjson()
    local null_sentinel = {}
    local function encode_value(value)
        local t = type(value)
        if value == null_sentinel then
            return "null"
        elseif t == "nil" then
            return "null"
        elseif t == "boolean" then
            return value and "true" or "false"
        elseif t == "number" then
            return tostring(value)
        elseif t == "string" then
            return string.format("%q", value)
        elseif t == "table" then
            local keys = {}
            for k in pairs(value) do
                keys[#keys + 1] = k
            end
            table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
            local parts = {}
            for _, k in ipairs(keys) do
                parts[#parts + 1] = string.format("%q:%s", tostring(k), encode_value(value[k]))
            end
            return "{" .. table.concat(parts, ",") .. "}"
        end
        return nil, "unsupported type: " .. t
    end

    local function decode_stub(str)
        if str == "null" then
            return null_sentinel, nil
        elseif str == "false" then
            return false, nil
        elseif str == '{"a":1,"b":null,"nested":{"c":null,"d":"ok"}}' then
            return { a = 1, b = null_sentinel, nested = { c = null_sentinel, d = "ok" } }, nil
        elseif str == '{"level":"debug"}' then
            return { level = "debug" }, nil
        end
        return nil, "invalid json"
    end

    return {
        null = null_sentinel,
        encode = function(value)
            local ok, encoded, err = pcall(encode_value, value)
            if not ok then
                return nil, encoded
            end
            return encoded, err
        end,
        decode = decode_stub,
    }
end

local function make_runtime_mocks()
    local socket_error = setmetatable({}, { __tostring = function() return "[Socket Error]" end })
    local state = {
        accept_cb = nil,
        listen_args = nil,
        closed_fds = {},
        closed_raw_fds = {},
        shutdown_fds = {},
        started_fds = {},
        start_fail_fds = {},
        pending_forks = {},
        timeouts = {},
        responses = {},
        logs = {},
        defer_fork = false,
        ---@type (fun(readfunc: function, limit: integer): ...)?
        next_request = nil,
    }

    local skynet_mock = {
        error = function(msg)
            state.logs[#state.logs + 1] = msg
        end,
        fork = function(fn)
            if state.defer_fork then
                state.pending_forks[#state.pending_forks + 1] = fn
            else
                fn()
            end
        end,
        timeout = function(ticks, fn)
            local entry = { ticks = ticks, fn = fn }
            state.timeouts[#state.timeouts + 1] = entry
        end,
    }

    local socket_mock = {
        listen = function(host, port)
            state.listen_args = { host = host, port = port }
            return 1000, host, port == 0 and 18080 or port
        end,
        start = function(fd, cb)
            if cb then
                state.accept_cb = cb
                return fd
            end
            if state.start_fail_fds[fd] then
                return nil, "connect_failed"
            end
            state.started_fds[#state.started_fds + 1] = fd
            return fd
        end,
        close = function(fd)
            state.closed_fds[#state.closed_fds + 1] = fd
        end,
        close_fd = function(fd)
            state.closed_raw_fds[#state.closed_raw_fds + 1] = fd
        end,
        shutdown = function(fd)
            state.shutdown_fds[#state.shutdown_fds + 1] = fd
        end,
    }

    local sockethelper_mock = {
        socket_error = socket_error,
        readfunc = function(fd)
            return function() return fd end
        end,
        writefunc = function(fd)
            return function() return fd end
        end,
    }

    local httpd_mock = {
        read_request = function(readfunc, limit)
            local fn = assert(state.next_request, "missing next_request stub")
            return fn(readfunc, limit)
        end,
        write_response = function(_, status, body, headers)
            state.responses[#state.responses + 1] = {
                status = status,
                body = body,
                headers = headers,
            }
            return true
        end,
    }

    return state, {
        skynet = skynet_mock,
        socket = socket_mock,
        sockethelper = sockethelper_mock,
        httpd = httpd_mock,
    }
end

describe("helper.http_server", function()
    local scope
    local HttpServer
    local json_mod

    before_each(function()
        json_mod = has_real_cjson and real_cjson or make_stub_cjson()
        scope = Scope.new({
            ["helper.http_server"] = false,
            ["log"] = false,
            ["cjson.safe"] = json_mod,
            skynet = { error = function() end },
        })
        HttpServer = require("helper.http_server")
    end)

    after_each(function()
        scope:restore()
    end)

    it("提供 json_response、text_response 与归一化 cjson.null 的 decode_json", function()
        local jres = HttpServer.json_response(201, { ok = true })
        assert.are.equal(201, jres.status)
        assert.are.equal("application/json; charset=utf-8", jres.headers["Content-Type"])
        assert.matches('"ok":true', jres.body)

        local tres = HttpServer.text_response(200, "metric_up 1\n", "text/plain; version=0.0.4")
        assert.are.equal(200, tres.status)
        assert.are.equal("text/plain; version=0.0.4", tres.headers["Content-Type"])
        assert.are.equal("metric_up 1\n", tres.body)

        local decoded, err = HttpServer.decode_json('{"a":1,"b":null,"nested":{"c":null,"d":"ok"}}')
        assert.is_nil(err)
        assert.same({ a = 1, nested = { d = "ok" } }, decoded)

        local top_null, top_err = HttpServer.decode_json("null")
        assert.is_nil(top_null)
        assert.is_nil(top_err)

        local false_val, false_err = HttpServer.decode_json("false")
        assert.is_false(false_val)
        assert.is_nil(false_err)

        local empty_val, empty_err = HttpServer.decode_json("")
        assert.is_nil(empty_val)
        assert.are.equal("empty_body", empty_err)

        local bad_val, bad_err = HttpServer.decode_json("{not-json")
        assert.is_nil(bad_val)
        assert.is_truthy(bad_err)
    end)

    it("暴露完整原始请求字段供签名校验，并始终发送 Connection: close 且去重 Content-Length", function()
        local state, deps = make_runtime_mocks()
        local captured_req
        local router = HttpRouter:new()
        router:post("/ops/items/:id", function(req)
            captured_req = req
            return HttpServer.json_response(200, { id = req.params.id }, {
                ["connection"] = "keep-alive",
                ["Content-Length"] = "999",
                ["X-Custom"] = "ok",
            })
        end)

        local server = HttpServer:new({
            port = 0,
            router = router,
            deps = deps,
        })
        local listen_fd, listen_addr, listen_port = server:start()
        assert.are.equal(1000, listen_fd)
        assert.are.equal("127.0.0.1", listen_addr)
        assert.are.equal(18080, listen_port)

        state.next_request = function(_, limit)
            assert.are.equal(1024 * 1024, limit)
            return 200, "/ops/items/a%20b+c?tag=one+two&x=1", "POST", {
                ["content-length"] = "17",
                ["x-sig"] = "abc",
            }, '{"level":"debug"}'
        end

        state.accept_cb(11, "127.0.0.1:50001")

        assert.are.equal("POST", captured_req.method)
        assert.are.equal("/ops/items/a%20b+c?tag=one+two&x=1", captured_req.raw_url)
        assert.are.equal("/ops/items/a%20b+c", captured_req.path)
        assert.are.equal("tag=one+two&x=1", captured_req.raw_query)
        assert.same({ tag = "one two", x = "1" }, captured_req.query)
        assert.same({ id = "a b+c" }, captured_req.params)
        assert.are.equal('{"level":"debug"}', captured_req.body)
        assert.are.equal("127.0.0.1:50001", captured_req.remote_addr)

        assert.are.equal(1, #state.responses)
        local res = state.responses[1]
        assert.are.equal(200, res.status)
        assert.are.equal("close", res.headers["Connection"])
        assert.is_nil(res.headers["connection"])
        assert.is_nil(res.headers["Content-Length"])
        assert.are.equal("ok", res.headers["X-Custom"])
        assert.same({ 11 }, state.closed_fds)
        assert.are.equal(0, server:active_connections())
    end)

    it("支持元组返回值、直接回调处理器、404、405 Allow 头与 500 异常兜底", function()
        local state, deps = make_runtime_mocks()
        local router = HttpRouter:new()
        router:get("/tuple", function()
            return 200, "plain-ok", { ["Content-Type"] = "text/plain" }
        end)
        router:get("/boom", function()
            error("secret stack info")
        end)

        local server = HttpServer:new({ port = 8081, router = router, deps = deps })
        server:start()

        -- 元组返回
        state.next_request = function()
            return 200, "/tuple", "GET", {}, ""
        end
        state.accept_cb(21, "127.0.0.1:1")
        assert.are.equal(200, state.responses[1].status)
        assert.are.equal("plain-ok", state.responses[1].body)
        assert.are.equal("close", state.responses[1].headers["Connection"])

        -- 405 Method Not Allowed
        state.next_request = function()
            return 200, "/tuple", "POST", {}, ""
        end
        state.accept_cb(22, "127.0.0.1:2")
        assert.are.equal(405, state.responses[2].status)
        assert.are.equal("GET", state.responses[2].headers["Allow"])

        -- 404 Not Found
        state.next_request = function()
            return 200, "/missing", "GET", {}, ""
        end
        state.accept_cb(23, "127.0.0.1:3")
        assert.are.equal(404, state.responses[3].status)

        -- 500 不向客户端泄漏内部堆栈
        state.next_request = function()
            return 200, "/boom", "GET", {}, ""
        end
        state.accept_cb(24, "127.0.0.1:4")
        assert.are.equal(500, state.responses[4].status)
        assert.is_nil(state.responses[4].body:find("secret stack info", 1, true))

        -- 直接 handler 回调并校验非法路径转义
        local cb_server = HttpServer:new({
            port = 8082,
            handler = function(req)
                return HttpServer.text_response(200, req.path)
            end,
            deps = deps,
        })
        cb_server:start()
        state.next_request = function()
            return 200, "/bad/%ZZ", "GET", {}, ""
        end
        state.accept_cb(25, "127.0.0.1:5")
        assert.are.equal(400, state.responses[5].status)
    end)

    it("严格校验 Content-Length、重复头、Transfer-Encoding 冲突与 max_body_bytes", function()
        local state, deps = make_runtime_mocks()
        local router = HttpRouter:new()
        router:post("/upload", function()
            return HttpServer.text_response(200, "ok")
        end)

        local server = HttpServer:new({
            port = 8083,
            router = router,
            max_body_bytes = 8,
            deps = deps,
        })
        server:start()

        local bad_cases = {
            { name = "duplicate Content-Length",   headers = { ["content-length"] = { "2", "4" } },                           body = "hi",        expected = 400 },
            { name = "negative Content-Length",    headers = { ["content-length"] = "-1" },                                   body = "",          expected = 400 },
            { name = "non-numeric Content-Length", headers = { ["content-length"] = "abc" },                                  body = "",          expected = 400 },
            { name = "float Content-Length",       headers = { ["content-length"] = "2.5" },                                  body = "",          expected = 400 },
            { name = "signed Content-Length",      headers = { ["content-length"] = "+2" },                                   body = "hi",        expected = 400 },
            { name = "hex Content-Length",         headers = { ["content-length"] = "0x4" },                                  body = "1234",      expected = 400 },
            { name = "TE + CL conflict",           headers = { ["transfer-encoding"] = "chunked", ["content-length"] = "2" }, body = "hi",        expected = 400 },
            { name = "CL exceeds limit",           headers = { ["content-length"] = "9" },                                    body = "123456789", expected = 413 },
            { name = "body exceeds limit",         headers = {},                                                              body = "123456789", expected = 413 },
        }

        for idx, case in ipairs(bad_cases) do
            state.next_request = function()
                return 200, "/upload", "POST", case.headers, case.body
            end
            state.accept_cb(30 + idx, "127.0.0.1:1")
            assert.are.equal(case.expected, state.responses[idx].status, "case failed: " .. case.name)
            assert.are.equal("close", state.responses[idx].headers["Connection"])
        end

        -- httpd 直接返回 413 / parse error / socket_error
        state.next_request = function() return 413 end
        state.accept_cb(50, "127.0.0.1:1")
        assert.are.equal(413, state.responses[#state.responses].status)

        local count_before = #state.responses
        state.next_request = function() return nil, deps.sockethelper.socket_error end
        state.accept_cb(51, "127.0.0.1:1")
        assert.are.equal(count_before, #state.responses)

        state.next_request = function() return nil, "bad request line" end
        state.accept_cb(52, "127.0.0.1:1")
        assert.are.equal(400, state.responses[#state.responses].status)
    end)

    it("超出 max_connections 或关服后使用 socket.close_fd 拒绝未 start 连接", function()
        local state, deps = make_runtime_mocks()
        state.defer_fork = true
        local router = HttpRouter:new()
        router:get("/ok", function() return HttpServer.text_response(200, "ok") end)

        local server = HttpServer:new({
            port = 8084,
            router = router,
            max_connections = 2,
            deps = deps,
        })
        server:start()

        state.accept_cb(61, "127.0.0.1:1")
        state.accept_cb(62, "127.0.0.1:2")
        state.accept_cb(63, "127.0.0.1:3") -- 超限

        assert.are.equal(2, server:active_connections())
        assert.same({ 63 }, state.closed_raw_fds)
        assert.same({}, state.closed_fds)

        -- 关服时释放未 start 的 pending 连接，并拒绝后续新连接
        server:close()
        assert.are.equal(0, server:active_connections())
        assert.same({ 1000 }, state.closed_fds)
        assert.are.equal(3, #state.closed_raw_fds)

        -- 已排队的 fork 协程随后执行应安全空转，不再重复关 fd 或 start
        for _, fn in ipairs(state.pending_forks) do
            fn()
        end
        assert.same({}, state.started_fds)

        state.accept_cb(64, "127.0.0.1:4")
        assert.are.equal(64, state.closed_raw_fds[#state.closed_raw_fds])
    end)

    it("读超时通过 socket.shutdown 唤醒并由单一 <close> 守卫关闭，请求完成后超时回调无副作用", function()
        local state, deps = make_runtime_mocks()
        local router = HttpRouter:new()
        router:get("/slow", function() return HttpServer.text_response(200, "ok") end)

        local server = HttpServer:new({
            port = 8085,
            router = router,
            read_timeout_sec = 2,
            deps = deps,
        })
        server:start()

        -- 模拟读阻塞期间超时触发
        state.next_request = function()
            assert.are.equal(1, #state.timeouts)
            assert.are.equal(200, state.timeouts[1].ticks)
            state.timeouts[1].fn()
            return nil, deps.sockethelper.socket_error
        end
        state.accept_cb(71, "127.0.0.1:1")

        assert.same({ 71 }, state.shutdown_fds)
        assert.same({ 71 }, state.closed_fds)
        assert.are.equal(0, #state.responses)
        assert.are.equal(0, server:active_connections())

        -- 模拟请求正常完成后再触发过期超时回调，绝不能误杀已复用 fd
        state.shutdown_fds = {}
        state.closed_fds = {}
        state.timeouts = {}
        state.next_request = function()
            return 200, "/slow", "GET", {}, ""
        end
        state.accept_cb(72, "127.0.0.1:2")
        assert.are.equal(1, #state.responses)
        assert.same({ 72 }, state.closed_fds)

        state.timeouts[1].fn()
        assert.same({}, state.shutdown_fds)
    end)

    it("server:close 对已 start 的活跃连接仅调用 socket.shutdown，并安全处理 socket.start 失败", function()
        local state, deps = make_runtime_mocks()
        local router = HttpRouter:new()
        router:get("/hold", function() return HttpServer.text_response(200, "ok") end)

        local server = HttpServer:new({
            port = 8086,
            router = router,
            read_timeout_sec = 0,
            deps = deps,
        })
        server:start()

        -- socket.start 失败时正确回收计数且不重复 close
        state.start_fail_fds[80] = true
        state.accept_cb(80, "127.0.0.1:1")
        assert.are.equal(0, server:active_connections())
        assert.same({}, state.closed_fds)
        assert.same({}, state.closed_raw_fds)

        -- 连接处于已 start 读取中时调用 server:close()
        state.next_request = function()
            assert.are.equal(1, server:active_connections())
            server:close()
            assert.same({ 1000 }, state.closed_fds)
            assert.same({ 81 }, state.shutdown_fds)
            return nil, deps.sockethelper.socket_error
        end
        state.accept_cb(81, "127.0.0.1:2")
        assert.same({ 1000, 81 }, state.closed_fds)
        assert.are.equal(0, server:active_connections())
    end)

    it("server:close 在 socket.start 让出期间触发时走 shutdown 且不重复扣减 active_count", function()
        local state, deps = make_runtime_mocks()
        local router = HttpRouter:new()
        router:get("/ok", function() return HttpServer.text_response(200, "ok") end)

        -- 场景 A：socket.start 让出期间 server:close()，随后 socket.start 返回 fd
        local server_a = HttpServer:new({ port = 8087, router = router, read_timeout_sec = 0, deps = deps })
        server_a:start()

        local orig_start = deps.socket.start
        local start_co
        deps.skynet.fork = function(fn)
            start_co = coroutine.create(fn)
            local ok, err = coroutine.resume(start_co)
            assert.is_true(ok, tostring(err))
        end
        deps.socket.start = function(fd, cb)
            if cb then
                return orig_start(fd, cb)
            end
            return coroutine.yield("in_start", fd)
        end

        state.accept_cb(91, "127.0.0.1:1")
        assert.are.equal(1, server_a:active_connections())
        assert.are.equal("starting", server_a.active_fds[91])

        server_a:close()
        assert.same({}, state.closed_raw_fds)
        assert.same({ 91 }, state.shutdown_fds)
        assert.are.equal(1, server_a:active_connections())

        local ok_a, err_a = coroutine.resume(start_co, 91)
        assert.is_true(ok_a, tostring(err_a))
        assert.same({ 1000, 91 }, state.closed_fds)
        assert.same({}, state.closed_raw_fds)
        assert.are.equal(0, server_a:active_connections())

        -- 场景 B：socket.start 让出期间 server:close()，随后 socket.start 返回 nil（已由驱动断开）
        state.closed_fds = {}
        state.closed_raw_fds = {}
        state.shutdown_fds = {}
        local server_b = HttpServer:new({ port = 8088, router = router, read_timeout_sec = 0, deps = deps })
        server_b:start()

        state.accept_cb(92, "127.0.0.1:2")
        assert.are.equal(1, server_b:active_connections())
        server_b:close()
        assert.same({}, state.closed_raw_fds)
        assert.same({ 92 }, state.shutdown_fds)

        local ok_b, err_b = coroutine.resume(start_co, nil)
        assert.is_true(ok_b, tostring(err_b))
        assert.same({ 1000 }, state.closed_fds)
        assert.same({}, state.closed_raw_fds)
        assert.are.equal(0, server_b:active_connections())
    end)

    it("监听 socket.start 让出期间触发 close 不提前关闭未就绪 fd，恢复后安全关闭并报错", function()
        local state, deps = make_runtime_mocks()
        local router = HttpRouter:new()
        router:get("/ok", function() return HttpServer.text_response(200, "ok") end)

        deps.socket.start = function(fd, cb)
            state.accept_cb = cb
            return coroutine.yield("listen_starting", fd)
        end

        local server = HttpServer:new({ port = 8089, router = router, deps = deps })
        local start_co = coroutine.create(function()
            return server:start()
        end)

        local ok1, tag, yielded_fd = coroutine.resume(start_co)
        assert.is_true(ok1)
        assert.are.equal("listen_starting", tag)
        assert.are.equal(1000, yielded_fd)
        -- socket.start 尚未完成前不得提前暴露 listen_fd 或标记 started，避免并发 close 触发 Skynet 死锁
        assert.is_nil(server.listen_fd)
        assert.is_false(server.started)

        server:close()
        assert.is_true(server.closed)
        assert.same({}, state.closed_fds)

        -- 恢复 socket.start 后应立即检测 self.closed 并关闭 fd
        local ok2, err2 = coroutine.resume(start_co, 1000)
        assert.is_false(ok2)
        assert.matches("HttpServer 启动期间已关闭", tostring(err2))
        assert.same({ 1000 }, state.closed_fds)
        assert.same({}, state.closed_raw_fds)
        assert.is_nil(server.listen_fd)
        assert.is_false(server.started)
        assert.is_nil(server.listen_addr)
        assert.is_nil(server.listen_port)

        -- 场景 B：socket.start 失败（返回 nil）时通过 close_fd 关闭未入池的 fd，不误调 socket.close
        local state_fail, deps_fail = make_runtime_mocks()
        deps_fail.socket.start = function()
            return nil, "bind_start_failed"
        end
        local server_fail = HttpServer:new({ port = 8090, router = router, deps = deps_fail })
        local ok_fail, err_fail = pcall(server_fail.start, server_fail)
        assert.is_false(ok_fail)
        assert.matches("bind_start_failed", tostring(err_fail))
        assert.same({}, state_fail.closed_fds)
        assert.same({ 1000 }, state_fail.closed_raw_fds)
        assert.is_nil(server_fail.listen_fd)
        assert.is_false(server_fail.started)

        -- 场景 C：socket.listen 让出期间触发 close，经 close_unstarted_fd 清理并在 close_fd 抛出时回退 socket.close
        local state_listen, deps_listen = make_runtime_mocks()
        deps_listen.socket.listen = function(host, port)
            return coroutine.yield("listening", host, port)
        end
        deps_listen.socket.close_fd = function()
            error("Use socket.close instead")
        end
        local server_listen = HttpServer:new({ port = 8091, router = router, deps = deps_listen })
        local listen_co = coroutine.create(function()
            return server_listen:start()
        end)
        local ok_l1, tag_l1 = coroutine.resume(listen_co)
        assert.is_true(ok_l1)
        assert.are.equal("listening", tag_l1)
        server_listen:close()
        local ok_l2, err_l2 = coroutine.resume(listen_co, 1000, "127.0.0.1", 8091)
        assert.is_false(ok_l2)
        assert.matches("HttpServer 启动期间已关闭", tostring(err_l2))
        assert.same({ 1000 }, state_listen.closed_fds)
        assert.is_nil(server_listen.listen_fd)
        assert.is_false(server_listen.started)
    end)

    it("拒绝无效构造参数", function()
        local router = HttpRouter:new()
        assert.has_error(function() HttpServer:new("bad") end)
        assert.has_error(function() HttpServer:new({ port = -1, router = router }) end)
        assert.has_error(function() HttpServer:new({ port = 70000, router = router }) end)
        assert.has_error(function() HttpServer:new({ port = 8080 }) end)
        assert.has_error(function() HttpServer:new({ port = 8080, router = router, max_body_bytes = -1 }) end)
        assert.has_error(function() HttpServer:new({ port = 8080, router = router, max_connections = 0 }) end)
        assert.has_error(function() HttpServer:new({ port = 8080, router = router, read_timeout_sec = -1 }) end)
        assert.has_error(function() HttpServer:new({ port = 8080, router = router, read_timeout_sec = math.huge }) end)
        assert.has_error(function() HttpServer:new({ port = 8080, router = router, read_timeout_sec = 0 / 0 }) end)
    end)

    it("读请求抛异常时通过 <close> 清理 reading 标志，超时任务不会误关复用的 FD（B-12）", function()
        local state, deps = make_runtime_mocks()
        local router = HttpRouter:new()
        router:get("/healthz", function()
            return 200, "ok"
        end)
        deps.httpd.read_request = function()
            error("malformed_read_crash", 0)
        end

        local server = HttpServer:new({
            port = 8095,
            router = router,
            read_timeout_sec = 2,
            deps = deps,
        })
        server:start()

        -- 接受一个连接并触发 read_request 异常
        local ok_handle, err_handle = pcall(function()
            state.accept_cb(42, "127.0.0.1:50001")
        end)
        assert.is_false(ok_handle)
        assert.matches("malformed_read_crash", tostring(err_handle))
        -- 连接已被释放且活跃计数归零
        assert.are.equal(0, server:active_connections())
        assert.same({ 42 }, state.closed_fds)

        -- 触发当时挂起的读超时回调：reading 已在异常退出时清零，绝不得再对可能已复用的 FD 42 调用 socket.shutdown
        assert.are.equal(1, #state.timeouts)
        state.timeouts[1].fn()
        assert.same({}, state.shutdown_fds)

        server:close()
    end)
end)
