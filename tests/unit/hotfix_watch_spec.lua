local lfs = require("lfs")
local Scope = require("testkit.modules")

local function mkdir(path)
    local current = ""
    for part in path:gmatch("[^/]+") do
        current = current .. "/" .. part
        if not lfs.symlinkattributes(current, "mode") then
            assert(lfs.mkdir(current))
        end
    end
end

local function write(path, content)
    mkdir(path:match("^(.*)/[^/]+$"))
    local handle = assert(io.open(path, "wb"))
    assert(handle:write(content))
    handle:close()
end

local function remove_tree(path)
    local mode = lfs.symlinkattributes(path, "mode")
    if mode == "directory" then
        for entry in lfs.dir(path) do
            if entry ~= "." and entry ~= ".." then
                remove_tree(path .. "/" .. entry)
            end
        end
        assert(lfs.rmdir(path))
    elseif mode then
        assert(os.remove(path))
    end
end

describe("hotfix_watch", function()
    local scope, root, extra_root, node, watch, logs, requests_sent, responses, cache_clears, waiting

    before_each(function()
        root = os.tmpname()
        os.remove(root)
        mkdir(root)
        extra_root = os.tmpname()
        os.remove(extra_root)
        mkdir(extra_root)
        logs, requests_sent, responses, cache_clears, waiting = {}, {}, {}, 0, {}
        for _, path in ipairs({
            "main.lua",
            "lualib/base/rpc.lua",
            "lualib/base/hotfix.lua",
            "lualib/base/preload.lua",
            "lualib/luaext/table.lua",
            "lualib/helper/hotfix_watch.lua",
            "lualib/example/init.lua",
            "service/worker/init.lua",
            "service/agent/init.lua",
            "service/agent/agent.lua",
            "service/database/base.lua",
        }) do
            write(root .. "/" .. path, "return { version = 1 }")
        end
        scope = Scope.new({
            ["helper.hotfix_watch"] = false,
            hotfix = false,
            log = false,
            ["skynet.debug"] = { reg_debugcmd = function() end },
            ["skynet.codecache"] = {
                clear = function()
                    cache_clears = cache_clears + 1
                end,
            },
            skynet = {
                error = function(message) logs[#logs + 1] = message end,
                self = function() return 1 end,
                wait = function(co)
                    waiting[co] = true
                    coroutine.yield()
                end,
                wakeup = function(co)
                    if waiting[co] then
                        waiting[co] = nil
                        assert(coroutine.resume(co))
                    end
                end,
                request = function()
                    local batch = {}
                    return {
                        add = function(_, request) batch[#batch + 1] = request end,
                        select = function(_, timeout)
                            assert.are.equal(300, timeout)
                            requests_sent[#requests_sent + 1] = batch
                            local index = 0
                            return function()
                                index = index + 1
                                local request = batch[index]
                                if not request then return end
                                local responder = responses[request[1]]
                                if type(responder) == "function" then
                                    return request, responder(request)
                                end
                                if responder ~= nil then
                                    return request, responder
                                end
                                return request, { true, nil, { updated = request[4], skipped = {} } }
                            end
                        end,
                    }
                end,
            },
        })
        node = {
            state = "running",
            shutdown_started = false,
            services = {
                { name = ".worker_1", address = 11, ready = true },
                { name = ".worker_2", address = 12, ready = true },
                { name = ".starting", address = 13, ready = false },
                { name = ".closed",   address = 14, ready = true, closed = true },
            },
        }
        watch = require("helper.hotfix_watch"):new(node, root)
    end)

    after_each(function()
        scope:restore()
        remove_tree(root)
        remove_tree(extra_root)
    end)

    it("映射 init.lua、子模块与 base 模块名，统一清一次 codecache 并广播热修", function()
        local paths = {
            root .. "/lualib/base/rpc.lua",
            root .. "/lualib/example/init.lua",
            root .. "/service/worker/init.lua",
            root .. "/service/agent/init.lua",
            root .. "/service/agent/agent.lua",
            root .. "/service/database/base.lua",
        }
        local status, summary = watch:apply(paths)
        assert.are.equal("ok", status)
        assert.matches("^已生效 files=", summary)
        assert.are.equal(1, cache_clears)
        assert.are.equal(1, #requests_sent)
        assert.are.equal(3, #requests_sent[1])
        local expected_modules = { "agent", "agent.agent", "database.base", "example", "rpc", "worker" }
        for index, address in ipairs({ 1, 11, 12 }) do
            local req = requests_sent[1][index]
            assert.are.equal(address, req[1])
            assert.are.equal("debug", req[2])
            assert.are.equal("HOTFIX", req[3])
            assert.same(expected_modules, req[4])
            assert.same({ skip_cache_clear = true }, req[5])
        end
    end)

    it("拒绝不支持热修的文件、启动初始化模块和路径穿越", function()
        for _, bad in ipairs({
            root .. "/main.lua",
            root .. "/lualib/base/hotfix.lua",
            root .. "/lualib/base/preload.lua",
            root .. "/lualib/luaext/table.lua",
            root .. "/lualib/helper/hotfix_watch.lua",
            root .. "/lualib/missing.lua",
            root .. "/../outside.lua",
        }) do
            local status, summary = watch:apply({ bad })
            assert.are.equal("rejected", status)
            assert.matches("^不支持热修 files=", summary)
        end
        assert.are.equal(0, cache_clears)
        assert.are.equal(0, #requests_sent)
    end)

    it("编译预检拦截语法错误，不清缓存也不向任何服务派发", function()
        local bad = root .. "/service/worker/init.lua"
        write(bad, "return function(")
        local status, summary = watch:apply({ bad, root .. "/lualib/base/rpc.lua" })
        assert.are.equal("rejected", status)
        assert.matches("预检查失败", summary)
        assert.are.equal(0, cache_clears)
        assert.are.equal(0, #requests_sent)
    end)

    it("支持多根目录，仅底座根启用 lualib/base 短名并拦截模块名冲突", function()
        write(extra_root .. "/service/custom/init.lua", "return { version = 1 }")
        write(extra_root .. "/lualib/base/rpc.lua", "return { version = 2 }")
        write(extra_root .. "/lualib/rpc.lua", "return { version = 3 }")
        local dual = require("helper.hotfix_watch"):new(node, { extra_root, root })

        local status = dual:apply({
            extra_root .. "/service/custom/init.lua",
            extra_root .. "/lualib/base/rpc.lua",
            root .. "/lualib/base/rpc.lua",
        })
        assert.are.equal("ok", status)
        assert.same({ "base.rpc", "custom", "rpc" }, requests_sent[1][1][4])

        local conflict_status, conflict_summary = dual:apply({
            extra_root .. "/lualib/rpc.lua",
            root .. "/lualib/base/rpc.lua",
        })
        assert.are.equal("rejected", conflict_status)
        assert.matches("热修模块名冲突", conflict_summary)
    end)

    it("部分服务失败时返回 failed 并区分部分更新与热修失败", function()
        responses[11] = { false, "boom\ntraceback" }
        responses[1] = { true, nil, { updated = {}, skipped = { "rpc" } } }
        responses[12] = { true, nil, { updated = { "rpc" }, skipped = {} } }
        local status, summary = watch:apply({ root .. "/lualib/base/rpc.lua" })
        assert.are.equal("failed", status)
        assert.matches("^部分更新 files=" .. root:gsub("%p", "%%%1") .. "/lualib/base/rpc%.lua errors=%.worker_1: boom$",
            summary)

        responses[12] = { false, "timeout" }
        local fail_status, fail_summary = watch:apply({ root .. "/lualib/base/rpc.lua" })
        assert.are.equal("failed", fail_status)
        assert.matches("^热修失败 files= errors=%.worker_1: boom; %.worker_2: timeout$", fail_summary)
    end)

    it("关闭时等待正在进行的热修完成，之后拒绝新请求", function()
        responses[11] = function(req)
            coroutine.yield("in_flight")
            return { true, nil, { updated = req[4], skipped = {} } }
        end
        local apply_status
        local runner = coroutine.create(function()
            apply_status = watch:apply({ root .. "/lualib/base/rpc.lua" })
        end)
        local closed = false
        local closer = coroutine.create(function()
            watch:close()
            closed = true
        end)
        assert.same({ true, "in_flight" }, { coroutine.resume(runner) })
        assert.is_true(coroutine.resume(closer))
        assert.is_false(closed)
        assert.is_true(coroutine.resume(runner))
        assert.are.equal("ok", apply_status)
        assert.is_true(closed)
        assert.are.equal("rejected", watch:apply({ root .. "/lualib/base/rpc.lua" }))
    end)

    it("构建期脚本 check_modules.lua 按 etc/config 仅对底座根应用 base 短名并拦截冲突", function()
        local base_dir = extra_root .. "/base"
        local plat_dir = extra_root .. "/platform"
        local app_dir = extra_root .. "/app"
        local common_enum = extra_root .. "/common/enum"
        local repo_base = assert(lfs.currentdir())
        write(base_dir .. "/src/lualib/base/rpc.lua", "return {}")
        write(plat_dir .. "/src/lualib/base/rpc.lua", "return {}")
        write(app_dir .. "/src/service/custom/init.lua", "return {}")
        write(common_enum .. "/error_code.lua", "return {}")
        write(app_dir .. "/etc/config", string.format(
            "base_root = %q\nextra_layers = %q\nextra_lua_path = %q\ninclude %q\n",
            base_dir .. "/",
            plat_dir .. "/",
            common_enum .. "/?.lua;",
            repo_base .. "/etc/config.path"
        ))

        local chunk = assert(loadfile(repo_base .. "/deploy/check_modules.lua", "t"))
        local saved_cwd = assert(lfs.currentdir())
        finally(function() assert(lfs.chdir(saved_cwd)) end)
        assert(lfs.chdir(app_dir))

        assert.has_no_error(function() chunk() end)

        write(plat_dir .. "/src/lualib/rpc.lua", "return {}")
        local ok, err = pcall(chunk)
        assert.is_false(ok)
        assert.matches("模块名冲突", tostring(err))
        os.remove(plat_dir .. "/src/lualib/rpc.lua")

        write(app_dir .. "/src/lualib/error_code.lua", "return {}")
        local ok_flat, err_flat = pcall(chunk)
        assert.is_false(ok_flat)
        assert.matches("模块名冲突", tostring(err_flat))
    end)

    it("默认从 etc.cfg.runtime 读取 layer_roots 与 base_root 构建三层监控", function()
        local base_dir = extra_root .. "/base"
        local plat_dir = extra_root .. "/platform"
        local app_dir = extra_root .. "/app"
        write(base_dir .. "/src/lualib/base/rpc.lua", "return {}")
        write(plat_dir .. "/src/lualib/platform/helper.lua", "return {}")
        write(app_dir .. "/src/lualib/local_mod.lua", "return {}")
        local saved_cfg = package.loaded["etc.cfg"]
        finally(function() package.loaded["etc.cfg"] = saved_cfg end)
        package.loaded["etc.cfg"] = {
            runtime = {
                base_root = base_dir .. "/",
                layer_roots = app_dir .. "/;" .. plat_dir .. "/;" .. base_dir .. "/",
            },
        }
        local HotfixWatch = require("helper.hotfix_watch")
        local three_watch = HotfixWatch:new(node)
        assert.same({
            { path = app_dir .. "/src",  is_base = false },
            { path = plat_dir .. "/src", is_base = false },
            { path = base_dir .. "/src", is_base = true },
        }, three_watch.roots)
        responses[1] = { true, nil, { updated = { "platform.helper" }, skipped = {} } }
        responses[11] = { true, nil, { updated = { "platform.helper" }, skipped = {} } }
        responses[12] = { true, nil, { updated = { "platform.helper" }, skipped = {} } }
        local status, summary = three_watch:apply({ plat_dir .. "/src/lualib/platform/helper.lua" })
        assert.are.equal("ok", status, summary)
        -- 验证前导 ./ 路径在相对根下同样被规范化匹配
        local rel_watch = HotfixWatch:new(node, {
            { path = "./src", is_base = true },
        })
        assert.are.equal("src", rel_watch.roots[1].path)
    end)
end)
