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
    for path in assert(summary:match("files=([^ \r\n]*)"), summary):gmatch("[^,]+") do
        files[#files + 1] = path
    end
    return files
end

skynet.start(function()
    local ok, failure = xpcall(function()
        local project_root = assert(os.getenv("HOTFIX_WATCH_PROJECT_ROOT"))
        local template_root = assert(os.getenv("HOTFIX_WATCH_TEMPLATE_ROOT"))
        local control_dir = assert(os.getenv("HOTFIX_WATCH_CONTROL_DIR"))
        local logfile = assert(os.getenv("HOTFIX_WATCH_LOG"))
        local port = assert(tonumber(os.getenv("HOTFIX_WATCH_CONTROL_PORT")))
        assert(filesystem.realpath(project_root) ~= filesystem.realpath("."),
            "热修测试只能修改隔离副本")
        assert(filesystem.realpath(template_root) ~= filesystem.realpath("."),
            "热修测试不能修改仓库模板目录")

        local request_seq = 0
        local function log(offset) return support.read(logfile):sub((offset or 0) + 1) end
        local function offset() return #log() end
        local function send_hotfix(rel_paths)
            request_seq = request_seq + 1
            local token = "req-" .. tostring(request_seq)
            local result_path = control_dir .. "/skynet-hotfix-result"
            os.remove(result_path)
            local lines = { token }
            for _, rel in ipairs(rel_paths) do lines[#lines + 1] = rel end
            support.write(control_dir .. "/skynet-hotfix.tmp", table.concat(lines, "\n") .. "\n")
            assert(os.rename(control_dir .. "/skynet-hotfix.tmp", control_dir .. "/skynet-hotfix"))
            local content
            support.until_true(function()
                local handle = io.open(result_path, "rb")
                if not handle then return false end
                local body = handle:read("a") or ""
                handle:close()
                if body:match("^([^\r\n]+)") == token then
                    content = body
                    return true
                end
                return false
            end, "等待热修结果文件超时")
            os.remove(result_path)
            local _, status, summary = content:match("^([^\r\n]+)\n([^\r\n]+)\n([^\r\n]*)")
            return status, summary
        end

        local function apply_batch(files, rel_paths, expected_status, expected_text)
            local start = offset()
            for _, file in ipairs(files) do
                support.write(file[1], file[2])
            end
            local status, summary = send_hotfix(rel_paths)
            support.equal(status, expected_status or "ok", "热修状态不符: " .. tostring(summary))
            if expected_text then
                support.contains(summary, expected_text)
            end
            local batch = log(start)
            support.excludes(batch, "[hotfix]")
            return summary, batch
        end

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

        -- 0. 直接写盘不发请求不会自动热修
        local silent_start = offset()
        support.write(worker_abs, replace(worker_src, "WORKER_V1", "WORKER_SILENT"))
        skynet.sleep(60)
        support.excludes(log(silent_start), "[hotfix_watch] reload")
        support.contains(call_worker(1), "count=2 worker=WORKER_V1 helper=HELPER_V1")
        support.write(worker_abs, worker_src)

        -- 1. 双根热修成功（项目源码 + 模板源码）
        local worker_v2 = replace(worker_src, "WORKER_V1", "WORKER_V2")
        local helper_v2 = replace(helper_src, "HELPER_V1", "HELPER_V2")
        local node_v2 = replace(node_src, "function Node:status()",
            'function Node:status()\n    skynet.error("AUTO_NODE_V2")')
        local _, ok_batch = apply_batch({
            { worker_abs, worker_v2 },
            { helper_abs, helper_v2 },
            { node_abs,   node_v2 },
        }, { worker_rel, helper_rel, node_rel }, "ok", "已生效")
        support.same(updated_files(ok_batch), { node_rel, helper_rel, worker_rel })

        support.contains(call_worker(1), "count=3 worker=WORKER_V2 helper=HELPER_V2")
        support.contains(call_worker(2), "count=2 worker=WORKER_V2 helper=HELPER_V2")
        local start = offset()
        support.contains(support.console(port, 'call .main "status"'), ".watch_worker_1")
        support.until_true(function() return log(start):find("AUTO_NODE_V2", 1, true) end,
            "模板 node.lua 热修未生效")

        -- 2. 语法错误预检查直接拒绝，所有服务保持旧实现，修正后重试成功
        local helper_v3 = replace(helper_src, "HELPER_V1", "HELPER_V3")
        local worker_v3 = replace(worker_src, "WORKER_V1", "WORKER_V3")
        local syntax_summary = apply_batch({
            { worker_abs, worker_v3 .. "\nsyntax error\n" },
            { helper_abs, helper_v3 },
        }, { worker_rel, helper_rel }, "rejected", "预检查失败")
        support.contains(syntax_summary, worker_rel)
        support.contains(call_worker(1), "count=4 worker=WORKER_V2 helper=HELPER_V2")
        apply_batch({ { worker_abs, worker_v3 } }, { worker_rel, helper_rel }, "ok", "已生效")
        support.contains(call_worker(1), "count=5 worker=WORKER_V3 helper=HELPER_V3")
        support.contains(call_worker(2), "count=3 worker=WORKER_V3 helper=HELPER_V3")

        -- 3. 运行期报错失败并回滚到原文件
        local worker_v4 = replace(worker_src, "WORKER_V1", "WORKER_V4")
        local helper_v4 = replace(helper_src, "HELPER_V1", "HELPER_V4")
        local exec_summary = apply_batch({
            { worker_abs, replace(worker_v4, "return Worker", 'error("AUTO_CANDIDATE_ERROR")\nreturn Worker') },
            { helper_abs, helper_v4 },
        }, { worker_rel, helper_rel }, "failed", "AUTO_CANDIDATE_ERROR")
        support.contains(exec_summary, "热修失败")
        support.contains(call_worker(1), "count=6 worker=WORKER_V3 helper=HELPER_V3")
        apply_batch({
            { worker_abs, worker_v3 },
            { helper_abs, helper_v3 },
        }, { worker_rel, helper_rel }, "ok", "已生效")
        support.contains(call_worker(1), "count=7 worker=WORKER_V3 helper=HELPER_V3")

        -- 4. 兼容性错误导致部分更新（模板 service.lua 在 .main 更新、worker 拒绝）并重新热修回滚
        local service_v2 = replace(service_src, "function Service:dispatch(session, source, command, ...)",
            'function Service:dispatch(session, source, command, ...)\n    skynet.error("AUTO_SERVICE_V2")')
        local compat_summary = apply_batch({
            { service_abs, service_v2 },
            { worker_abs,  replace(worker_v4, "return Worker", "Worker.commands.extra = true\nreturn Worker") },
        }, { service_rel, worker_rel }, "failed", "部分更新")
        support.same(updated_files(compat_summary), { service_rel })
        support.contains(compat_summary, "不能新增字段")
        -- 恢复两份原文件并再次发送热修请求完成回滚
        apply_batch({
            { service_abs, service_src },
            { worker_abs,  worker_v3 },
        }, { service_rel, worker_rel }, "ok", "已生效")
        start = offset()
        support.contains(call_worker(1), "count=8 worker=WORKER_V3 helper=HELPER_V3")
        support.contains(call_worker(2), "count=4 worker=WORKER_V3 helper=HELPER_V3")
        support.excludes(log(start), "AUTO_SERVICE_V2")

        -- 5. 不支持热修的文件（main.lua、hotfix.lua）被直接拒绝
        local unsupported_status, unsupported_summary = send_hotfix({ "src/main.lua" })
        support.equal(unsupported_status, "rejected")
        support.contains(unsupported_summary, "不支持热修 files=src/main.lua")
        local self_status, self_summary = send_hotfix({ "../server_template/src/lualib/base/hotfix.lua" })
        support.equal(self_status, "rejected")
        support.contains(self_summary, "不支持热修")

        io.stderr:write("HOTFIX_WATCH_OK\n")
        io.stderr:flush()
    end, debug.traceback)
    if not ok then
        io.stderr:write(tostring(failure) .. "\n")
        io.stderr:flush()
    end
    os.exit(ok and 0 or 1)
end)
