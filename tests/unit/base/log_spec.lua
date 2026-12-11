local Scope = require("testkit.modules")

describe("log", function()
    local scope, logs, log

    before_each(function()
        logs = {}
        scope = Scope.new({
            ["log"] = false,
            ["hotfix"] = false,
            ["etc.cfg"] = false,
            skynet = {
                error = function(message)
                    logs[#logs + 1] = message
                end,
                pack = table.pack,
                ret = function() end,
            },
            ["skynet.debug"] = {
                reg_debugcmd = function() end,
            },
        })
        log = require("log")
    end)

    after_each(function()
        scope:restore()
    end)

    it("默认级别为 info 且暴露 LEVELS 常量，不依赖 etc.cfg", function()
        assert.are.equal("info", log.get_level())
        assert.same({
            debug = 10,
            info = 20,
            warn = 30,
            error = 40,
        }, log.LEVELS)
        assert.is_nil(package.loaded["etc.cfg"])
    end)

    it("set_level 支持字符串与数值并校验非法级别", function()
        assert.are.equal("debug", log.set_level("debug"))
        assert.are.equal("debug", log.get_level())
        assert.are.equal("warn", log.set_level(log.LEVELS.warn))
        assert.are.equal("warn", log.get_level())
        assert.are.equal("error", log.set_level(40))
        assert.are.equal("error", log.get_level())
        assert.are.equal("info", log.set_level("info"))
        assert.are.equal("info", log.get_level())

        for _, invalid in ipairs({ "trace", "INFO", "", 0, 15, 20.5, 99, false, {} }) do
            local ok = pcall(log.set_level, invalid)
            assert.is_false(ok)
        end
        local ok = pcall(log.set_level, nil)
        assert.is_false(ok)
        assert.are.equal("info", log.get_level())
    end)

    it("按级别过滤 debug/info/warn/error，failure 始终按 error 级别输出", function()
        log.set_level("debug")
        log.debug("svc", "op", "d=%d", 1)
        log.info("svc", "op", "i=%d", 2)
        log.warn("svc", "op", "w=%d", 3)
        log.error("svc", "op", "e=%d", 4)
        log.failure("svc", "op", "boom")
        assert.same({
            "[svc] [DEBUG] op d=1",
            "[svc] op i=2",
            "[svc] [WARN] op w=3",
            "[svc] op e=4",
            "[svc] op 失败 error=boom",
        }, logs)

        logs = {}
        log.set_level("info")
        log.debug("svc", "op", "filtered")
        log.info("svc", "init", "服务就绪")
        log.warn("svc", "op", "slow")
        log.error("svc", "op", "err")
        assert.same({
            "[svc] init 服务就绪",
            "[svc] [WARN] op slow",
            "[svc] op err",
        }, logs)

        logs = {}
        log.set_level("warn")
        log.debug("svc", "op", "filtered")
        log.info("svc", "op", "filtered")
        log.warn("svc", "op", "warned")
        log.error("svc", "op", "errored")
        log.failure("svc", "op", "failed")
        assert.same({
            "[svc] [WARN] op warned",
            "[svc] op errored",
            "[svc] op 失败 error=failed",
        }, logs)

        logs = {}
        log.set_level("error")
        log.debug("svc", "op", "filtered")
        log.info("svc", "op", "filtered")
        log.warn("svc", "op", "filtered")
        log.error("svc", "op", "fatal=%s", "yes")
        log.failure("svc", "close", "timeout")
        assert.same({
            "[svc] op fatal=yes",
            "[svc] close 失败 error=timeout",
        }, logs)
    end)

    it("被级别过滤时短路 string.format，不执行格式化", function()
        local format_calls = 0
        local original_format = string.format
        string.format = function(...)
            format_calls = format_calls + 1
            return original_format(...)
        end
        local ok, err = pcall(function()
            log.set_level("warn")
            log.debug("svc", "op", "%d", "not-a-number")
            log.info("svc", "%d", "not-a-number")
            assert.are.equal(0, format_calls)
            assert.same({}, logs)
        end)
        string.format = original_format
        assert.is_nil(err)
        assert.is_true(ok)
    end)

    it("兼容 service+method+format 与 tag+fmt 两种调用风格并保留既有输出格式", function()
        log.set_level("debug")
        log.info("test", "dispatch", "拒绝命令 command=%s state=%s", "echo", "created")
        log.info("test", "init", "服务就绪")
        log.debug("probe", "count=%d msg=%s", 3, "ok")
        log.warn("http", "bad request")
        log.warn("http", "status=%d path=%s", 413, "/upload")
        log.error("rpc", "code=%d", 17)
        log.info("plain", "hello %s", "world")
        log.info("plain", "just text")
        log.failure("test", "cmd=%s", "boom")

        assert.same({
            "[test] dispatch 拒绝命令 command=echo state=created",
            "[test] init 服务就绪",
            "[probe] [DEBUG] count=3 msg=ok",
            "[http] [WARN] bad request",
            "[http] [WARN] status=413 path=/upload",
            "[rpc] code=17",
            "[plain] hello world",
            "[plain] just text",
            "[test] cmd=%s 失败 error=boom",
        }, logs)
    end)

    it("method 或无参消息包含字面 %（如 %2f、%%）时不触发未捕获 string.format 异常", function()
        log.set_level("debug")
        log.info("http", "GET /items/%2f")
        log.warn("http", "GET /items/%2f", "rejected")
        log.info("http", "GET /items/%2f", "status=%d", 400)
        log.info("http", "GET /items/%s", "status=%d", 200)
        log.info("http", "100%%", "done")
        log.info("http", "rate=%d%%", 50)
        log.warn("http", "op", "bad=%d", "not-a-number")

        assert.same({
            "[http] GET /items/%2f",
            "[http] [WARN] GET /items/%2f rejected",
            "[http] GET /items/%2f status=400",
            "[http] GET /items/%s status=200",
            "[http] 100%% done",
            "[http] rate=50%",
            "[http] [WARN] op bad=%d not-a-number",
        }, logs)
    end)

    it("热更新 log 模块时保留运行期日志级别与状态表身份", function()
        local hotfix = require("hotfix")
        local state_before = log._state
        log.set_level("debug")

        local ok, err, report = hotfix.reload({ "log" })
        assert.is_nil(err)
        assert.is_true(ok)
        assert.same({ updated = { "log" }, skipped = {} }, report)
        assert.are.equal(state_before, log._state)
        assert.are.equal("debug", log.get_level())

        log.debug("svc", "after_hotfix", "ok=%s", "true")
        assert.same({ "[svc] [DEBUG] after_hotfix ok=true" }, logs)
    end)

    it("set_alert_hook 在 failure 时触发，防递归死循环并隔离钩子异常", function()
        local alerted = {}
        log.set_alert_hook(function(svc, method, err)
            alerted[#alerted + 1] = { svc = svc, method = method, err = err }
            -- 钩子内部再次触发 failure 不应递归重入
            log.failure("alert", "inner", "recursive")
        end)
        assert.is_function(log.get_alert_hook())

        log.failure("agent", "save", "db_down")
        assert.are.equal(1, #alerted)
        assert.same({ svc = "agent", method = "save", err = "db_down" }, alerted[1])

        -- 钩子抛错时不外泄异常，记录到 skynet.error
        log.set_alert_hook(function()
            error("hook crashed")
        end)
        log.failure("login", "auth", "bad")
        assert.matches("alert_hook 失败", logs[#logs])

        log.set_alert_hook(nil)
        assert.is_nil(log.get_alert_hook())
        assert.has_error(function() log.set_alert_hook("not_fn") end)
    end)
end)
