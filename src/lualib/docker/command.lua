-- 仅供独立 Lua 进程调用。命令继承 stderr；没有输入时也继承 stdin。
local errno = require("posix.errno")
local signal = require("posix.signal")
local fdopen = require("posix.stdio").fdopen
local setenv = require("posix.stdlib").setenv
local unistd = require("posix.unistd")
local wait = require("posix.sys.wait").wait
local M = {}

local function finish(child)
    local pid, reason, status
    repeat pid, reason, status = wait(child.pid) until pid or status ~= errno.EINTR
    child.pid = nil
    assert(pid, reason)
    return reason == "exited" and status or 128 + status
end

local function close_child(child)
    if child.reader then unistd.close(child.reader) end
    if child.pid then
        signal.kill(child.pid, signal.SIGKILL)
        finish(child)
    end
end

-- 派生一个向管道写数据的进程。父进程持有读端，异常时只回收自己的子进程。
local function producer(fn)
    local reader, writer = unistd.pipe()
    assert(reader, writer)
    local pid, err = unistd.fork()
    if pid == 0 then
        unistd.close(reader)
        local ok, status = pcall(fn, writer)
        if not ok then io.stderr:write(tostring(status), "\n") end
        unistd._exit(ok and status or 127)
    end
    unistd.close(writer)
    if not pid then
        unistd.close(reader)
        error(err)
    end
    return setmetatable({ pid = pid, reader = reader }, { __close = close_child })
end

local function redirect(fd, target)
    if fd == target then return end
    assert(unistd.dup2(fd, target))
    unistd.close(fd)
end

local function check_string(value)
    assert(type(value) == "string" and not value:find("%z"), "无效的命令参数")
end

function M.run(argv, input, env)
    assert(#argv > 0, "缺少命令")
    for i = 1, #argv do check_string(argv[i]) end
    for name, value in pairs(env or {}) do
        assert(name:match("^[A-Z_][A-Z_0-9]*$"), "无效的环境变量名")
        check_string(value)
    end
    -- 独立写入允许命令先输出再读输入。凭据始终通过匿名管道传递。
    local feeder <close> = input and producer(function(writer)
        local file = assert(fdopen(writer, "w"))
        return file:write(input) and file:close() and 0 or 1
    end)
    local command <close> = producer(function(writer)
        if feeder then redirect(feeder.reader, 0) end
        redirect(writer, 1)
        for name, value in pairs(env or {}) do assert(setenv(name, value, true)) end
        assert(unistd.execp(argv[1], table.move(argv, 2, #argv, 1, {})))
    end)
    if feeder then
        unistd.close(feeder.reader)
        feeder.reader = nil
    end

    -- SIGTERM 等信号可能中断读取。逐块保留已读输出，再等待这个命令的退出状态。
    local chunks = {}
    while true do
        local data, err, code = unistd.read(command.reader, 65536)
        if data == "" then break end
        if code ~= errno.EINTR then chunks[#chunks + 1] = assert(data, err) end
    end
    local status = finish(command)
    if status ~= 0 then return nil, status end
    if feeder and finish(feeder) ~= 0 then return nil end
    return table.concat(chunks)
end

return M
