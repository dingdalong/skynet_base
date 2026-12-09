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
        local fake_driver = {
            connect = function(addr, port)
                events[#events + 1] = "driver.connect:" .. addr .. ":" .. tostring(port)
                return 42
            end,
            shutdown = function(id)
                events[#events + 1] = "driver.shutdown:" .. tostring(id)
            end,
        }
        local open_mode = "ok"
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
                if open_mode == "timeout" then
                    timers[#timers]()
                    return nil, true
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
    end)

    it("clusteragent 统一 socket.lwrite 并保留跨节点白名单拦截", function()
        local root = temp_skynet_root("clusteragent.lua", [[
            local skynet = require("skynet")
            local socket = require("skynet.socket")
            _G.__cluster_agent_test = {
                same = socket.lwrite == socket.write,
                rawcall = skynet.rawcall,
            }
        ]])
        local write_fn = function() end
        local lwrite_fn = function() end
        local fake_socket = { write = write_fn, lwrite = lwrite_fn }
        local called, trashed = 0, 0
        local scope = Scope.new({
            ["skynet.socket"] = fake_socket,
            skynet = {
                localname = function(name) return name == ".app_endpoint" and 55 or nil end,
                unpack = function(msg) return msg end,
                trash = function() trashed = trashed + 1 end,
                rawcall = function()
                    called = called + 1
                    return "ok"
                end,
                rawsend = function() end,
                tracecall = function() end,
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
