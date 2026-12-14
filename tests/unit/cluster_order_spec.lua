local Scope = require("testkit.modules")

describe("cluster 大小包同优先级保序包装器", function()
    local function temp_skynet_root(script_name, content)
        local dir = os.tmpname()
        os.remove(dir)
        assert(require("lfs").mkdir(dir))
        assert(require("lfs").mkdir(dir .. "/service"))
        local path = dir .. "/service/" .. script_name
        local file <close> = assert(io.open(path, "w"))
        assert(file:write(content))
        assert(file:flush())
        return dir
    end

    it("clustersender 统一大小包写优先级，并为关闭强制断开与建连超时兜底", function()
        local root = temp_skynet_root("clustersender.lua", [[
            local socket = require("skynet.socket")
            _G.__cluster_sender_test = { same = socket.lwrite == socket.write, args = { ... } }
        ]])
        local write_fn = function() end
        local lwrite_fn = function() end
        local events = {}
        local timers = {}
        local open_mode = "ok"
        local fake_driver = {
            connect = function(addr, port)
                events[#events + 1] = "driver.connect:" .. addr .. ":" .. tostring(port)
                if open_mode == "connect_neg1" then
                    return -1
                end
                return 42
            end,
            shutdown = function(id)
                events[#events + 1] = "driver.shutdown:" .. tostring(id)
            end,
        }
        local fake_socket = {
            write = write_fn,
            lwrite = lwrite_fn,
            shutdown = function(id)
                events[#events + 1] = "socket.shutdown:" .. tostring(id)
            end,
            close = function(id)
                events[#events + 1] = "socket.close:" .. tostring(id)
                return true
            end,
            open = function(addr, port)
                local id = fake_driver.connect(addr, port)
                if open_mode == "connect_neg1" then
                    return nil, "reserve failed"
                end
                if open_mode == "timeout" then
                    timers[#timers]()
                    return nil, true
                end
                if open_mode == "timeout_race_connected" then
                    timers[#timers]()
                    return id, nil
                end
                if open_mode == "error" then
                    error("socket is not closed")
                end
                return id, nil
            end,
        }
        local scope = Scope.new({
            skynet = {
                timeout = function(_, fn)
                    timers[#timers + 1] = fn
                end,
            },
            ["skynet.socketdriver"] = fake_driver,
            ["skynet.socket"] = fake_socket,
            ["etc.cfg"] = { runtime = { skynet_root = root .. "/" } },
        })
        finally(function()
            _G.__cluster_sender_test = nil
            scope:restore()
            os.remove(root .. "/service/clustersender.lua")
            require("lfs").rmdir(root .. "/service")
            require("lfs").rmdir(root)
        end)

        assert(loadfile("src/clustersender.lua"))("peer", "self", "127.0.0.1", "18082")
        assert.are.equal(write_fn, fake_socket.lwrite)
        assert.is_true(_G.__cluster_sender_test.same)
        assert.same({ "peer", "self", "127.0.0.1", "18082" }, _G.__cluster_sender_test.args)

        -- close 先 shutdown 再 close
        assert.is_true(fake_socket.close(9))
        assert.same({ "socket.shutdown:9", "socket.close:9" }, events)

        -- 正常建连成功后，超时回调不再误杀 fd
        events = {}
        timers = {}
        open_mode = "ok"
        local id, err = fake_socket.open("127.0.0.1", 18081)
        assert.are.equal(42, id)
        assert.is_nil(err)
        assert.are.equal(1, #timers)
        timers[1]()
        assert.same({ "driver.connect:127.0.0.1:18081" }, events)

        -- 建连超时时调用 driver.shutdown 并返回 connect timeout
        events = {}
        timers = {}
        open_mode = "timeout"
        local id2, err2 = fake_socket.open("127.0.0.1", 18081)
        assert.is_nil(id2)
        assert.are.equal("connect timeout", err2)
        assert.same({ "driver.connect:127.0.0.1:18081", "driver.shutdown:42" }, events)

        -- 建连超时与 CONNECT 竞争：定时器已先触发 shutdown，但 orig_open 仍返回 fd 时，必须关闭该 fd 并返回超时（B-13）
        events = {}
        timers = {}
        open_mode = "timeout_race_connected"
        local id3, err3 = fake_socket.open("127.0.0.1", 18081)
        assert.is_nil(id3)
        assert.are.equal("connect timeout", err3)
        assert.same({
            "driver.connect:127.0.0.1:18081",
            "driver.shutdown:42",
            "socket.shutdown:42",
            "socket.close:42",
        }, events)

        -- orig_open 抛错时，必须清理建连令牌，后续过期定时器不得误杀 fd（B-13）
        events = {}
        timers = {}
        open_mode = "error"
        assert.error_matches(function()
            fake_socket.open("127.0.0.1", 18081)
        end, "socket is not closed")
        assert.are.equal(1, #timers)
        timers[1]()
        assert.same({ "driver.connect:127.0.0.1:18081" }, events)

        -- driver.connect 在 socket.open 外直接调用或返回 -1 时，不挂载悬空超时定时器（B-13）
        events = {}
        timers = {}
        assert.are.equal(42, fake_driver.connect("127.0.0.1", 18081))
        assert.are.equal(0, #timers)

        events = {}
        timers = {}
        open_mode = "connect_neg1"
        local id4, err4 = fake_socket.open("127.0.0.1", 18081)
        assert.is_nil(id4)
        assert.are.equal("reserve failed", err4)
        assert.are.equal(0, #timers)
    end)

    it("clusteragent 统一 socket.lwrite 并保留跨节点白名单拦截", function()
        local root = temp_skynet_root("clusteragent.lua", [[
            local skynet = require("skynet")
            local socket = require("skynet.socket")
            _G.__cluster_agent_test = {
                same = socket.lwrite == socket.write,
                rawcall = skynet.rawcall,
                rawsend = skynet.rawsend,
                tracecall = skynet.tracecall,
            }
        ]])
        local write_fn = function() end
        local lwrite_fn = function() end
        local fake_socket = { write = write_fn, lwrite = lwrite_fn }
        local called, sent, traced, trashed = 0, 0, 0, 0
        local last_trashed = nil
        local scope = Scope.new({
            ["skynet.socket"] = fake_socket,
            skynet = {
                localname = function(name) return name == ".app_endpoint" and 55 or nil end,
                unpack = function(msg)
                    if msg == "CORRUPT_PAYLOAD" then
                        error("Invalid serialize stream")
                    end
                    return msg
                end,
                trash = function(msg, sz)
                    trashed = trashed + 1
                    last_trashed = { msg = msg, sz = sz }
                end,
                rawcall = function()
                    called = called + 1
                    return "ok"
                end,
                rawsend = function()
                    sent = sent + 1
                end,
                tracecall = function()
                    traced = traced + 1
                    return "traced"
                end,
            },
            ["etc.cfg"] = {
                runtime = { skynet_root = root .. "/" },
                cluster = {
                    auth = "allowlist",
                    exposed = {
                        [".app_endpoint"] = { commands = { request = true } },
                    },
                },
            },
        })
        finally(function()
            _G.__cluster_agent_test = nil
            scope:restore()
            os.remove(root .. "/service/clusteragent.lua")
            require("lfs").rmdir(root .. "/service")
            require("lfs").rmdir(root)
        end)

        assert(loadfile("src/clusteragent.lua"))(1, 2, 3)
        assert.are.equal(write_fn, fake_socket.lwrite)
        assert.is_true(_G.__cluster_agent_test.same)
        assert.are.equal("ok", _G.__cluster_agent_test.rawcall(55, "lua", "request", 7))
        assert.are.equal(1, called)
        assert.has_error(function()
            _G.__cluster_agent_test.rawcall(55, "lua", "disconnect", 10)
        end)
        assert.are.equal(1, trashed)

        -- 解包抛异常时也必须释放消息缓冲，不得泄漏 C 内存（B-13）
        assert.error_matches(function()
            _G.__cluster_agent_test.rawcall(55, "lua", "CORRUPT_PAYLOAD", 19)
        end, "Invalid serialize stream")
        assert.are.equal(2, trashed)
        assert.same({ msg = "CORRUPT_PAYLOAD", sz = 19 }, last_trashed)
        assert.are.equal(1, called)

        assert.error_matches(function()
            _G.__cluster_agent_test.rawsend(55, "lua", "CORRUPT_PAYLOAD", 23)
        end, "Invalid serialize stream")
        assert.are.equal(3, trashed)
        assert.same({ msg = "CORRUPT_PAYLOAD", sz = 23 }, last_trashed)
        assert.are.equal(0, sent)

        assert.error_matches(function()
            _G.__cluster_agent_test.tracecall("tag-1", 55, "lua", "CORRUPT_PAYLOAD", 29)
        end, "Invalid serialize stream")
        assert.are.equal(4, trashed)
        assert.same({ msg = "CORRUPT_PAYLOAD", sz = 29 }, last_trashed)
        assert.are.equal(0, traced)
    end)

    it("clusteragent 在 auth=none 时直通原生 skynet（零拆包开销）并拒绝缺失 auth 或混配 exposed", function()
        local root = temp_skynet_root("clusteragent.lua", [[
            local skynet = require("skynet")
            local socket = require("skynet.socket")
            _G.__cluster_agent_none = {
                same = socket.lwrite == socket.write,
                rawcall = skynet.rawcall,
            }
        ]])
        local write_fn = function() end
        local lwrite_fn = function() end
        local fake_socket = { write = write_fn, lwrite = lwrite_fn }
        local rawcall_fn = function() return "direct" end
        local unpacked = 0
        local fake_skynet = {
            unpack = function()
                unpacked = unpacked + 1
                return "x"
            end,
            rawcall = rawcall_fn,
        }
        local scope = Scope.new({
            ["skynet.socket"] = fake_socket,
            skynet = fake_skynet,
            ["etc.cfg"] = {
                runtime = { skynet_root = root .. "/" },
                cluster = { auth = "none" },
            },
        })
        finally(function()
            _G.__cluster_agent_none = nil
            scope:restore()
            os.remove(root .. "/service/clusteragent.lua")
            require("lfs").rmdir(root .. "/service")
            require("lfs").rmdir(root)
        end)

        assert(loadfile("src/clusteragent.lua"))(1, 2, 3)
        assert.are.equal(write_fn, fake_socket.lwrite)
        assert.is_true(_G.__cluster_agent_none.same)
        assert.are.equal(rawcall_fn, _G.__cluster_agent_none.rawcall)
        assert.are.equal("direct", _G.__cluster_agent_none.rawcall(55, "lua", "any", 1))
        assert.are.equal(0, unpacked)

        package.loaded["etc.cfg"] = {
            runtime = { skynet_root = root .. "/" },
            cluster = {},
        }
        assert.error_matches(function() assert(loadfile("src/clusteragent.lua"))() end, "cluster.auth")

        package.loaded["etc.cfg"] = {
            runtime = { skynet_root = root .. "/" },
            cluster = { auth = "none", exposed = {} },
        }
        assert.error_matches(function() assert(loadfile("src/clusteragent.lua"))() end, "禁止配置 cluster.exposed")
    end)
end)
