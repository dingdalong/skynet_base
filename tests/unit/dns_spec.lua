local lfs = require("lfs")
local Scope = require("testkit.modules")

---@param path string
---@param content string
local function write_file(path, content)
    local handle <close> = assert(io.open(path, "wb"))
    assert(handle:write(content))
    assert(handle:flush())
end

describe("helper.dns", function()
    local temp_dir, resolv_path, hosts_path

    before_each(function()
        temp_dir = os.tmpname()
        os.remove(temp_dir)
        assert(lfs.mkdir(temp_dir))
        resolv_path = temp_dir .. "/resolv.conf"
        hosts_path = temp_dir .. "/hosts"
        write_file(hosts_path, "")
        write_file(resolv_path, "")
    end)

    after_each(function()
        os.remove(resolv_path)
        os.remove(hosts_path)
        lfs.rmdir(temp_dir)
    end)

    ---@param fake_resolve fun(name: string, ipv6: boolean): string?, string?
    ---@param extra_skynet table?
    ---@return table dns
    ---@return table scope
    ---@return table state_log
    local function setup_dns(fake_resolve, extra_skynet)
        local now_ticks = 100
        local calls = {}
        local server_calls = {}
        local flush_calls = 0
        local fake_dns = {
            DEFAULT_HOSTS = "/etc/hosts",
            server = function(addr, port)
                server_calls[#server_calls + 1] = { addr = addr, port = port }
            end,
            flush = function()
                flush_calls = flush_calls + 1
            end,
            resolve = function(name, ipv6)
                calls[#calls + 1] = { name = name, ipv6 = ipv6 == true }
                return fake_resolve(name, ipv6 == true)
            end,
        }
        local skynet_stub = {
            now = function()
                return now_ticks
            end,
            fork = function(fn)
                local co = coroutine.create(fn)
                local ok, err = coroutine.resume(co)
                assert(ok, tostring(err))
            end,
            sleep = function(ticks)
                now_ticks = now_ticks + ticks
            end,
            wakeup = function() end,
        }
        if extra_skynet then
            for k, v in pairs(extra_skynet) do
                skynet_stub[k] = v
            end
        end
        local scope = Scope.new({
            ["helper.dns"] = false,
            ["skynet.dns"] = fake_dns,
            skynet = skynet_stub,
        })
        local dns = require("helper.dns")
        dns.configure({
            resolv_conf = resolv_path,
            hosts = hosts_path,
        })
        local spy = {
            calls = calls,
            server_calls = server_calls,
            get_flushes = function()
                return flush_calls
            end,
            fake_dns = fake_dns,
            set_now = function(v)
                now_ticks = v
            end,
        }
        fake_dns.resolve = function(name, ipv6)
            spy.calls[#spy.calls + 1] = { name = name, ipv6 = ipv6 == true }
            return fake_resolve(name, ipv6 == true)
        end
        return dns, scope, spy
    end

    it("严格校验 IP 字面量与带括号 IPv6（去掉括号返回），并拦截非法主机名", function()
        local loaded_dns = false
        local scope = Scope.new({
            ["helper.dns"] = false,
            ["skynet.dns"] = setmetatable({}, {
                __index = function()
                    loaded_dns = true
                    error("不应加载或调用 skynet.dns")
                end,
            }),
            skynet = {},
        })
        finally(function()
            scope:restore()
        end)

        local dns = require("helper.dns")
        dns.configure({ resolv_conf = resolv_path, hosts = hosts_path })

        assert.are.equal("127.0.0.1", dns.resolve("127.0.0.1"))
        assert.are.equal("0.0.0.0", dns.resolve("0.0.0.0"))
        assert.are.equal("255.255.255.255", dns.resolve("255.255.255.255"))
        assert.are.equal("::1", dns.resolve("::1"))
        assert.are.equal("::", dns.resolve("::"))
        assert.are.equal("::1", dns.resolve("[::1]"))
        assert.are.equal("2001:db8::1", dns.resolve("[2001:db8::1]"))
        assert.are.equal("::ffff:127.0.0.1", dns.resolve("::ffff:127.0.0.1"))
        assert.are.equal("2001:0db8:85a3:0000:0000:8a2e:0370:7334",
            dns.resolve("2001:0db8:85a3:0000:0000:8a2e:0370:7334"))

        for _, invalid in ipairs({
            "",
            ".",
            "..",
            ".leading.test",
            "a..b",
            "a..",
            "-bad.test",
            "bad-.test",
            "999.999.999.999",
            "1.2.3",
            "01.2.3.4",
            "127.0.0.1.",
            "foo:bar",
            "[::1",
            "[127.0.0.1]",
            "[foo:bar]",
            "1::2::3",
            ":::",
            "1:2:3:4:5:6:7",
            "12345::1",
            string.rep("a", 64) .. ".test",
            string.rep("a.", 130) .. "com",
        }) do
            local ip, err = dns.resolve(invalid)
            assert.is_nil(ip, "非法输入不应解析成功: " .. invalid)
            assert.is_string(err)
            assert.is_truthy(err:find(invalid, 1, true), "错误信息应包含原输入: " .. tostring(err))
        end

        assert.is_false(loaded_dns)
    end)

    it("优先查自有 hosts 并在懒加载 skynet.dns 时关闭其内置 DEFAULT_HOSTS", function()
        write_file(hosts_path, [[
# comment line
127.0.0.9   Local.Alias   another.local.
::1         v6-only.local
invalid-ip  ignored.local
]])
        local dns, scope, spy = setup_dns(function()
            error("timeout or no answer")
        end)
        finally(function()
            scope:restore()
        end)

        -- 命中 hosts 不触发 skynet.dns，因此 DEFAULT_HOSTS 尚未被触碰。
        assert.are.equal("127.0.0.9", dns.resolve("local.alias"))
        assert.are.equal("127.0.0.9", dns.resolve("LOCAL.ALIAS."))
        assert.are.equal("127.0.0.9", dns.resolve("another.local"))
        assert.are.equal("::1", dns.resolve("v6-only.local"))
        assert.are.equal(0, #spy.calls)
        assert.are.equal("/etc/hosts", spy.fake_dns.DEFAULT_HOSTS)

        -- 首次真正远端查询时懒加载 skynet.dns 并关闭 DEFAULT_HOSTS。
        local ip, err = dns.resolve("not-in-hosts.example")
        assert.is_nil(ip)
        assert.is_truthy(err:find("not-in-hosts.example", 1, true))
        assert.is_false(spy.fake_dns.DEFAULT_HOSTS)
    end)

    it("按 glibc search/domain/ndots 与末尾点规则列出候选名，并去掉末尾点后再查询", function()
        write_file(resolv_path, [[
; comment
domain old.ignored.local
search default.svc.cluster.local svc.cluster.local cluster.local.
options timeout:2 ndots:5 attempts:2
]])
        local dns, scope, spy = setup_dns(function(name, ipv6)
            if not ipv6 and name == "api.example.com" then
                return "203.0.113.10"
            end
            if not ipv6 and name == "litellm.default.svc.cluster.local" then
                return "10.96.0.12"
            end
            if not ipv6 and name == "a.b.c.d.e.f" then
                return "198.51.100.5"
            end
            error("timeout or no answer")
        end)
        finally(function()
            scope:restore()
        end)

        -- 1. 末尾带点：只查去掉点后的本名，不拼 search。
        assert.are.equal("203.0.113.10", dns.resolve("api.example.com."))
        assert.same({ { name = "api.example.com", ipv6 = false } }, spy.calls)

        -- 2. 点数 < ndots：先拼 search（末尾点已去掉），最后查本名；且第一轮只查 IPv4。
        spy.calls = {}
        dns.configure({ resolv_conf = resolv_path, hosts = hosts_path })
        local ip, err = dns.resolve("api.example.com")
        assert.are.equal("203.0.113.10", ip)
        assert.is_nil(err)
        assert.same({
            { name = "api.example.com.default.svc.cluster.local", ipv6 = false },
            { name = "api.example.com.svc.cluster.local",         ipv6 = false },
            { name = "api.example.com.cluster.local",             ipv6 = false },
            { name = "api.example.com",                           ipv6 = false },
        }, spy.calls)

        -- 3. 短名命中首个 search 后缀。
        spy.calls = {}
        assert.are.equal("10.96.0.12", dns.resolve("litellm"))
        assert.same({
            { name = "litellm.default.svc.cluster.local", ipv6 = false },
        }, spy.calls)

        -- 4. 点数 >= ndots：先查本名，直接命中不拼 search。
        spy.calls = {}
        assert.are.equal("198.51.100.5", dns.resolve("a.b.c.d.e.f"))
        assert.same({
            { name = "a.b.c.d.e.f", ipv6 = false },
        }, spy.calls)

        -- 5. domain 指令同样生效。
        write_file(resolv_path, "domain corp.internal.\noptions ndots:2\n")
        dns.configure({ resolv_conf = resolv_path, hosts = hosts_path })
        spy.calls = {}
        local missing_ip = dns.resolve("svc")
        assert.is_nil(missing_ip)
        assert.same({
            { name = "svc.corp.internal", ipv6 = false },
            { name = "svc",               ipv6 = false },
            { name = "svc.corp.internal", ipv6 = true },
            { name = "svc",               ipv6 = true },
        }, spy.calls)
    end)

    it("IPv4/IPv6 两轮查询，记住成功名与类型，失效时回退并仅跳过失败组合", function()
        write_file(resolv_path, "search ns.local.\noptions ndots:2\n")
        local mode = "v6"
        local dns, scope, spy = setup_dns(function(name, ipv6)
            if mode == "v6" and ipv6 and name == "svc.ns.local" then
                return "2001:db8::9"
            end
            if mode == "v4_migrated" and not ipv6 and name == "svc.ns.local" then
                return "10.0.0.9"
            end
            error("timeout or no answer")
        end)
        finally(function()
            scope:restore()
        end)

        -- 第一轮 IPv4 全失败，第二轮 IPv6 命中 svc.ns.local 并记住 (svc.ns.local, true)。
        assert.are.equal("2001:db8::9", dns.resolve("svc"))
        assert.same({
            { name = "svc.ns.local", ipv6 = false },
            { name = "svc",          ipv6 = false },
            { name = "svc.ns.local", ipv6 = true },
        }, spy.calls)

        -- 下次直接按记住的名称与 IPv6 类型命中，仅发 1 次查询。
        spy.calls = {}
        assert.are.equal("2001:db8::9", dns.resolve("svc"))
        assert.same({
            { name = "svc.ns.local", ipv6 = true },
        }, spy.calls)

        -- 服务从纯 IPv6 迁移到 IPv4（同名不同族）：缓存命中失败后删记录回退，只跳过 (svc.ns.local, true)，成功查到 IPv4。
        mode = "v4_migrated"
        spy.calls = {}
        assert.are.equal("10.0.0.9", dns.resolve("svc"))
        assert.same({
            { name = "svc.ns.local", ipv6 = true },
            { name = "svc.ns.local", ipv6 = false },
        }, spy.calls)

        -- 更新后的记住记录生效。
        spy.calls = {}
        assert.are.equal("10.0.0.9", dns.resolve("svc"))
        assert.same({
            { name = "svc.ns.local", ipv6 = false },
        }, spy.calls)
    end)

    it("记住的名字达到 256 条上限时清空缓存，configure 同样清空缓存并透传 nameserver", function()
        write_file(resolv_path, "search s.local\noptions ndots:2\n")
        local dns, scope, spy = setup_dns(function(name, ipv6)
            if not ipv6 and name:match("^h%d+$") then
                return "10.1.0.1"
            end
            error("timeout or no answer")
        end)
        finally(function()
            scope:restore()
        end)

        for i = 1, 256 do
            assert.are.equal("10.1.0.1", dns.resolve("h" .. tostring(i)))
        end
        -- 第 1 个仍在缓存内：直接查本名（1 次查询）。
        spy.calls = {}
        assert.are.equal("10.1.0.1", dns.resolve("h1"))
        assert.are.equal(1, #spy.calls)
        assert.are.equal("h1", spy.calls[1].name)

        -- 写入第 257 个触发清空；h1 再次解析会重新走完整 search 候选序列。
        assert.are.equal("10.1.0.1", dns.resolve("h257"))
        spy.calls = {}
        assert.are.equal("10.1.0.1", dns.resolve("h1"))
        assert.same({
            { name = "h1.s.local", ipv6 = false },
            { name = "h1",         ipv6 = false },
        }, spy.calls)

        -- configure 清空缓存、调用 flush 并设置 nameserver/port。
        dns.configure({ nameserver = "127.0.0.1", port = 15353, resolv_conf = resolv_path, hosts = hosts_path })
        assert.are.equal(1, spy.get_flushes())
        assert.same({ { addr = "127.0.0.1", port = 15353 } }, spy.server_calls)
        spy.calls = {}
        assert.are.equal("10.1.0.1", dns.resolve("h1"))
        assert.are.equal(2, #spy.calls)
    end)

    it("兼容 skynet.dns 的抛异常与返回 nil, err 两种失败形式，并在 err 中携带域名", function()
        local mode = "return_nil"
        local dns, scope = setup_dns(function()
            if mode == "return_nil" then
                return nil, "illegal name"
            end
            error("timeout or no answer")
        end)
        finally(function()
            scope:restore()
        end)

        local ip1, err1 = dns.resolve("bad-return.example")
        assert.is_nil(ip1)
        assert.is_truthy(err1:find("bad-return.example", 1, true))
        assert.is_truthy(err1:find("illegal name", 1, true))

        mode = "throw"
        local ip2, err2 = dns.resolve("bad-throw.example")
        assert.is_nil(ip2)
        assert.is_truthy(err2:find("bad-throw.example", 1, true))
        assert.is_truthy(err2:find("timeout or no answer", 1, true))
    end)

    it("超时后主动唤醒查询协程并丢弃其返回的老缓存结果，非正数超时立即返回", function()
        local now_ticks = 100
        local woken_query = false
        local query_co
        local dns, scope, spy = setup_dns(function()
            query_co = coroutine.running()
            coroutine.yield("waiting_dns")
            -- 模拟 skynet.dns 被提前唤醒后从过期缓存强行返回旧 IP。
            return "9.9.9.9"
        end, {
            now = function()
                return now_ticks
            end,
            fork = function(fn)
                local co = coroutine.create(fn)
                local ok, tag = coroutine.resume(co)
                assert(ok, tostring(tag))
            end,
            sleep = function(ticks)
                now_ticks = now_ticks + ticks
            end,
            wakeup = function(co)
                if co == query_co then
                    woken_query = true
                    assert(coroutine.resume(co))
                end
            end,
        })
        finally(function()
            scope:restore()
        end)

        local ip, err = dns.resolve("slow.example", { timeout_ticks = 25 })
        assert.is_nil(ip)
        assert.is_true(woken_query)
        assert.is_truthy(err:find("slow.example", 1, true))
        assert.is_truthy(err:find("timeout", 1, true))

        -- 非正数超时不触发任何查询。
        spy.calls = {}
        local ip0, err0 = dns.resolve("zero.example", { timeout_ticks = 0 })
        assert.is_nil(ip0)
        assert.is_truthy(err0:find("zero.example", 1, true))
        assert.are.equal(0, #spy.calls)
    end)
end)
