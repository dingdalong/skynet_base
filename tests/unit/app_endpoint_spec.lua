local Scope = require("testkit.modules")
local error_code = require("error_code")

describe("app_endpoint 直推通知与排空", function()
    local scope, endpoint, published, batches, reloads, forked, logs, sender_co, now_ticks, fail_publish, center_fail

    before_each(function()
        published, batches, reloads, forked, logs = {}, {}, {}, {}, {}
        sender_co, now_ticks, fail_publish, center_fail = nil, 100, false, false
        scope = Scope.new({
            ["app_endpoint"] = false,
            log = {
                info = function() end,
                failure = function(_, tag, detail) logs[#logs + 1] = { tag = tag, detail = detail } end,
            },
            ["etc.cfg"] = {
                application = { key = "app-secret" },
            },
            ["helper.node_version"] = { read = function() return "1.0.0" end },
            ["network.protocol"] = {
                new = function()
                    return {
                        init = function() end,
                        validate = function() end,
                        decode_body = function(_, body) return body, {} end,
                        encode_body = function(_, name, args) return name .. ":" .. tostring(args.v) end,
                    }
                end,
            },
            ["skynet.crypt"] = {
                randomkey = function() return "12345678" end,
                hexencode = function() return "gen-1" end,
            },
            ["skynet.cluster"] = {
                register = function() end,
                reload = function(cfg) reloads[#reloads + 1] = cfg end,
                proxy = function(node, name)
                    if node == "center" then
                        if center_fail then error("center unavailable") end
                        return 70
                    end
                    if node == "gateway" and name == "@gateway" then return 80 end
                end,
            },
            skynet = {
                now = function() return now_ticks end,
                sleep = function(ticks) now_ticks = now_ticks + ticks end,
                uniqueservice = function() return 60 end,
                call = function() return 61 end,
                fork = function(fn)
                    local co = coroutine.create(fn)
                    forked[#forked + 1] = co
                end,
                wait = function() coroutine.yield("wait") end,
                wakeup = function(co)
                    if co == sender_co and coroutine.status(co) == "suspended" then
                        coroutine.resume(co)
                    end
                end,
            },
            rpc = {
                call = function(_, command)
                    if command == "register" then return error_code.succ, true, "127.0.0.1:18082" end
                    return error_code.succ
                end,
                call_timeout = function(_, address, command, app, gen, key, items)
                    assert.are.equal(80, address)
                    assert.are.equal("publish_batch", command)
                    if fail_publish then return error_code.call_fail end
                    batches[#batches + 1] = #items
                    for _, item in ipairs(items) do
                        published[#published + 1] = {
                            app = app,
                            gen = gen,
                            key = key,
                            user = item.username,
                            body = item.body,
                        }
                    end
                    return error_code.succ, true
                end,
                call_no_timeout = function(_, command, identity, name, args)
                    if command == "drain" then return error_code.succ, true end
                    if command == "handle_request" then
                        return error_code.succ, { v = identity.username .. ":" .. name, args = args }
                    end
                    return error_code.succ
                end,
                send = function() return error_code.succ end,
            },
        })
        endpoint = require("app_endpoint"):new()
        endpoint:init({ app = "echo", port = 20001, workers = { 10 } })
        sender_co = forked[1]
        assert.same({ true, "wait" }, { coroutine.resume(sender_co) })
    end)

    after_each(function()
        endpoint:close()
        scope:restore()
    end)

    it("publish 只入有界队列，队满丢最旧且不阻塞业务协程；网关就绪后独立协程直推", function()
        for index = 1, 4100 do
            endpoint:publish({ source = 10 }, "alice", "EchoNtf", { v = index })
        end
        assert.are.equal(4096, endpoint.last - endpoint.first + 1)
        assert.are.equal("EchoNtf:5", endpoint.queue[endpoint.first].body)
        assert.are.equal("EchoNtf:4100", endpoint.queue[endpoint.last].body)

        endpoint:_set_gateway("127.0.0.1:18082")
        assert.are.equal(4096, #published)
        assert.are.equal(128, #batches)
        assert.are.equal(32, batches[1])
        assert.are.equal("EchoNtf:5", published[1].body)
        assert.are.equal("EchoNtf:4100", published[4096].body)
        assert.are.equal("app-secret", published[1].key)
        assert.are.equal("gen-1", published[1].gen)
    end)

    it("request 仅按用户身份路由至工作服务，排空期间静默返回 server_busy 不抛异常", function()
        local reply = endpoint:request({}, "app-secret", "gen-1", { username = "alice", user_id = "u1" }, "EchoReq")
        assert.are.equal("EchoRes:alice:EchoReq", reply)
        endpoint.draining = true
        local drained_reply, err_code = endpoint:request(
            {}, "app-secret", "gen-1", { username = "alice", user_id = "u1" }, "EchoReq"
        )
        assert.is_nil(drained_reply)
        assert.are.equal(error_code.server_busy, err_code)
    end)

    it("单批载荷超过 192 KiB 时自动拆批，避免单次集群消息过大", function()
        endpoint:publish({ source = 10 }, "alice", "EchoNtf", { v = string.rep("a", 120 * 1024) })
        endpoint:publish({ source = 10 }, "alice", "EchoNtf", { v = string.rep("b", 120 * 1024) })
        endpoint:_set_gateway("127.0.0.1:18082")
        assert.are.equal(2, #published)
        assert.same({ 1, 1 }, batches)
    end)

    it("Gateway 推送失败后重置代理，下次心跳恢复后继续推送且 drain 推完队列", function()
        endpoint:_set_gateway("127.0.0.1:18082")
        fail_publish = true
        endpoint:publish({ source = 10 }, "alice", "EchoNtf", { v = 1 })
        assert.is_nil(endpoint.gateway)
        assert.same({ gateway = false }, reloads[#reloads])

        fail_publish = false
        endpoint:publish({ source = 10 }, "alice", "EchoNtf", { v = 2 })
        assert.are.equal(0, #published)
        endpoint:_set_gateway("127.0.0.1:18082")
        assert.are.equal(1, #published)
        assert.are.equal("EchoNtf:2", published[1].body)

        assert.is_true(endpoint:drain({}, "app-secret", "gen-1"))
        assert.is_true(endpoint.drained)
    end)

    it("center 代理首次不可用时在心跳循环惰性重试，且 _reset_gateway 不误清已切换的新地址", function()
        center_fail = true
        endpoint:_heartbeat_once()
        assert.is_nil(endpoint.center)
        assert.is_true(#logs >= 1)

        center_fail = false
        endpoint:_heartbeat_once()
        assert.are.equal(70, endpoint.center)
        assert.are.equal("127.0.0.1:18082", endpoint.gateway_endpoint)

        endpoint:_reset_gateway("127.0.0.1:19999")
        assert.are.equal("127.0.0.1:18082", endpoint.gateway_endpoint)
        assert.are.equal(80, endpoint.gateway)
    end)
end)
