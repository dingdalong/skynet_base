local skynet = require("skynet")
local socket = require("skynet.socket")
local dns = require("helper.dns")
local support = require("testkit.support")

local QTYPE_A = 1
local QTYPE_AAAA = 28

---@param packet string
---@return integer tid
---@return string name
---@return integer qtype
---@return integer qclass
---@return string qname_raw
local function parse_query(packet)
    local tid, _, _, _, _, _, offset = string.unpack(">HHHHHH", packet)
    local name_start = offset
    local labels = {}
    while true do
        local len
        len, offset = string.unpack("B", packet, offset)
        if len == 0 then
            break
        end
        labels[#labels + 1] = packet:sub(offset, offset + len - 1)
        offset = offset + len
    end
    local qname_raw = packet:sub(name_start, offset - 1)
    local qtype, qclass = string.unpack(">HH", packet, offset)
    return tid, table.concat(labels, "."):lower(), qtype, qclass, qname_raw
end

---@param tid integer
---@param qname_raw string
---@param qtype integer
---@param qclass integer
---@param rdata string?
---@return string
local function build_reply(tid, qname_raw, qtype, qclass, rdata)
    if not rdata then
        return string.pack(">HHHHHH", tid, 0x8183, 1, 0, 0, 0)
            .. qname_raw
            .. string.pack(">HH", qtype, qclass)
    end
    return string.pack(">HHHHHH", tid, 0x8180, 1, 1, 0, 0)
        .. qname_raw
        .. string.pack(">HH", qtype, qclass)
        .. qname_raw
        .. string.pack(">HHI4s2", qtype, qclass, 60, rdata)
end

---@param a integer
---@param b integer
---@param c integer
---@param d integer
---@return string
local function pack_ipv4(a, b, c, d)
    return string.pack("BBBB", a, b, c, d)
end

---@return string
local function pack_ipv6_doc1()
    return string.pack(">HHHHHHHH", 0x2001, 0x0db8, 0, 0, 0, 0, 0, 1)
end

skynet.start(function()
    local ok, failure = xpcall(function()
        skynet.timeout(1500, function()
            os.exit(99)
        end)

        local temp_dir = assert(os.getenv("DNS_TEST_TEMP_DIR"), "缺少 DNS_TEST_TEMP_DIR")
        local dns_port = assert(tonumber(os.getenv("DNS_TEST_PORT")), "缺少 DNS_TEST_PORT")
        local tcp_port = assert(tonumber(os.getenv("DNS_TEST_TCP_PORT")), "缺少 DNS_TEST_TCP_PORT")

        local query_count = 0
        local records = {
            ["svc-a.demo.svc.cluster.local"] = { [QTYPE_A] = pack_ipv4(10, 10, 0, 1) },
            ["v6only.demo.svc.cluster.local"] = { [QTYPE_AAAA] = pack_ipv6_doc1() },
            ["fqdn.example.test"] = { [QTYPE_A] = pack_ipv4(198, 51, 100, 7) },
        }

        local udp_fd
        udp_fd = socket.udp(function(packet, from)
            if #packet < 12 then
                return
            end
            local tid, name, qtype, qclass, qname_raw = parse_query(packet)
            query_count = query_count + 1
            if name == "blackhole.test" then
                return
            end
            local rec = records[name]
            local rdata = rec and rec[qtype] or nil
            socket.sendto(udp_fd, from, build_reply(tid, qname_raw, qtype, qclass, rdata))
        end, "127.0.0.1", dns_port)

        local listen_fd = assert(socket.listen("127.0.0.1", tcp_port))
        socket.start(listen_fd, function(client_fd)
            socket.start(client_fd)
            local line = socket.readline(client_fd)
            if line then
                socket.write(client_fd, line .. "\n")
            end
            socket.close(client_fd)
        end)

        local hosts_path = temp_dir .. "/hosts"
        local resolv_path = temp_dir .. "/resolv.conf"
        support.write(hosts_path, "127.0.0.9 hosts-hit.local\n")
        support.write(resolv_path, "search demo.svc.cluster.local cluster.local.\noptions timeout:2 ndots:5\n")

        dns.configure({
            nameserver = "127.0.0.1",
            port = dns_port,
            resolv_conf = resolv_path,
            hosts = hosts_path,
        })

        -- 1. hosts 命中（不发 UDP）。
        support.equal(dns.resolve("hosts-hit.local"), "127.0.0.9", "hosts 命中失败")
        support.equal(query_count, 0, "hosts 命中不应发起 UDP 查询")

        -- 2. search/ndots 展开、末尾点剥离与 IPv6 回退均经真实 skynet.dns 链路生效。
        support.equal(dns.resolve("svc-a"), "10.10.0.1", "search 短名解析失败")
        support.equal(dns.resolve("fqdn.example.test."), "198.51.100.7", "末尾带点域名解析失败")
        support.equal(dns.resolve("v6only"), "2001:db8:0:0:0:0:0:1", "IPv6 回退解析失败")

        -- 3. 确认真实系统 /etc/hosts 已被关闭（temp hosts 里不含 localhost，不应走真实 /etc/hosts）。
        local local_ip, local_err = dns.resolve("localhost", { timeout_ticks = 100 })
        assert(local_ip == nil and type(local_err) == "string", "不应绕过自定义 hosts 读取真实 /etc/hosts")

        -- 4. 不存在的域名在收到 NXDOMAIN 后迅速失败且错误包含域名。
        local miss_started = skynet.now()
        local miss_ip, miss_err = dns.resolve("missing.invalid", { timeout_ticks = 200 })
        local miss_elapsed = skynet.now() - miss_started
        assert(miss_ip == nil, "不存在的域名不应解析成功")
        support.contains(miss_err, "missing.invalid")
        assert(miss_elapsed < 100, "NXDOMAIN 应快速失败，实际 ticks=" .. tostring(miss_elapsed))

        -- 5. 黑洞 DNS 挂起期间按 timeout_ticks 超时，同时本节点 TCP 往返不被网络线程阻塞。
        local dns_done = false
        local bh_ip, bh_err, bh_elapsed
        local bh_started = skynet.now()
        skynet.fork(function()
            bh_ip, bh_err = dns.resolve("blackhole.test.", { timeout_ticks = 40 })
            bh_elapsed = skynet.now() - bh_started
            dns_done = true
        end)

        skynet.sleep(2)
        local tcp_started = skynet.now()
        local fd = assert(socket.open("127.0.0.1", tcp_port))
        assert(socket.write(fd, "ping\n"))
        local echo = socket.readline(fd)
        socket.close(fd)
        local tcp_elapsed = skynet.now() - tcp_started
        support.equal(echo, "ping", "DNS 挂起期间 TCP 往返应正常完成")
        assert(not dns_done, "TCP 往返完成时黑洞 DNS 应仍在等待")
        assert(tcp_elapsed < 20, "DNS 挂起不应阻塞网络线程，TCP 耗时 ticks=" .. tostring(tcp_elapsed))

        support.until_true(function()
            return dns_done
        end, "黑洞 DNS 应按 timeout_ticks 超时", 200)
        assert(bh_ip == nil, "黑洞 DNS 不应返回 IP")
        support.contains(bh_err, "blackhole.test.")
        assert(bh_elapsed >= 35 and bh_elapsed < 120, "黑洞 DNS 超时时间异常 ticks=" .. tostring(bh_elapsed))

        socket.close(listen_fd)
        socket.close(udp_fd)
        print("DNS_PROBE_OK")
    end, debug.traceback)
    if not ok then
        io.stderr:write(tostring(failure) .. "\n")
        io.stderr:flush()
        os.exit(1)
    end
    os.exit(0)
end)
