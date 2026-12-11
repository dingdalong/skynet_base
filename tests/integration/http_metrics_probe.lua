local skynet = require("skynet.manager")
local cluster = require("skynet.cluster")
local base_error = require("base_error")
local network_rpc = require("network.rpc")
local support = require("testkit.support")

skynet.start(function()
    local ok, failure = xpcall(function()
        skynet.timeout(1500, function() os.exit(99) end)

        local cluster_port = assert(tonumber(os.getenv("HTTP_METRICS_CLUSTER_PORT")))
        cluster.reload({
            app_node = "127.0.0.1:" .. tostring(cluster_port),
        })

        local local_svc = skynet.newservice("local_probe")
        support.equal(network_rpc.call(local_svc, "init", {}), base_error.succ, "local_probe 初始化应成功")

        local remote_worker = network_rpc.remote("app_node", "@ops_worker")

        -- 1. 验证本地 + 跨节点 network.rpc.call 与 KeyedQueue 真实并发串行化
        local done = 0
        local work_codes = {}
        for index = 1, 2 do
            skynet.fork(function()
                local code, reply = network_rpc.call(remote_worker, "work", "k1", "job_" .. tostring(index))
                work_codes[index] = { code = code, reply = reply }
                done = done + 1
            end)
        end
        for _ = 1, 200 do
            if done == 2 then break end
            skynet.sleep(2)
        end
        support.equal(done, 2, "两次并发 work 调用均应完成")
        support.equal(work_codes[1].code, base_error.succ, "第 1 次 work 调用应成功")
        support.equal(work_codes[2].code, base_error.succ, "第 2 次 work 调用应成功")

        -- 2. 验证远端 network.rpc.send（走 cluster.send 且不附加 lua 协议参数）
        support.equal(
            network_rpc.send(remote_worker, "notify", "push_ok", 42),
            base_error.succ,
            "跨节点 network.rpc.send 应成功投递"
        )

        -- 3. 验证 network.rpc.call_timeout 对慢远端按时返回超时
        local timeout_code = network_rpc.call_timeout(remote_worker, 10, "slow", 80)
        support.equal(timeout_code, base_error.timeout, "跨节点 call_timeout 应按期超时")

        -- 4. 验证 network.rpc.select_call 混合本地与远端并行扇出
        local mixed = network_rpc.select_call({
            local_svc = local_svc,
            remote_svc = remote_worker,
        }, 150, "ping_probe", "mix")
        support.equal(mixed.local_svc.code, base_error.succ, "select_call 本地目标应成功")
        support.equal(mixed.local_svc.value, "local:mix")
        support.equal(mixed.remote_svc.code, base_error.succ, "select_call 远端目标应成功")
        support.equal(mixed.remote_svc.value, "remote:mix")

        -- 5. 验证 select_call 中单个慢远端超时不影响本地快目标返回
        local partial = network_rpc.select_call({
            fast = local_svc,
            slow = remote_worker,
        }, 15, "slow", 80)
        support.equal(partial.fast.code, base_error.succ, "select_call 快速目标应成功")
        support.equal(partial.fast.value, "fast_ok")
        support.equal(partial.slow.code, base_error.timeout, "select_call 慢速目标应独立超时")

        -- 6. 轮询等待异步 timer 与 cluster.send 生效，验证全部辅助组件真实运行结果
        local state
        for _ = 1, 100 do
            local code, current = network_rpc.call(remote_worker, "get_state")
            support.equal(code, base_error.succ, "查询 ops_worker 状态应成功")
            state = current
            if state.timer_once == "boot" and state.timer_ticks >= 1 and state.notified == "push_ok:42" then
                break
            end
            skynet.sleep(2)
        end
        support.equal(state.timer_once, "boot", "Timer:after 应在真实 Skynet 运行时触发")
        assert(state.timer_ticks >= 1, "Timer:every 应在真实 Skynet 运行时周期触发")
        assert(state.events >= 2, "EventBus 应收到全部事件")
        support.equal(state.notified, "push_ok:42", "cluster.send 应精确投递 notify 命令及参数")
        support.equal(state.serial_completed, 2, "KeyedQueue 应完成全部串行任务")
        support.equal(state.serial_overlaps, 0, "KeyedQueue 同键并发不应产生重叠执行")
        support.equal(state.try_busy, true, "KeyedQueue:try_run 超出 max_pending 应返回 busy")
        support.equal(state.bucket_ok, true, "TokenBucket 应正确放行并限流")

        support.equal(network_rpc.call(local_svc, "close"), base_error.succ)
        skynet.kill(local_svc)

        io.stderr:write("HTTP_METRICS_PROBE_OK\n")
        io.stderr:flush()
    end, debug.traceback)
    if not ok then
        io.stderr:write(tostring(failure) .. "\n")
        io.stderr:flush()
    end
    os.exit(ok and 0 or 1)
end)
