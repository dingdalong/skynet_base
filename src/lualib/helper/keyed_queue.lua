local class = require("class")

---@class helper.KeyedQueueEntry
---@field lock fun(fn: function, ...): ...
---@field refs integer 当前持有与排队的协程总数
---@field owner any 当前持有锁的协程标识（用于同协程重入豁免 max_pending）

---@class helper.KeyedQueueOptions
---@field max_pending integer? `try_run` 允许的最大在途+排队总数，默认 1
---@field queue_factory (fun(): fun(fn: function, ...): ...)? 可选锁工厂，默认 `require("skynet.queue")`
---@field running_fn (fun(): any)? 可选当前协程获取函数，默认 `coroutine.running`

---@class helper.KeyedQueue
---@field new fun(self: helper.KeyedQueue, opts?: helper.KeyedQueueOptions): helper.KeyedQueue
---@field entries table<any, helper.KeyedQueueEntry> 按键索引的活跃串行队列
---@field key_count integer 当前活跃键数量
---@field max_pending integer `try_run` 最大挂起上限
---@field queue_factory (fun(): fun(fn: function, ...): ...)?
---@field running_fn (fun(): any)?
local KeyedQueue = class()

-- 模块级共享 `<close>` 元表，避免每次调用分配闭包与元表，并动态转发至类方法以兼容热修。
local RELEASE_GUARD_MT = {
    __close = function(guard)
        guard.owner:_release(guard.key, guard.entry)
    end,
}

local OWNER_GUARD_MT = {
    __close = function(guard)
        guard.owner:_restore_owner(guard.entry, guard.prev_owner)
    end,
}

---@param ... any
---@return true
---@return any ...
local function prepend_true(...)
    return true, ...
end

---@param opts helper.KeyedQueueOptions?
function KeyedQueue:ctor(opts)
    assert(opts == nil or type(opts) == "table", "opts 必须是 table 或 nil")
    local max_pending = opts and opts.max_pending or 1
    assert(
        type(max_pending) == "number" and math.type(max_pending) == "integer" and max_pending >= 1,
        "max_pending 必须是大于等于 1 的整数"
    )
    local queue_factory = opts and opts.queue_factory or nil
    local running_fn = opts and opts.running_fn or nil
    assert(queue_factory == nil or type(queue_factory) == "function", "queue_factory 必须是函数或 nil")
    assert(running_fn == nil or type(running_fn) == "function", "running_fn 必须是函数或 nil")

    self.entries = {}
    self.key_count = 0
    self.max_pending = max_pending
    self.queue_factory = queue_factory
    self.running_fn = running_fn
end

---@return fun(fn: function, ...): ...
function KeyedQueue:_create_queue()
    if self.queue_factory then
        return self.queue_factory()
    end
    return require("skynet.queue")()
end

---@return any
function KeyedQueue:_running()
    if self.running_fn then
        return self.running_fn()
    end
    return (coroutine.running())
end

---@param key any
---@return helper.KeyedQueueEntry
function KeyedQueue:_acquire(key)
    local entry = self.entries[key]
    if not entry then
        entry = {
            lock = self:_create_queue(),
            refs = 0,
            owner = nil,
        }
        self.entries[key] = entry
        self.key_count = self.key_count + 1
    end
    entry.refs = entry.refs + 1
    return entry
end

---@param key any
---@param entry helper.KeyedQueueEntry
function KeyedQueue:_release(key, entry)
    entry.refs = entry.refs - 1
    if entry.refs == 0 and self.entries[key] == entry then
        self.entries[key] = nil
        self.key_count = self.key_count - 1
    end
end

---@param entry helper.KeyedQueueEntry
---@param prev_owner any
function KeyedQueue:_restore_owner(entry, prev_owner)
    entry.owner = prev_owner
end

---@param entry helper.KeyedQueueEntry
---@param fn function
---@param ... any
---@return any ...
function KeyedQueue:_invoke_locked(entry, fn, ...)
    local prev_owner = entry.owner
    entry.owner = self:_running()
    local owner_guard <close> = setmetatable({
        owner = self,
        entry = entry,
        prev_owner = prev_owner,
    }, OWNER_GUARD_MT)
    local _ = owner_guard
    return fn(...)
end

---按键串行执行函数，不设等待超时（避免破坏 `skynet.queue` 内部等待队列导致永久死锁）。
---@param key any
---@param fn function
---@param ... any
---@return any ...
function KeyedQueue:run(key, fn, ...)
    assert(key ~= nil and key == key, "key 不能为空")
    assert(type(fn) == "function", "fn 必须是函数")

    local entry = self:_acquire(key)
    local release_guard <close> = setmetatable({
        owner = self,
        key = key,
        entry = entry,
    }, RELEASE_GUARD_MT)
    local _ = release_guard
    return entry.lock(self._invoke_locked, self, entry, fn, ...)
end

---带背压限制的按键串行执行：若非当前持锁协程且 `pending(key) >= max_pending`，直接返回 `false, "busy"`。
---当前持锁协程重入时豁免 `max_pending`，与 `skynet.queue` 同协程可重入语义保持一致。
---@param key any
---@param fn function
---@param ... any
---@return boolean accepted
---@return any ...
function KeyedQueue:try_run(key, fn, ...)
    assert(key ~= nil and key == key, "key 不能为空")
    assert(type(fn) == "function", "fn 必须是函数")

    local entry = self.entries[key]
    if entry and entry.owner ~= self:_running() and entry.refs >= self.max_pending then
        return false, "busy"
    end

    entry = self:_acquire(key)
    local release_guard <close> = setmetatable({
        owner = self,
        key = key,
        entry = entry,
    }, RELEASE_GUARD_MT)
    local _ = release_guard
    return prepend_true(entry.lock(self._invoke_locked, self, entry, fn, ...))
end

---返回指定键当前在途与排队的总数。
---@param key any
---@return integer
function KeyedQueue:pending(key)
    if key == nil or key ~= key then
        return 0
    end
    local entry = self.entries[key]
    return entry and entry.refs or 0
end

---返回当前存在在途或排队任务的键数量。
---@return integer
function KeyedQueue:active_keys()
    return self.key_count
end

return KeyedQueue
