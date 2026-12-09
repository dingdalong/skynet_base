local process_runner = require("helper.process_runner")
local time = require("posix.time")
local Scope = require("testkit.modules")

local function fake_skynet()
    local state = { sleeps = 0 }
    local skynet = {
        now = function()
            return math.floor(process_runner.monotonic_ms() / 10)
        end,
        sleep = function(ticks)
            state.sleeps = state.sleeps + 1
            local ms = (ticks or 1) * 10
            time.nanosleep({
                tv_sec = math.floor(ms / 1000),
                tv_nsec = (ms % 1000) * 1000000,
            })
        end,
    }
    return skynet, state
end

describe("helper.process_runner", function()
    it("Skynet 模式下非阻塞排空 stdout/stderr，区分退出码 124 与超时，并在大输出时按预算让出", function()
        local skynet, state = fake_skynet()
        local ok, stdout, stderr, code, timed_out = process_runner.exec_binary(
            "/bin/sh",
            { "-c", "printf 'hello-%s' \"$CUSTOM_VAL\"; printf 'warn' >&2" },
            {
                skynet = skynet,
                env = { CUSTOM_VAL = "ok" },
                timeout_ms = 5000,
            }
        )
        assert.is_true(ok)
        assert.are.equal("hello-ok", stdout)
        assert.are.equal("warn", stderr)
        assert.are.equal(0, code)
        assert.is_false(timed_out)

        -- 进程自身返回 124 不应被误判为超时。
        local ok_124, _, _, code_124, timed_out_124 = process_runner.exec_binary(
            "/bin/sh",
            { "-c", "exit 124" },
            { skynet = skynet, timeout_ms = 5000 }
        )
        assert.is_false(ok_124)
        assert.are.equal(124, code_124)
        assert.is_false(timed_out_124)

        -- 超时应主动终止子进程并返回 timed_out = true。
        local ok_to, _, err_to, code_to, timed_out_to = process_runner.exec_binary(
            "/bin/sh",
            { "-c", "sleep 10" },
            { skynet = skynet, timeout_ms = 120 }
        )
        assert.is_false(ok_to)
        assert.are.equal(124, code_to)
        assert.is_true(timed_out_to)
        assert.matches("timeout", err_to)

        -- 超过单次 1 MiB 预算的输出应跨 tick 让出并按 max_bytes 截断。
        state.sleeps = 0
        local ok_big, out_big, _, code_big, timed_out_big = process_runner.exec_binary(
            "/bin/sh",
            { "-c", "dd if=/dev/zero bs=65536 count=24 2>/dev/null | tr '\\0' 'a'" },
            { skynet = skynet, timeout_ms = 5000, max_bytes = 128 * 1024 }
        )
        assert.is_true(ok_big)
        assert.are.equal(0, code_big)
        assert.is_false(timed_out_big)
        assert.are.equal(128 * 1024, #out_big)
        assert.is_true(state.sleeps >= 1)
    end)

    it("Skynet 模式中途异常时由 close 守卫终止子进程并释放全部管道 fd", function()
        local terminated, closed_child, closed_fds = false, false, {}
        local scope = Scope.new({
            ["helper.process_runner"] = false,
            agent_process = {
                spawn = function()
                    return {
                        fds = function() return 41, 42 end,
                        poll = function() return nil end,
                        terminate = function() terminated = true end,
                        close = function() closed_child = true end,
                    }
                end,
            },
            ["posix.fcntl"] = {
                F_GETFL = 3,
                F_SETFL = 4,
                O_NONBLOCK = 2048,
                fcntl = function() return 0 end,
            },
            ["posix.unistd"] = {
                read = function() error("unexpected read failure") end,
                close = function(fd) closed_fds[#closed_fds + 1] = fd end,
            },
        })
        finally(function() scope:restore() end)

        local runner = require("helper.process_runner")
        local ok = pcall(runner.exec_binary, "/bin/true", {}, {
            launcher = "/fake/launcher",
            skynet = { now = function() return 0 end, sleep = function() end },
            timeout_ms = 1000,
        })
        assert.is_false(ok)
        assert.is_true(terminated)
        assert.is_true(closed_child)
        assert.same({ 41, 42 }, closed_fds)
    end)
end)
