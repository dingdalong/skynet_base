local skynet = require("skynet")
local socket = require("skynet.socket")
local httpc = require("http.httpc")
local cjson = require("cjson")

local M = {}

function M.equal(actual, expected, message)
    assert(actual == expected, (message or "值不一致") ..
        " expected=" .. tostring(expected) .. " actual=" .. tostring(actual))
end

function M.same(actual, expected, message)
    if type(actual) ~= "table" or type(expected) ~= "table" then
        return M.equal(actual, expected, message)
    end
    for key, value in pairs(expected) do M.same(actual[key], value, (message or "结构不一致") .. "." .. key) end
    for key in pairs(actual) do assert(expected[key] ~= nil, "出现额外字段: " .. tostring(key)) end
end

function M.contains(value, expected)
    assert(value:find(expected, 1, true), "未找到 " .. expected .. ":\n" .. value)
end

function M.excludes(value, unexpected)
    assert(not value:find(unexpected, 1, true), "出现意外内容 " .. unexpected .. ":\n" .. value)
end

---@param predicate fun(): any
---@param message string
---@param timeout_ticks? integer
---@return any
function M.until_true(predicate, message, timeout_ticks)
    local deadline = skynet.now() + (timeout_ticks or 1500)
    repeat
        local result = predicate()
        if result then return result end
        skynet.sleep(1)
    until skynet.now() >= deadline
    error(message, 2)
end

function M.read(path)
    local handle = assert(io.open(path, "rb"))
    local content = assert(handle:read("*a"))
    assert(handle:close())
    return content
end

function M.write(path, content)
    local handle = assert(io.open(path, "wb"))
    assert(handle:write(content))
    assert(handle:close())
end

function M.health(base_url)
    httpc.timeout = 500
    local status, body = httpc.get(base_url, "/health")
    M.equal(status, 200, "假模型健康检查失败")
    return cjson.decode(body)
end

function M.console(port, command)
    local id = assert(socket.open("127.0.0.1", port))
    local done = false
    skynet.timeout(500, function()
        if not done then socket.shutdown(id) end
    end)
    local ok, output = xpcall(function()
        assert(socket.write(id, command .. "\n"))
        local lines = {}
        while true do
            local line = socket.readline(id)
            assert(line, "控制台在命令完成前断开")
            lines[#lines + 1] = line
            assert(not line:find("<CMD Error>", 1, true), table.concat(lines, "\n"))
            if line:find("<CMD OK>", 1, true) then return table.concat(lines, "\n") end
        end
    end, debug.traceback)
    done = true
    socket.close(id)
    assert(ok, output)
    return output
end

---通过现有原生进程桥执行实际控制脚本，同时让出测试服务以接收 WebSocket 关闭事件。
---@param config table
---@param command string
---@param timeout_ticks? integer
---@param skip_center? boolean
---@return string
function M.control(config, command, timeout_ticks, skip_center)
    if command == "stop" and not skip_center then
        M.contains(M.console(18004, 'call .main "shutdown"'), "<CMD OK>")
        M.until_true(function()
            local fd = socket.open("127.0.0.1", 18004)
            if fd then
                socket.close(fd); return false
            end
            return true
        end, "应用中心应先排空应用并关闭", 2000)
    end
    local process_runner = require("helper.process_runner")
    local template_root = skynet.getenv("template_root")
    local ok, stdout, stderr, code, timed_out = process_runner.exec_binary("/bin/sh",
        { template_root .. "deploy/console.sh", command, tostring(config.control_port) }, {
            skynet = skynet,
            launcher = template_root .. "bin/process_launcher",
            cwd = ".",
            env = { PATH = "/usr/bin:/bin", LC_ALL = "C" },
            timeout_ms = (timeout_ticks or 1500) * 10,
        })
    local output = stdout .. stderr
    assert(not timed_out, "控制脚本执行超时: " .. command)
    M.equal(code, 0, "控制脚本失败:\n" .. output)
    assert(ok, "控制脚本失败:\n" .. output)
    return output
end

return M
