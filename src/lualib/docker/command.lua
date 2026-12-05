-- 仅供独立 Lua 进程调用。命令继承 stderr；没有输入时也继承 stdin。
local errno = require("posix.errno")
local fcntl = require("posix.fcntl")
local poll = require("posix.poll")
local signal = require("posix.signal")
local setenv = require("posix.stdlib").setenv
local unistd = require("posix.unistd")
local wait = require("posix.sys.wait").wait

local MAX_INPUT_BYTES = 65536
local M = {}

local function finish(child)
    local pid, reason, status
    repeat pid, reason, status = wait(child.pid) until pid or status ~= errno.EINTR
    child.pid = nil
    assert(pid, reason)
    return reason == "exited" and status or 128 + status
end

local function close_fd(holder)
    if holder.fd then
        unistd.close(holder.fd)
        holder.fd = nil
    end
end

local function close_child(child)
    close_fd(child.stdout)
    close_fd(child.stdin)
    if child.pid then
        signal.kill(child.pid, signal.SIGKILL)
        finish(child)
    end
end

local function redirect(fd, target)
    if fd == target then return end
    assert(unistd.dup2(fd, target))
    unistd.close(fd)
end

local function check_string(value)
    assert(type(value) == "string" and not value:find("%z"), "无效的命令参数")
end

local function set_nonblocking(fd)
    local flags = assert(fcntl.fcntl(fd, fcntl.F_GETFL))
    assert(fcntl.fcntl(fd, fcntl.F_SETFL, flags | fcntl.O_NONBLOCK))
end

function M.run(argv, input, env)
    assert(#argv > 0, "缺少命令")
    for i = 1, #argv do check_string(argv[i]) end
    for name, value in pairs(env or {}) do
        assert(name:match("^[A-Z_][A-Z_0-9]*$"), "无效的环境变量名")
        check_string(value)
    end
    if input ~= nil then
        assert(type(input) == "string" and #input <= MAX_INPUT_BYTES, "命令标准输入超过 64 KiB 上限")
    end

    local in_reader, in_writer
    if input ~= nil then
        local r, w = unistd.pipe()
        assert(r, w)
        in_reader, in_writer = r, w
    end
    local out_reader, out_writer = unistd.pipe()
    if not out_reader then
        if in_reader then unistd.close(in_reader) end
        if in_writer then unistd.close(in_writer) end
        error(out_writer)
    end

    local pid, err = unistd.fork()
    if pid == 0 then
        unistd.close(out_reader)
        if in_writer then unistd.close(in_writer) end
        local ok, status = pcall(function()
            if in_reader then redirect(in_reader, 0) end
            redirect(out_writer, 1)
            for name, value in pairs(env or {}) do assert(setenv(name, value, true)) end
            assert(unistd.execp(argv[1], table.move(argv, 2, #argv, 1, {})))
        end)
        if not ok then io.stderr:write(tostring(status), "\n") end
        unistd._exit(127)
    end
    unistd.close(out_writer)
    if in_reader then unistd.close(in_reader) end
    if not pid then
        unistd.close(out_reader)
        if in_writer then unistd.close(in_writer) end
        error(err)
    end

    local command <close> = setmetatable({
        pid = pid,
        stdout = { fd = out_reader },
        stdin = { fd = in_writer },
    }, { __close = close_child })

    if command.stdin.fd then
        if #input == 0 then
            close_fd(command.stdin)
        else
            set_nonblocking(command.stdin.fd)
        end
    end
    set_nonblocking(command.stdout.fd)

    local previous_sigpipe = assert(signal.signal(signal.SIGPIPE, signal.SIG_IGN))
    local restore_sigpipe <close> = setmetatable({}, {
        __close = function() signal.signal(signal.SIGPIPE, previous_sigpipe) end,
    })

    -- 单进程用 poll 同步读写 stdin/stdout，无需双 fork，也不受内核管道缓冲区缩容影响。
    local offset, stdin_failed, chunks = 1, false, {}
    while command.stdout.fd or command.stdin.fd do
        local fds = {}
        if command.stdout.fd then fds[command.stdout.fd] = { events = { IN = true } } end
        if command.stdin.fd then fds[command.stdin.fd] = { events = { OUT = true } } end
        local ready, poll_err, poll_code = poll.poll(fds, -1)
        if not ready then
            if poll_code ~= errno.EINTR then error(poll_err) end
        else
            local out_fd = command.stdout.fd
            if out_fd then
                local revents = fds[out_fd].revents
                if revents.IN or revents.HUP or revents.ERR then
                    local data, read_err, read_code = unistd.read(out_fd, 65536)
                    if data == "" then
                        close_fd(command.stdout)
                    elseif data then
                        chunks[#chunks + 1] = data
                    elseif read_code ~= errno.EINTR and read_code ~= errno.EAGAIN then
                        error(read_err)
                    end
                end
            end
            local in_fd = command.stdin.fd
            if in_fd then
                local revents = fds[in_fd].revents
                if revents.ERR or revents.HUP then
                    stdin_failed = true
                    close_fd(command.stdin)
                elseif revents.OUT then
                    local written, write_err, write_code = unistd.write(in_fd, input:sub(offset))
                    if written then
                        offset = offset + written
                        if offset > #input then close_fd(command.stdin) end
                    elseif write_code == errno.EPIPE then
                        stdin_failed = true
                        close_fd(command.stdin)
                    elseif write_code ~= errno.EINTR and write_code ~= errno.EAGAIN then
                        error(write_err)
                    end
                end
            end
        end
    end

    local status = finish(command)
    if status ~= 0 then return nil, status end
    if stdin_failed then return nil end
    return table.concat(chunks)
end

return M
