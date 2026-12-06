local engine = require("docker.engine")
local command = require("docker.command")
local socket = require("posix.sys.socket")
local unistd = require("posix.unistd")
local wait = require("posix.sys.wait").wait
local errno = require("posix.errno")
local signal = require("posix.signal")
local json = require("cjson")

describe("Docker 原生 Unix socket HTTP 客户端与命令执行", function()
    describe("docker.engine", function()
        local sock_path, pid, saved_socket

        local function start_mock_server(handler_code)
            sock_path = os.tmpname()
            os.remove(sock_path)
            local listener = assert(socket.socket(socket.AF_UNIX, socket.SOCK_STREAM, 0))
            assert(socket.bind(listener, { family = socket.AF_UNIX, path = sock_path }))
            assert(socket.listen(listener, 16))
            pid = assert(unistd.fork())
            if pid == 0 then
                handler_code(listener)
                unistd.close(listener)
                unistd._exit(0)
            end
            unistd.close(listener)
            saved_socket = engine.socket
            engine.socket = sock_path
        end

        after_each(function()
            if saved_socket then
                engine.socket = saved_socket
                saved_socket = nil
            end
            if pid then
                pcall(signal.kill, pid, signal.SIGKILL)
                wait(pid)
                pid = nil
            end
            if sock_path then
                os.remove(sock_path)
                sock_path = nil
            end
        end)

        local function read_http_request(fd)
            local buf = ""
            while not buf:find("\r\n\r\n", 1, true) do
                local chunk = unistd.read(fd, 4096)
                if not chunk or chunk == "" then break end
                buf = buf .. chunk
            end
            local sep = buf:find("\r\n\r\n", 1, true)
            if not sep then return buf, "" end
            local head = buf:sub(1, sep - 1)
            local body = buf:sub(sep + 4)
            local len = tonumber(head:match("[Cc]ontent%-[Ll]ength:%s*(%d+)")) or 0
            while #body < len do
                local chunk = unistd.read(fd, len - #body)
                if not chunk or chunk == "" then break end
                body = body .. chunk
            end
            return head, body:sub(1, len)
        end

        it("支持 Content-Length、chunked 编码、204、404、409 与 JSON 请求体", function()
            start_mock_server(function(listener)
                for _ = 1, 6 do
                    local fd = assert(socket.accept(listener))
                    local head, body = read_http_request(fd)
                    local method, path = head:match("^(%u+)%s+(%S+)")
                    if method == "GET" and path == engine.api .. "/content-length" then
                        local payload = '{"ok":true,"mode":"length"}'
                        unistd.write(fd, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: "
                            .. #payload .. "\r\n\r\n" .. payload)
                    elseif method == "GET" and path == engine.api .. "/chunked" then
                        unistd.write(fd, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n")
                        unistd.write(fd, 'a\r\n{"chunked"\r\n')
                        unistd.write(fd, '6\r\n:true}\r\n0\r\n\r\n')
                    elseif method == "POST" and path == engine.api .. "/containers/create?name=demo" then
                        local req = json.decode(body)
                        local reply = json.encode({ Id = "cid-" .. req.Image })
                        unistd.write(fd, "HTTP/1.1 201 Created\r\nContent-Length: " .. #reply .. "\r\n\r\n" .. reply)
                    elseif method == "POST" and path == engine.api .. "/containers/create?name=taken" then
                        local reply = '{"message":"conflict"}'
                        unistd.write(fd, "HTTP/1.1 409 Conflict\r\nContent-Length: " .. #reply .. "\r\n\r\n" .. reply)
                    elseif method == "DELETE" and path == engine.api .. "/containers/c1?force=1&v=0" then
                        unistd.write(fd, "HTTP/1.1 204 No Content\r\n\r\n")
                    elseif method == "GET" and path == engine.api .. "/containers/missing/json" then
                        unistd.write(fd, 'HTTP/1.1 404 Not Found\r\nContent-Length: 2\r\n\r\n{}')
                    end
                    unistd.close(fd)
                end
            end)

            assert.are.same({ ok = true, mode = "length" }, engine.request("GET", "/content-length"))
            assert.are.same({ chunked = true }, engine.request("GET", "/chunked"))
            local created = engine.create("demo", { Image = "ws:local" })
            assert.are.same({ Id = "cid-ws:local" }, created)
            local dup, status = engine.create("taken", { Image = "ws:local" })
            assert.is_nil(dup)
            assert.are.equal(409, status)
            assert.is_nil(engine.remove("c1", true, false, false))
            assert.is_nil(engine.inspect("missing", true))
        end)

        it("create 遇到 404 抛错，分块解码接受扩展参数并拒绝畸形块头或溢出", function()
            start_mock_server(function(listener)
                for _ = 1, 4 do
                    local fd = assert(socket.accept(listener))
                    local head = read_http_request(fd)
                    local method, path = head:match("^(%u+)%s+(%S+)")
                    if method == "POST" and path == engine.api .. "/containers/create?name=no-image" then
                        local reply = '{"message":"No such image"}'
                        unistd.write(fd, "HTTP/1.1 404 Not Found\r\nContent-Length: " .. #reply .. "\r\n\r\n" .. reply)
                    elseif method == "GET" and path == engine.api .. "/chunk-ext" then
                        unistd.write(fd, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"
                            .. 'a;ext=1\r\n{"chunked"\r\n6\r\n:true}\r\n0\r\n\r\n')
                    elseif method == "GET" and path == engine.api .. "/chunk-junk" then
                        unistd.write(fd, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"
                            .. '5 junk\r\nhello\r\n0\r\n\r\n')
                    elseif method == "GET" and path == engine.api .. "/chunk-overflow" then
                        unistd.write(fd, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"
                            .. 'FFFFFFFFFFFFFFFF\r\nhello\r\n0\r\n\r\n')
                    end
                    unistd.close(fd)
                end
            end)

            assert.has_error(function() engine.create("no-image", { Image = "missing:latest" }) end)
            assert.are.same({ chunked = true }, engine.request("GET", "/chunk-ext"))
            assert.has_error(function() engine.request("GET", "/chunk-junk") end)
            assert.has_error(function() engine.request("GET", "/chunk-overflow") end)
        end)

        it("wait 正常返回退出码，超时返回 nil", function()
            start_mock_server(function(listener)
                local fd1 = assert(socket.accept(listener))
                read_http_request(fd1)
                local reply = '{"StatusCode":0}'
                unistd.write(fd1, "HTTP/1.1 200 OK\r\nContent-Length: " .. #reply .. "\r\n\r\n" .. reply)
                unistd.close(fd1)

                local fd2 = assert(socket.accept(listener))
                read_http_request(fd2)
                unistd.sleep(5)
                unistd.close(fd2)
            end)

            assert.are.equal(0, engine.wait("c1", 5))
            assert.is_nil(engine.wait("c2", 0.2))
        end)
    end)

    describe("docker.command", function()
        it("安全传递参数、环境变量、64 KiB 输入上限、大块输出、信号与子进程隔离", function()
            local run = command.run
            local literal = [[带 空格 ' " $HOME $(echo expanded) `echo expanded` ; | *]]
            assert.are.equal(literal, run({ "printf", "%s", literal }))
            assert.are.equal("[]", run({ "printf", "[%s]", "" }))
            assert.are.equal(literal .. "\n",
                run({ "printenv", "DOCKER_COMMAND_PROBE_VALUE" }, nil, { DOCKER_COMMAND_PROBE_VALUE = literal }))
            assert.are_not.equal(literal, os.getenv("DOCKER_COMMAND_PROBE_VALUE"))
            assert.are.equal("", run({ "cat" }, ""))

            local lua_bin = "./bin/lua"
            local lua_env = { LUA_CPATH = "./luaclib/?.so;;" }
            local input = ("a\0b\n"):rep(16384)
            assert.are.equal(65536, #input)
            local program = [[io.write(("z"):rep(1048576)); io.flush(); io.write(io.read("a"))]]
            assert.is_true(run({ lua_bin, "-e", program }, input, lua_env) == ("z"):rep(1048576) .. input)
            assert.has_error(function() run({ "cat" }, input .. "x") end)

            local interrupted = false
            local previous = assert(signal.signal(signal.SIGUSR1, function() interrupted = true end))
            local interrupt = [[io.write("before"); io.flush()
                local sig = require("posix.signal")
                assert(sig.kill(require("posix.unistd").getppid(), sig.SIGUSR1))
                io.write("after")]]
            assert.are.equal("beforeafter", run({ lua_bin, "-e", interrupt }, nil, lua_env))
            assert.is_true(interrupted)
            assert(signal.signal(signal.SIGUSR1, previous))

            local output, code = run({ lua_bin, "-e", "io.write('partial'); os.exit(23)" }, input, lua_env)
            assert.is_nil(output)
            assert.are.equal(23, code)

            local other = assert(unistd.fork())
            if other == 0 then unistd._exit(42) end
            assert.are.equal("still-running", run({ "printf", "still-running" }))
            local child, reason, status = wait(other)
            assert.are.equal(other, child)
            assert.are.equal("exited", reason)
            assert.are.equal(42, status)

            local leftover, _, err = wait(-1, require("posix.sys.wait").WNOHANG)
            assert.is_nil(leftover)
            assert.are.equal(errno.ECHILD, err)
        end)
    end)
end)
