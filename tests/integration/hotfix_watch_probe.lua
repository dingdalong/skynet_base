local skynet = require("skynet")
local support = require("testkit.support")
local filesystem = require("agent_filesystem")

local function replace(source, needle, value)
    local first, last = source:find(needle, 1, true)
    assert(first, "找不到测试修改入口: " .. needle)
    return source:sub(1, first - 1) .. value .. source:sub(last + 1)
end

local function updated_files(summary)
    local files = {}
    for path in assert(summary:match("files=([^ ]*)"), summary):gmatch("[^,]+") do
        files[#files + 1] = path
    end
    return files
end

skynet.start(function()
    local ok, failure = xpcall(function()
        local project_root = assert(os.getenv("HOTFIX_WATCH_PROJECT_ROOT"))
        local template_root = assert(os.getenv("HOTFIX_WATCH_TEMPLATE_ROOT"))
        local logfile = assert(os.getenv("HOTFIX_WATCH_LOG"))
        local port = assert(tonumber(os.getenv("HOTFIX_WATCH_CONTROL_PORT")))
        assert(filesystem.realpath(project_root) ~= filesystem.realpath("."),
            "自动热修测试只能修改隔离副本")
        assert(filesystem.realpath(template_root) ~= filesystem.realpath("."),
            "自动热修测试不能修改仓库模板目录")

        local function log(offset) return support.read(logfile):sub((offset or 0) + 1) end
        local function offset() return #log() end
        local function save_batch(files, expected)
            local start = offset()
            for _, file in ipairs(files) do
                support.write(file[1], file[2])
            end
            support.until_true(function() return log(start):find("[hotfix_watch] reload ", 1, true) end,
                "保存源码后未自动完成热修批次")
            local batch, summaries = log(start), {}
            for line in batch:gmatch("[^\n]+") do
                if line:find("[hotfix_watch] reload ", 1, true) then summaries[#summaries + 1] = line end
            end
            support.equal(#summaries, 1, "每个批次只应输出一次节点结果")
            support.contains(summaries[1], expected or "已更新")
            support.excludes(batch, "[hotfix]")
            return summaries[1]
        end

        support.until_true(function() return log():find("监听源码", 1, true) end,
            "develop 节点未建立监听基线")

        local function call_worker(index)
            return support.console(port, string.format('call .watch_worker_%d "call"', index))
        end

        -- 初始调用，建立两实例内存状态
        support.contains(call_worker(1), "count=1 worker=WORKER_V1 helper=HELPER_V1")
        support.contains(call_worker(2), "count=1 worker=WORKER_V1 helper=HELPER_V1")

        local worker_abs = project_root .. "/src/service/watch_worker/init.lua"
        local helper_abs = project_root .. "/src/lualib/watch_helper.lua"
        local node_abs = template_root .. "/src/lualib/base/node.lua"
        local service_abs = template_root .. "/src/lualib/base/service.lua"
        local worker_rel = "src/service/watch_worker/init.lua"
        local helper_rel = "src/lualib/watch_helper.lua"
        local node_rel = "../server_template/src/lualib/base/node.lua"
        local service_rel = "../server_template/src/lualib/base/service.lua"

        local worker_src = support.read(worker_abs)
        local helper_src = support.read(helper_abs)
        local node_src = support.read(node_abs)
        local service_src = support.read(service_abs)

        -- 1. 双根同时修改（项目源码 + 模板源码）
        local worker_v2 = replace(worker_src, "WORKER_V1", "WORKER_V2")
        local helper_v2 = replace(helper_src, "HELPER_V1", "HELPER_V2")
        local node_v2 = replace(node_src, "function Node:status()",
            'function Node:status()\n    skynet.error("AUTO_NODE_V2")')
        support.same(updated_files(save_batch({
            { worker_abs, worker_v2 },
            { helper_abs, helper_v2 },
            { node_abs,   node_v2 },
        })), { node_rel, helper_rel, worker_rel })

        support.contains(call_worker(1), "count=2 worker=WORKER_V2 helper=HELPER_V2")
        support.contains(call_worker(2), "count=2 worker=WORKER_V2 helper=HELPER_V2")
        local start = offset()
        support.contains(support.console(port, 'call .main "status"'), ".watch_worker_1")
        support.until_true(function() return log(start):find("AUTO_NODE_V2", 1, true) end,
            "模板 node.lua 热修未生效")

        -- 2. 语法错误预检查失败后保留旧实现，修正后重试完整批次
        local helper_v3 = replace(helper_src, "HELPER_V1", "HELPER_V3")
        local worker_v3 = replace(worker_src, "WORKER_V1", "WORKER_V3")
        local syntax_fail = save_batch({
            { worker_abs, worker_v3 .. "\nsyntax error\n" },
            { helper_abs, helper_v3 },
        }, "预检查失败")
        support.contains(syntax_fail, worker_rel)
        support.contains(call_worker(1), "count=3 worker=WORKER_V2 helper=HELPER_V2")
        support.same(updated_files(save_batch({ { worker_abs, worker_v3 } })), { helper_rel, worker_rel })
        support.contains(call_worker(1), "count=4 worker=WORKER_V3 helper=HELPER_V3")
        support.contains(call_worker(2), "count=3 worker=WORKER_V3 helper=HELPER_V3")

        -- 3. 候选模块执行期报错后保留旧实现，修正后恢复整个批次
        local worker_v4 = replace(worker_src, "WORKER_V1", "WORKER_V4")
        local helper_v4 = replace(helper_src, "HELPER_V1", "HELPER_V4")
        local exec_fail = save_batch({
            { worker_abs, replace(worker_v4, "return Worker", 'error("AUTO_CANDIDATE_ERROR")\nreturn Worker') },
            { helper_abs, helper_v4 },
        }, "热修失败")
        support.contains(exec_fail, "AUTO_CANDIDATE_ERROR")
        support.contains(call_worker(1), "count=5 worker=WORKER_V3 helper=HELPER_V3")
        support.same(updated_files(save_batch({ { worker_abs, worker_v4 } })), { helper_rel, worker_rel })
        support.contains(call_worker(1), "count=6 worker=WORKER_V4 helper=HELPER_V4")
        support.contains(call_worker(2), "count=4 worker=WORKER_V4 helper=HELPER_V4")

        -- 4. 兼容性错误（commands 新增字段）拒绝并恢复
        local worker_v5 = replace(worker_src, "WORKER_V1", "WORKER_V5")
        local service_v2 = replace(service_src, "function Service:dispatch(session, source, command, ...)",
            'function Service:dispatch(session, source, command, ...)\n    skynet.error("AUTO_SERVICE_V2")')
        local compat_fail = save_batch({
            { service_abs, service_v2 },
            { worker_abs,  replace(worker_v5, "return Worker", 'Worker.commands.extra = "extra"\nreturn Worker') },
        }, "部分更新")
        support.same(updated_files(compat_fail), { service_rel })
        support.contains(compat_fail, "不能新增字段")
        support.contains(call_worker(1), "count=7 worker=WORKER_V4 helper=HELPER_V4")
        support.same(updated_files(save_batch({ { worker_abs, worker_v5 } })), { service_rel, worker_rel })
        start = offset()
        support.contains(call_worker(1), "count=8 worker=WORKER_V5 helper=HELPER_V4")
        support.contains(call_worker(2), "count=5 worker=WORKER_V5 helper=HELPER_V4")
        support.until_true(function() return log(start):find("AUTO_SERVICE_V2", 1, true) end,
            "模板 service.lua 恢复批次未生效")

        io.stderr:write("HOTFIX_WATCH_OK\n")
        io.stderr:flush()
    end, debug.traceback)
    if not ok then
        io.stderr:write(tostring(failure) .. "\n")
        io.stderr:flush()
    end
    os.exit(ok and 0 or 1)
end)
