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

    it("clustersender 在加载上游前将 socket.lwrite 统一指向 socket.write", function()
        local root = temp_skynet_root("clustersender.lua", [[
            local socket = require("skynet.socket")
            _G.__cluster_sender_test = { same = socket.lwrite == socket.write, args = { ... } }
        ]])
        local write_fn = function() end
        local lwrite_fn = function() end
        local fake_socket = { write = write_fn, lwrite = lwrite_fn }
        local scope = Scope.new({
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
end)
