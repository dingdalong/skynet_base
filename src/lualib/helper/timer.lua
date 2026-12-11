local class = require("class")

local TICKS_PER_SEC = 100
-- 单次 skynet.sleep 上限（60 秒），既避免 C int32 溢出，也限制 skynet.wakeup 遗留 "BREAK" 会话的最长存活时间。
local DEFAULT_MAX_SLEEP_TICKS = 6000
local HARD_MAX_SLEEP_TICKS = 214748364
local PUMP_ERROR_BACKOFF_TICKS = 10
local MAX_DELAY_SEC = 1e15

---@class helper.TimerEntry
---@field id integer 定时器唯一 ID
---@field deadline integer 目标触发时刻（tick，10ms）
---@field interval integer 周期触发间隔（tick），0 表示一次性定时器
---@field target table 回调目标对象
---@field method string 回调方法名（触发时在 target 上动态查找以兼容热修）
---@field args table 打包的回调参数
---@field heap_index integer 在最小堆中的 1-based 索引，0 表示不在堆中
---@field cancelled boolean 是否已取消或随定时器关闭而失效
---@field in_flight boolean 回调协程是否正在执行或排队执行（防周期任务重入叠协程）

---@class helper.TimerOptions
---@field now_fn (fun(): integer)? 单调 tick 时钟（10ms），默认 `skynet.now`
---@field sleep_fn (fun(ticks: integer, token: any): any)? 挂起函数，默认 `skynet.sleep`
---@field wakeup_fn (fun(token: any): any)? 唤醒函数，默认 `skynet.wakeup`
---@field fork_fn (fun(fn: fun()): any)? 协程派发函数，默认 `skynet.fork`
---@field log_tag string? 异常日志来源标签，默认 `SERVICE_NAME or "timer"`
---@field max_sleep_ticks integer? 单次睡眠分片上限（1..214748364），默认 6000

---@class helper.Timer
---@field new fun(self: helper.Timer, opts?: helper.TimerOptions): helper.Timer
---@field heap helper.TimerEntry[] 最小堆数组
---@field entries table<integer, helper.TimerEntry> 活跃及在途已出堆但尚未执行的定时器索引
---@field next_id integer 自增定时器 ID
---@field closed boolean 是否已关闭
---@field pump_running boolean 单泵循环协程是否存活
---@field sleep_token table? 当前睡眠唤醒令牌，nil 表示泵未在 sleep 中
---@field sleep_until integer? 当前睡眠计划醒来时刻（tick）
---@field in_flight_count integer 当前在途回调协程数量
---@field drain_waiters table[] 等待在途回调排空的唤醒令牌列表
---@field now_fn (fun(): integer)?
---@field sleep_fn (fun(ticks: integer, token: any): any)?
---@field wakeup_fn (fun(token: any): any)?
---@field fork_fn (fun(fn: fun()): any)?
---@field log_tag string
---@field max_sleep_ticks integer
local Timer = class()

local IN_FLIGHT_GUARD_MT = {
    __close = function(guard)
        guard.timer:_finish_fire(guard.entry)
    end,
}

---@param value any
---@return boolean
local function is_finite_number(value)
    return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

---将秒数安全转换为 Lua 整数 tick，避免浮点精度误差（如 0.14*100）与 Lua 5.5 浮点传参错误。
---@param seconds number
---@return integer
local function sec_to_ticks(seconds)
    local raw = seconds * TICKS_PER_SEC
    local rounded = math.floor(raw + 0.5)
    local ticks
    if math.abs(raw - rounded) < 1e-9 then
        ticks = rounded
    else
        ticks = math.ceil(raw)
    end
    local int_ticks = math.tointeger(ticks)
    assert(int_ticks ~= nil, "定时时长超出整数 tick 范围")
    return int_ticks
end

---@param a helper.TimerEntry
---@param b helper.TimerEntry
---@return boolean
local function entry_less(a, b)
    if a.deadline ~= b.deadline then
        return a.deadline < b.deadline
    end
    return a.id < b.id
end

---@param heap helper.TimerEntry[]
---@param idx integer
local function heap_sift_up(heap, idx)
    local entry = heap[idx]
    while idx > 1 do
        local parent_idx = idx // 2
        local parent = heap[parent_idx]
        if not entry_less(entry, parent) then
            break
        end
        heap[idx] = parent
        parent.heap_index = idx
        idx = parent_idx
    end
    heap[idx] = entry
    entry.heap_index = idx
end

---@param heap helper.TimerEntry[]
---@param idx integer
local function heap_sift_down(heap, idx)
    local count = #heap
    local entry = heap[idx]
    while true do
        local left = idx * 2
        if left > count then
            break
        end
        local smallest = left
        local right = left + 1
        if right <= count and entry_less(heap[right], heap[left]) then
            smallest = right
        end
        if not entry_less(heap[smallest], entry) then
            break
        end
        heap[idx] = heap[smallest]
        heap[idx].heap_index = idx
        idx = smallest
    end
    heap[idx] = entry
    entry.heap_index = idx
end

---@param heap helper.TimerEntry[]
---@param entry helper.TimerEntry
local function heap_push(heap, entry)
    local idx = #heap + 1
    heap[idx] = entry
    entry.heap_index = idx
    heap_sift_up(heap, idx)
end

---@param heap helper.TimerEntry[]
---@param entry helper.TimerEntry
local function heap_remove(heap, entry)
    local idx = entry.heap_index
    if idx <= 0 then
        return
    end
    local last_idx = #heap
    local last = heap[last_idx]
    heap[last_idx] = nil
    entry.heap_index = 0
    if idx < last_idx then
        heap[idx] = last
        last.heap_index = idx
        local parent_idx = idx // 2
        if parent_idx >= 1 and entry_less(last, heap[parent_idx]) then
            heap_sift_up(heap, idx)
        else
            heap_sift_down(heap, idx)
        end
    end
end

---@param heap helper.TimerEntry[]
---@return helper.TimerEntry?
local function heap_pop(heap)
    local top = heap[1]
    if top then
        heap_remove(heap, top)
    end
    return top
end

---@param opts helper.TimerOptions?
function Timer:ctor(opts)
    assert(opts == nil or type(opts) == "table", "opts 必须是 table 或 nil")
    local now_fn = opts and opts.now_fn or nil
    local sleep_fn = opts and opts.sleep_fn or nil
    local wakeup_fn = opts and opts.wakeup_fn or nil
    local fork_fn = opts and opts.fork_fn or nil
    local log_tag = opts and opts.log_tag or nil
    local max_sleep_ticks = opts and opts.max_sleep_ticks or DEFAULT_MAX_SLEEP_TICKS

    assert(now_fn == nil or type(now_fn) == "function", "now_fn 必须是函数或 nil")
    assert(sleep_fn == nil or type(sleep_fn) == "function", "sleep_fn 必须是函数或 nil")
    assert(wakeup_fn == nil or type(wakeup_fn) == "function", "wakeup_fn 必须是函数或 nil")
    assert(fork_fn == nil or type(fork_fn) == "function", "fork_fn 必须是函数或 nil")
    assert(log_tag == nil or (type(log_tag) == "string" and log_tag ~= ""), "log_tag 必须是非空字符串或 nil")
    assert(
        type(max_sleep_ticks) == "number"
        and math.type(max_sleep_ticks) == "integer"
        and max_sleep_ticks >= 1
        and max_sleep_ticks <= HARD_MAX_SLEEP_TICKS,
        "max_sleep_ticks 必须是 1..214748364 范围内的整数"
    )

    self.heap = {}
    self.entries = {}
    self.next_id = 0
    self.closed = false
    self.pump_running = false
    self.sleep_token = nil
    self.sleep_until = nil
    self.in_flight_count = 0
    self.drain_waiters = {}
    self.now_fn = now_fn
    self.sleep_fn = sleep_fn
    self.wakeup_fn = wakeup_fn
    self.fork_fn = fork_fn
    self.log_tag = log_tag or SERVICE_NAME or "timer"
    self.max_sleep_ticks = max_sleep_ticks
end

---@return integer
function Timer:_now()
    local raw_now = self.now_fn and self.now_fn() or require("skynet").now()
    assert(is_finite_number(raw_now), "now_fn 必须返回有限数字")
    local int_now = math.floor(raw_now)
    assert(math.type(int_now) == "integer", "tick 时钟值超出整数范围")
    return int_now
end

---@param ticks integer
---@param token table
function Timer:_sleep(ticks, token)
    if self.sleep_fn then
        self.sleep_fn(ticks, token)
    else
        require("skynet").sleep(ticks, token)
    end
end

---@param token table
function Timer:_wakeup(token)
    if self.wakeup_fn then
        self.wakeup_fn(token)
    else
        require("skynet").wakeup(token)
    end
end

---@param fn fun()
function Timer:_fork(fn)
    if self.fork_fn then
        self.fork_fn(fn)
    else
        require("skynet").fork(fn)
    end
end

function Timer:_wake_pump()
    local token = self.sleep_token
    if token then
        self.sleep_token = nil
        self:_wakeup(token)
    end
end

function Timer:_ensure_pump()
    if self.pump_running or self.closed or #self.heap == 0 then
        return
    end
    self.pump_running = true
    self:_fork(function()
        self:_pump()
    end)
end

---@param entry helper.TimerEntry
function Timer:_finish_fire(entry)
    entry.in_flight = false
    if self.in_flight_count > 0 then
        self.in_flight_count = self.in_flight_count - 1
    end
    if self.in_flight_count == 0 and #self.drain_waiters > 0 then
        local waiters = self.drain_waiters
        self.drain_waiters = {}
        for i = 1, #waiters do
            self:_wakeup(waiters[i])
        end
    end
end

---@param entry helper.TimerEntry
function Timer:_fire(entry)
    local _guard <close> = setmetatable({ timer = self, entry = entry }, IN_FLIGHT_GUARD_MT)
    local _ = _guard
    if entry.interval == 0 and self.entries[entry.id] == entry then
        self.entries[entry.id] = nil
    end
    if self.closed or entry.cancelled then
        return
    end
    local target = entry.target
    local method = entry.method
    local fn = target[method]
    if type(fn) ~= "function" then
        require("log").failure(
            self.log_tag,
            tostring(method),
            string.format("定时器回调方法不存在 method=%s", tostring(method))
        )
        return
    end
    local args = entry.args
    local ok, err = xpcall(fn, debug.traceback, target, table.unpack(args, 1, args.n))
    if not ok then
        require("log").failure(self.log_tag, method, err)
    end
end

---@param now integer
function Timer:_dispatch_due(now)
    local due = {}
    local heap = self.heap
    -- 先推进/重排最小堆，再统一通过 fork 派发回调，避免回调内重入或让出阻塞泵循环；
    -- 周期定时器若上一次回调仍在挂起执行（in_flight），本次跳过派发以防协程叠罗汉堆积。
    while #heap > 0 and heap[1].deadline <= now do
        local entry = heap_pop(heap)
        if entry then
            local skip_reentry = entry.interval > 0 and entry.in_flight
            if entry.interval > 0 then
                local next_deadline = entry.deadline + entry.interval
                if next_deadline <= now then
                    next_deadline = now + entry.interval
                end
                entry.deadline = next_deadline
                heap_push(heap, entry)
            end
            if not skip_reentry then
                due[#due + 1] = entry
            end
        end
    end

    for i = 1, #due do
        if self.closed then
            break
        end
        local entry = due[i]
        if not entry.cancelled then
            entry.in_flight = true
            self.in_flight_count = self.in_flight_count + 1
            self:_fork(function()
                self:_fire(entry)
            end)
        end
    end
end

function Timer:_pump()
    local ok, err = xpcall(function()
        while not self.closed and #self.heap > 0 do
            local now = self:_now()
            local top = self.heap[1]
            if top.deadline <= now then
                self:_dispatch_due(now)
            else
                local wait_ticks = top.deadline - now
                if wait_ticks > self.max_sleep_ticks then
                    wait_ticks = self.max_sleep_ticks
                end
                local chunk_ticks = math.tointeger(wait_ticks) or math.floor(wait_ticks)
                if chunk_ticks < 1 then
                    chunk_ticks = 1
                end
                -- 每次睡眠使用独立令牌，避免连续 wakeup 在 Skynet wakeup_queue 中误唤醒下一次睡眠。
                local token = {}
                self.sleep_token = token
                self.sleep_until = now + chunk_ticks
                self:_sleep(chunk_ticks, token)
                if self.sleep_token == token then
                    self.sleep_token = nil
                end
                self.sleep_until = nil
            end
        end
    end, debug.traceback)

    local sleep_ok = true
    if not ok then
        require("log").failure(self.log_tag, "pump", err)
        if not self.closed and #self.heap > 0 then
            -- 异常恢复前短暂退避，防止持续性故障导致泵协程热自旋；保留 sleep_token 供 close() 立即唤醒。
            local token = {}
            self.sleep_token = token
            self.sleep_until = math.mininteger
            sleep_ok = pcall(self._sleep, self, PUMP_ERROR_BACKOFF_TICKS, token)
            if self.sleep_token == token then
                self.sleep_token = nil
            end
        end
    end

    self.sleep_token = nil
    self.sleep_until = nil
    self.pump_running = false

    if not ok and sleep_ok and not self.closed and #self.heap > 0 then
        self:_ensure_pump()
    end
end

---@param delay_ticks integer
---@param interval_ticks integer
---@param target table
---@param method string
---@param ... any
---@return integer id
function Timer:_schedule(delay_ticks, interval_ticks, target, method, ...)
    assert(not self.closed, "定时器已关闭")
    assert(type(target) == "table", "定时器 target 必须是 table")
    assert(type(method) == "string" and method ~= "", "定时器 method 必须是非空字符串")
    assert(
        type(target[method]) == "function",
        string.format("定时器回调方法不存在 method=%s", method)
    )

    local id = self.next_id + 1
    self.next_id = id

    local now = self:_now()
    ---@type helper.TimerEntry
    local entry = {
        id = id,
        deadline = now + delay_ticks,
        interval = interval_ticks,
        target = target,
        method = method,
        args = table.pack(...),
        heap_index = 0,
        cancelled = false,
        in_flight = false,
    }

    self.entries[id] = entry
    heap_push(self.heap, entry)

    if not self.pump_running then
        self:_ensure_pump()
    elseif self.sleep_token and (self.sleep_until == nil or entry.deadline < self.sleep_until) then
        self:_wake_pump()
    end

    return id
end

---注册一次性延时定时器，返回定时器 ID。
---@param delay_sec number 延时秒数（>= 0）
---@param target table
---@param method string
---@param ... any
---@return integer id
function Timer:after(delay_sec, target, method, ...)
    assert(
        is_finite_number(delay_sec) and delay_sec >= 0 and delay_sec <= MAX_DELAY_SEC,
        "delay_sec 必须是非负有限数字"
    )
    local delay_ticks = sec_to_ticks(delay_sec)
    return self:_schedule(delay_ticks, 0, target, method, ...)
end

---注册周期定时器，返回定时器 ID。
---@param interval_sec number 周期间隔秒数（> 0）
---@param target table
---@param method string
---@param ... any
---@return integer id
function Timer:every(interval_sec, target, method, ...)
    assert(
        is_finite_number(interval_sec) and interval_sec > 0 and interval_sec <= MAX_DELAY_SEC,
        "interval_sec 必须是大于 0 的有限数字"
    )
    local interval_ticks = sec_to_ticks(interval_sec)
    if interval_ticks < 1 then
        interval_ticks = 1
    end
    return self:_schedule(interval_ticks, interval_ticks, target, method, ...)
end

---取消指定 ID 的定时器（幂等），返回是否取消了活跃定时器。
---@param id integer?
---@return boolean cancelled
function Timer:cancel(id)
    if id == nil then
        return false
    end
    local entry = self.entries[id]
    if not entry then
        return false
    end
    entry.cancelled = true
    self.entries[id] = nil
    if entry.heap_index > 0 then
        heap_remove(self.heap, entry)
    end
    return true
end

---关闭定时器并清理所有未触发与待派发回调，唤醒睡眠中的泵协程使其正常退出；
---若传入 `wait_timeout_sec > 0`，则最多等待该时长让在途回调协程自然排空，超时仍有残留则记告警。
---@param wait_timeout_sec number?
---@return integer remaining_in_flight
function Timer:close(wait_timeout_sec)
    if wait_timeout_sec ~= nil then
        assert(
            is_finite_number(wait_timeout_sec) and wait_timeout_sec >= 0 and wait_timeout_sec <= MAX_DELAY_SEC,
            "wait_timeout_sec 必须是非负有限数字或 nil"
        )
    end
    if not self.closed then
        self.closed = true
        for _, entry in pairs(self.entries) do
            entry.cancelled = true
            entry.heap_index = 0
        end
        self.heap = {}
        self.entries = {}
        self:_wake_pump()
    end

    if wait_timeout_sec ~= nil and wait_timeout_sec > 0 and self.in_flight_count > 0 then
        local deadline = self:_now() + sec_to_ticks(wait_timeout_sec)
        while self.in_flight_count > 0 do
            local remaining = deadline - self:_now()
            if remaining <= 0 then
                break
            end
            if remaining > self.max_sleep_ticks then
                remaining = self.max_sleep_ticks
            end
            local token = {}
            self.drain_waiters[#self.drain_waiters + 1] = token
            self:_sleep(remaining, token)
            -- 移除未消耗的令牌（例如因超时自然醒来时）
            for i = #self.drain_waiters, 1, -1 do
                if self.drain_waiters[i] == token then
                    table.remove(self.drain_waiters, i)
                    break
                end
            end
        end
        if self.in_flight_count > 0 then
            require("log").warn(
                self.log_tag,
                "close",
                "定时器关闭超时，仍有在途回调未退出 in_flight=%d",
                self.in_flight_count
            )
        end
    end
    return self.in_flight_count
end

---返回当前正在执行的在途回调协程数量。
---@return integer
function Timer:in_flight()
    return self.in_flight_count
end

---返回当前最小堆中待调度的定时器数量。
---@return integer
function Timer:size()
    return #self.heap
end

return Timer
