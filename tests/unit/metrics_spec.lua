local Metrics = require("helper.metrics")

describe("helper.metrics", function()
    it("支持 :new、.new 与直接调用三种构造方式并校验默认标签", function()
        local a = Metrics:new({ service = "svc_a" })
        local b = Metrics.new({ service = "svc_b" })
        local c = Metrics({ service = "svc_c" })
        local d = Metrics:new()

        a:inc("requests_total")
        b:inc("requests_total")
        c:inc("requests_total")
        d:inc("requests_total")

        assert.same({ { labels = { service = "svc_a" }, value = 1 } }, a:export()[1].samples)
        assert.same({ { labels = { service = "svc_b" }, value = 1 } }, b:export()[1].samples)
        assert.same({ { labels = { service = "svc_c" }, value = 1 } }, c:export()[1].samples)
        assert.same({ { labels = {}, value = 1 } }, d:export()[1].samples)
    end)

    it("校验指标名、标签名、指标类型与数值边界", function()
        local reg = Metrics:new()

        -- 合法名称包含冒号与下划线
        reg:define("node:cpu_seconds_total", "counter", "CPU seconds")
        reg:define("_internal_gauge", "gauge", "Internal gauge")
        reg:inc("node:cpu_seconds_total", { _a1 = "ok" }, 0)
        reg:set("_internal_gauge", { num = 10, flag = true }, -3.5)

        -- 非法指标名
        assert.has_error(function() reg:define("", "counter", "bad") end)
        assert.has_error(function() reg:define("1invalid", "counter", "bad") end)
        assert.has_error(function() reg:define("bad-name", "counter", "bad") end)
        assert.has_error(function() reg:define("bad name", "counter", "bad") end)

        -- 非法标签名（标签不允许冒号和数字开头）
        assert.has_error(function() reg:inc("ok_counter", { ["1bad"] = "x" }) end)
        assert.has_error(function() reg:inc("ok_counter", { ["bad:key"] = "x" }) end)
        assert.has_error(function() reg:inc("ok_counter", { ["bad-key"] = "x" }) end)
        assert.has_error(function() Metrics:new({ ["bad:default"] = "x" }) end)

        -- 非法类型、负增量、非数字与类型冲突
        assert.has_error(function() reg:define("x", "summary", "unsupported") end)
        assert.has_error(function() reg:inc("ok_counter", nil, -1) end)
        assert.has_error(function() reg:inc("ok_counter", nil, 0 / 0) end)
        assert.has_error(function() reg:inc("ok_counter", nil, math.huge) end)
        assert.has_error(function() reg:set("ok_gauge", nil, "123") end)
        assert.has_error(function() reg:set("node:cpu_seconds_total", nil, 1) end)
        assert.has_error(function() reg:inc("_internal_gauge") end)
        assert.has_error(function() reg:define("node:cpu_seconds_total", "gauge", "conflict") end)
    end)

    it("合并 default_labels 与调用标签，保护内部状态不被外部修改", function()
        local defaults = { service = "worker", env = "test" }
        local reg = Metrics:new(defaults)
        defaults.service = "mutated"

        reg:inc("jobs_total", { env = "override", status = "ok" }, 2, "Total jobs")
        reg:inc("jobs_total", { env = "override", status = "ok" }, 3)
        reg:set("queue_depth", nil, 7, "Current queue depth")
        reg:set("queue_depth", nil, 4)

        local exported = reg:export()
        assert.are.equal(2, #exported)
        -- 指标按名称字典序排序
        assert.are.equal("jobs_total", exported[1].name)
        assert.are.equal("counter", exported[1].type)
        assert.are.equal("Total jobs", exported[1].help)
        assert.same({
            { labels = { env = "override", service = "worker", status = "ok" }, value = 5 },
        }, exported[1].samples)

        assert.are.equal("queue_depth", exported[2].name)
        assert.are.equal("gauge", exported[2].type)
        assert.same({
            { labels = { env = "test", service = "worker" }, value = 4 },
        }, exported[2].samples)

        -- 修改 export 返回的表不影响 registry
        exported[1].samples[1].labels.service = "tampered"
        exported[1].samples[1].value = 999
        local again = reg:export()
        assert.are.equal("worker", again[1].samples[1].labels.service)
        assert.are.equal(5, again[1].samples[1].value)
    end)

    it("区分含分隔符的标签值，避免样本键碰撞", function()
        local reg = Metrics:new()
        reg:inc("edge_total", { a = "1,b=2" }, 1)
        reg:inc("edge_total", { a = "1", b = "2" }, 2)

        local exported = reg:export()
        assert.are.equal(2, #exported[1].samples)
        assert.same({ labels = { a = "1", b = "2" }, value = 2 }, exported[1].samples[1])
        assert.same({ labels = { a = "1,b=2" }, value = 1 }, exported[1].samples[2])
    end)

    it("Metrics.merge 合并多份导出：校验类型、保留首个非空 help、counter 求和、gauge 取最新", function()
        local reg1 = Metrics:new({ service = "svc_1" })
        reg1:inc("rpc_total", { cmd = "ping" }, 3)
        reg1:inc("shared_counter", { service = "all" }, 10, "First help")
        reg1:set("shared_gauge", { service = "all" }, 100, "Gauge help")
        reg1:set("service_up", nil, 1, "Service up")

        local reg2 = Metrics:new({ service = "svc_2" })
        reg2:inc("rpc_total", { cmd = "ping" }, 4, "RPC total calls")
        reg2:inc("shared_counter", { service = "all" }, 5, "Second help")
        reg2:set("shared_gauge", { service = "all" }, 42, "Other help")
        reg2:set("service_up", nil, 0, "Service up")

        local merged = Metrics.merge({ reg1:export(), reg2 })
        assert.are.equal(4, #merged)

        assert.are.equal("rpc_total", merged[1].name)
        assert.are.equal("RPC total calls", merged[1].help)
        assert.same({
            { labels = { cmd = "ping", service = "svc_1" }, value = 3 },
            { labels = { cmd = "ping", service = "svc_2" }, value = 4 },
        }, merged[1].samples)

        assert.are.equal("service_up", merged[2].name)
        assert.same({
            { labels = { service = "svc_1" }, value = 1 },
            { labels = { service = "svc_2" }, value = 0 },
        }, merged[2].samples)

        assert.are.equal("shared_counter", merged[3].name)
        assert.are.equal("First help", merged[3].help)
        assert.same({
            { labels = { service = "all" }, value = 15 },
        }, merged[3].samples)

        assert.are.equal("shared_gauge", merged[4].name)
        assert.are.equal("Gauge help", merged[4].help)
        assert.same({
            { labels = { service = "all" }, value = 42 },
        }, merged[4].samples)
    end)

    it("Metrics.merge 在同名指标类型冲突时报错", function()
        local r1 = Metrics:new()
        r1:inc("dup_metric")
        local r2 = Metrics:new()
        r2:set("dup_metric", nil, 1)

        assert.has_error(function()
            Metrics.merge({ r1:export(), r2:export() })
        end)
    end)

    it("Metrics.render 输出合法 Prometheus 文本格式：去重头部、有序键、正确转义与尾部换行", function()
        assert.are.equal("", Metrics.render({}))

        local r1 = Metrics:new()
        r1:inc("z_requests_total", { path = '/a"b\\c\nd', method = "POST" }, 2, 'Help with \\ and\nnewline')
        r1:set("a_memory_bytes", nil, 1024, "Memory usage")
        r1:set("m_special", { kind = "inf" }, math.huge, "Special values")
        r1:set("m_special", { kind = "ninf" }, -math.huge)
        r1:set("m_special", { kind = "nan" }, 0 / 0)
        r1:set("m_special", { kind = "negzero" }, -0.0)
        r1:set("m_special", { kind = "frac" }, 1.25)

        local r2 = Metrics:new()
        r2:inc("z_requests_total", { method = "GET", path = "/ok" }, 5, "Duplicate help ignored")

        local text = Metrics.render(Metrics.merge({ r1:export(), r2:export() }))
        local expected = table.concat({
            "# HELP a_memory_bytes Memory usage",
            "# TYPE a_memory_bytes gauge",
            "a_memory_bytes 1024",
            "# HELP m_special Special values",
            "# TYPE m_special gauge",
            'm_special{kind="frac"} 1.25',
            'm_special{kind="inf"} +Inf',
            'm_special{kind="nan"} NaN',
            'm_special{kind="negzero"} 0',
            'm_special{kind="ninf"} -Inf',
            "# HELP z_requests_total Help with \\\\ and\\nnewline",
            "# TYPE z_requests_total counter",
            'z_requests_total{method="GET",path="/ok"} 5',
            'z_requests_total{method="POST",path="/a\\"b\\\\c\\nd"} 2',
        }, "\n") .. "\n"

        assert.are.equal(expected, text)
    end)

    it("histogram 支持定义、默认/自定义桶观测、快照隔离、合并求和与 Prometheus 累计渲染", function()
        -- 默认延迟桶覆盖 1ms..10s 且严格递增
        assert.is_true(#Metrics.LATENCY_BUCKETS >= 10)
        assert.are.equal(0.001, Metrics.LATENCY_BUCKETS[1])
        assert.are.equal(10, Metrics.LATENCY_BUCKETS[#Metrics.LATENCY_BUCKETS])

        local default_hist = Metrics.new_histogram()
        assert.same(Metrics.LATENCY_BUCKETS, default_hist.bounds)
        assert.are.equal(#Metrics.LATENCY_BUCKETS, #default_hist.counts)
        assert.are.equal(0, default_hist.count)
        assert.are.equal(0, default_hist.sum)

        local h1 = Metrics.new_histogram({ 0.01, 0.1, 1 })
        Metrics.observe(h1, 0.005)
        Metrics.observe(h1, 0.01) -- 恰好落在边界，计入 <=0.01
        Metrics.observe(h1, 0.05)
        Metrics.observe(h1, 2.5)  -- 超过最大桶，仅计入 +Inf/count/sum

        local reg1 = Metrics:new({ service = ".agent_1" })
        reg1:define("req_latency_seconds", "histogram", "Request latency")
        assert.are.equal(4, reg1:set_histogram("req_latency_seconds", { msg = "Ping" }, h1))

        -- 后续观测不应污染已写入的快照
        Metrics.observe(h1, 0.002)
        local exp1 = reg1:export()
        assert.are.equal(4, exp1[1].samples[1].count)

        local h2 = Metrics.new_histogram({ 0.01, 0.1, 1 })
        Metrics.observe(h2, 0.5)
        Metrics.observe(h2, 0.02)

        local reg2 = Metrics:new({ service = ".agent_1" })
        reg2:set_histogram("req_latency_seconds", { msg = "Ping" }, h2, "Ignored duplicate help")

        local h3 = Metrics.new_histogram({ 0.01, 0.1, 1 })
        local reg3 = Metrics:new()
        reg3:set_histogram("empty_latency_seconds", nil, h3, "Empty latency")

        local merged = Metrics.merge({ reg1:export(), reg2, reg3 })
        local rendered = Metrics.render(merged)
        local expected = table.concat({
            "# HELP empty_latency_seconds Empty latency",
            "# TYPE empty_latency_seconds histogram",
            'empty_latency_seconds_bucket{le="0.01"} 0',
            'empty_latency_seconds_bucket{le="0.1"} 0',
            'empty_latency_seconds_bucket{le="1"} 0',
            'empty_latency_seconds_bucket{le="+Inf"} 0',
            "empty_latency_seconds_sum 0",
            "empty_latency_seconds_count 0",
            "# HELP req_latency_seconds Request latency",
            "# TYPE req_latency_seconds histogram",
            'req_latency_seconds_bucket{msg="Ping",service=".agent_1",le="0.01"} 2',
            'req_latency_seconds_bucket{msg="Ping",service=".agent_1",le="0.1"} 4',
            'req_latency_seconds_bucket{msg="Ping",service=".agent_1",le="1"} 5',
            'req_latency_seconds_bucket{msg="Ping",service=".agent_1",le="+Inf"} 6',
            'req_latency_seconds_sum{msg="Ping",service=".agent_1"} 3.085',
            'req_latency_seconds_count{msg="Ping",service=".agent_1"} 6',
        }, "\n") .. "\n"
        assert.are.equal(expected, rendered)
    end)

    it("histogram 校验非法桶边界、观测值、le 标签与合并桶不一致错误", function()
        -- 非法桶定义
        assert.has_error(function() Metrics.new_histogram({}) end)
        assert.has_error(function() Metrics.new_histogram({ 0.1, 0.1 }) end)
        assert.has_error(function() Metrics.new_histogram({ 0.5, 0.1 }) end)
        assert.has_error(function() Metrics.new_histogram({ 0.1, math.huge }) end)
        assert.has_error(function() Metrics.new_histogram({ 0.1, 0 / 0 }) end)
        assert.has_error(function() Metrics.new_histogram({ [1] = 0.1, [3] = 1 }) end)

        -- 非法观测值
        local h = Metrics.new_histogram({ 0.1, 1 })
        assert.has_error(function() Metrics.observe(h, 0 / 0) end)
        assert.has_error(function() Metrics.observe(h, math.huge) end)
        assert.has_error(function() Metrics.observe(h, "0.1") end)

        -- 保留标签 le 与同族桶不一致
        local reg = Metrics:new()
        assert.has_error(function() reg:set_histogram("h", { le = "0.1" }, h) end)
        reg:set_histogram("h", { msg = "A" }, h)
        local h_other = Metrics.new_histogram({ 0.1, 2 })
        assert.has_error(function() reg:set_histogram("h", { msg = "B" }, h_other) end)

        -- 跨来源合并桶边界不一致断言失败
        local r1 = Metrics:new()
        r1:set_histogram("latency", { msg = "A" }, Metrics.new_histogram({ 0.01, 0.1 }))
        local r2 = Metrics:new()
        r2:set_histogram("latency", { msg = "A" }, Metrics.new_histogram({ 0.01, 0.5 }))
        assert.has_error(function()
            Metrics.merge({ r1:export(), r2:export() })
        end)

        -- 与 counter/gauge 类型冲突与畸形计数断言失败
        local rc = Metrics:new()
        rc:inc("latency")
        assert.has_error(function()
            Metrics.merge({ r1:export(), rc:export() })
        end)
        assert.has_error(function()
            Metrics.merge({
                {
                    {
                        name = "bad_hist",
                        type = "histogram",
                        samples = {
                            { labels = {}, bounds = { 0.1 }, counts = { 5 }, count = 2, sum = 0.5 },
                        },
                    },
                },
            })
        end)
    end)

    it("热更新后 Metrics.new 点调用仍绑定到已加载的最新类表而非候选表", function()
        local Scope = require("testkit.modules")
        local scope = Scope.new({
            ["hotfix"] = false,
            skynet = {
                pack = table.pack,
                ret = function() end,
            },
            ["skynet.debug"] = {
                reg_debugcmd = function() end,
            },
        })
        local ok, err = pcall(function()
            local hotfix = require("hotfix")
            local live_class = package.loaded["helper.metrics"]
            local reloaded, reload_err = hotfix.reload({ "helper.metrics" }, { skip_cache_clear = true })
            assert.is_nil(reload_err)
            assert.is_true(reloaded)

            local dot_inst = live_class.new({ service = "dot" })
            local colon_inst = live_class:new({ service = "colon" })
            local call_inst = live_class({ service = "call" })
            assert.are.equal(live_class, getmetatable(dot_inst))
            assert.are.equal(live_class, getmetatable(colon_inst))
            assert.are.equal(live_class, getmetatable(call_inst))

            dot_inst:inc("hotfix_total")
            assert.same({ { labels = { service = "dot" }, value = 1 } }, dot_inst:export()[1].samples)
        end)
        scope:restore()
        assert.is_nil(err)
        assert.is_true(ok)
    end)

    it("clock_start 与 clock_elapsed 优先使用 hpc，次选 now，时钟回退或缺失返回 0", function()
        local Scope = require("testkit.modules")
        local hpc_val = 1000000000
        local now_val = 200
        local scope_hpc = Scope.new({
            skynet = {
                hpc = function()
                    return hpc_val
                end,
            },
        })
        local s1, scale1 = Metrics.clock_start()
        assert.are.equal(1e9, scale1)
        hpc_val = hpc_val + 25000000
        assert.is_true(math.abs(Metrics.clock_elapsed(s1, scale1) - 0.025) < 1e-9)
        hpc_val = s1 - 10
        assert.are.equal(0, Metrics.clock_elapsed(s1, scale1))
        scope_hpc:restore()

        local scope_now = Scope.new({
            skynet = {
                now = function()
                    return now_val
                end,
            },
        })
        local s2, scale2 = Metrics.clock_start()
        assert.are.equal(100, scale2)
        now_val = now_val + 5
        assert.is_true(math.abs(Metrics.clock_elapsed(s2, scale2) - 0.05) < 1e-9)
        scope_now:restore()

        local scope_none = Scope.new({ skynet = {} })
        local s3, scale3 = Metrics.clock_start()
        assert.are.equal(0, s3)
        assert.are.equal(1, scale3)
        assert.are.equal(0, Metrics.clock_elapsed(s3, scale3))
        scope_none:restore()
    end)
end)
