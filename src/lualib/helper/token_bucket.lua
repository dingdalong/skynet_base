local class = require("class")

---@class helper.TokenBucket
---@field new fun(self: helper.TokenBucket, capacity: number, rate_per_sec: number, now_fn?: fun(): number): helper.TokenBucket
---@field capacity number 桶容量（最大令牌数）
---@field rate number 每秒补充令牌速率
---@field now_fn (fun(): number)? 可选单调时钟（单位：秒），默认使用 `skynet.now() / 100`
---@field available number 当前可用令牌数
---@field last_time number? 上次补充时间戳（单位：秒）
local TokenBucket = class()

---@param value any
---@return boolean
local function is_finite_number(value)
    return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

---@param capacity number
---@param rate_per_sec number
---@param now_fn (fun(): number)?
function TokenBucket:ctor(capacity, rate_per_sec, now_fn)
    assert(is_finite_number(capacity) and capacity > 0, "capacity 必须是大于 0 的有限数字")
    assert(is_finite_number(rate_per_sec) and rate_per_sec >= 0, "rate_per_sec 必须是非负有限数字")
    assert(now_fn == nil or type(now_fn) == "function", "now_fn 必须是函数或 nil")

    self.capacity = capacity
    self.rate = rate_per_sec
    self.now_fn = now_fn
    self.available = capacity
    self.last_time = nil
end

---@param now number?
---@return number
function TokenBucket:_resolve_now(now)
    if now ~= nil then
        assert(is_finite_number(now), "now 必须是有限数字")
        return now
    end
    local current = self.now_fn and self.now_fn() or (require("skynet").now() / 100)
    assert(is_finite_number(current), "单调时钟必须返回有限数字")
    return current
end

---@param now number?
function TokenBucket:_refill(now)
    local current = self:_resolve_now(now)
    if self.last_time == nil then
        self.last_time = current
        return
    end
    local dt = current - self.last_time
    if dt > 0 then
        self.last_time = current
        if self.rate > 0 and self.available < self.capacity then
            local next_tokens = self.available + dt * self.rate
            if next_tokens > self.capacity then
                next_tokens = self.capacity
            end
            self.available = next_tokens
        end
    end
end

---尝试消耗指定数量令牌，默认消耗 1。
---@param cost number?
---@param now number?
---@return boolean
function TokenBucket:allow(cost, now)
    if cost == nil then
        cost = 1
    end
    assert(is_finite_number(cost) and cost > 0, "cost 必须是大于 0 的有限数字")
    self:_refill(now)
    if self.available >= cost then
        self.available = self.available - cost
        return true
    end
    return false
end

---查询当前可用令牌数（会先按单调时间补充）。
---@param now number?
---@return number
function TokenBucket:tokens(now)
    self:_refill(now)
    return self.available
end

---重置桶为满容量并更新基准时间。
---@param now number?
function TokenBucket:reset(now)
    self.available = self.capacity
    if now ~= nil then
        self.last_time = self:_resolve_now(now)
    else
        self.last_time = nil
    end
end

return TokenBucket
