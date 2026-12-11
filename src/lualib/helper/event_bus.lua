local class = require("class")

---@class helper.EventListener
---@field id integer
---@field event any
---@field target table
---@field method string
---@field active boolean
---@field once boolean

---@class helper.EventBus
---@field new fun(self: helper.EventBus, log_tag?: string): helper.EventBus
---@field listeners table<any, helper.EventListener[]> 按事件名维护的有序监听者列表
---@field handles table<integer, helper.EventListener> 按句柄索引的活跃监听者
---@field by_target table<table, table<integer, helper.EventListener>> 按目标对象反查的监听者集合
---@field next_id integer 句柄自增序号
---@field log_tag string 异常日志来源标签
local EventBus = class()

---@param log_tag string?
function EventBus:ctor(log_tag)
    assert(log_tag == nil or (type(log_tag) == "string" and log_tag ~= ""), "log_tag 必须是非空字符串或 nil")
    self.listeners = {}
    self.handles = {}
    self.by_target = {}
    self.next_id = 0
    self.log_tag = log_tag or SERVICE_NAME or "event_bus"
end

---@param event any
---@param target table
---@param method string
---@param once boolean
---@return integer handle
function EventBus:_add_listener(event, target, method, once)
    assert(event ~= nil and event == event, "事件名不能为空")
    assert(type(target) == "table", "事件监听 target 必须是 table")
    assert(type(method) == "string" and method ~= "", "事件监听 method 必须是非空字符串")
    assert(
        type(target[method]) == "function",
        string.format("事件监听方法不存在 method=%s", method)
    )

    local id = self.next_id + 1
    self.next_id = id

    ---@type helper.EventListener
    local entry = {
        id = id,
        event = event,
        target = target,
        method = method,
        active = true,
        once = once,
    }

    local list = self.listeners[event]
    if not list then
        list = {}
        self.listeners[event] = list
    end
    list[#list + 1] = entry
    self.handles[id] = entry

    local target_entries = self.by_target[target]
    if not target_entries then
        target_entries = {}
        self.by_target[target] = target_entries
    end
    target_entries[id] = entry

    return id
end

---@param event any
---@param target table
---@param method string
---@return integer handle
function EventBus:on(event, target, method)
    return self:_add_listener(event, target, method, false)
end

---注册一次性事件监听：首次触发前自动退订，避免回调递归重入触发多次。
---@param event any
---@param target table
---@param method string
---@return integer handle
function EventBus:once(event, target, method)
    return self:_add_listener(event, target, method, true)
end

---@param event any
function EventBus:_compact_event(event)
    local list = self.listeners[event]
    if not list then
        return
    end
    local write_index = 0
    for i = 1, #list do
        local entry = list[i]
        if entry.active then
            write_index = write_index + 1
            list[write_index] = entry
        end
    end
    for i = write_index + 1, #list do
        list[i] = nil
    end
    if write_index == 0 then
        self.listeners[event] = nil
    end
end

---@param entry helper.EventListener
function EventBus:_deactivate_entry(entry)
    entry.active = false
    self.handles[entry.id] = nil
    local target_entries = self.by_target[entry.target]
    if target_entries then
        target_entries[entry.id] = nil
        if next(target_entries) == nil then
            self.by_target[entry.target] = nil
        end
    end
end

---取消订阅：支持 `off(handle)` 或 `off(event, target, method)` 两种调用形式。
---@param event_or_handle any
---@param target table?
---@param method string?
---@return boolean removed
function EventBus:off(event_or_handle, target, method)
    if target == nil and method == nil then
        local entry = self.handles[event_or_handle]
        if not entry then
            return false
        end
        self:_deactivate_entry(entry)
        self:_compact_event(entry.event)
        return true
    end

    assert(event_or_handle ~= nil and event_or_handle == event_or_handle, "事件名不能为空")
    assert(type(target) == "table", "target 必须是 table")
    assert(type(method) == "string" and method ~= "", "method 必须是非空字符串")

    local list = self.listeners[event_or_handle]
    if not list then
        return false
    end

    local removed = false
    for i = 1, #list do
        local entry = list[i]
        if entry.active and entry.target == target and entry.method == method then
            self:_deactivate_entry(entry)
            removed = true
        end
    end
    if removed then
        self:_compact_event(event_or_handle)
    end
    return removed
end

---移除指定对象在所有事件上的订阅，返回移除数量。
---@param target table
---@return integer removed_count
function EventBus:off_target(target)
    assert(type(target) == "table", "target 必须是 table")
    local target_entries = self.by_target[target]
    if not target_entries then
        return 0
    end

    local affected_events = {}
    local removed_count = 0
    for id, entry in pairs(target_entries) do
        entry.active = false
        self.handles[id] = nil
        affected_events[entry.event] = true
        removed_count = removed_count + 1
    end
    self.by_target[target] = nil

    for event in pairs(affected_events) do
        self:_compact_event(event)
    end
    return removed_count
end

---派发事件：基于快照遍历，跳过已被取消的监听者；回调通过 `target[method]` 动态查找以支持热修。
---@param event any
---@param ... any
function EventBus:emit(event, ...)
    local list = self.listeners[event]
    if not list or #list == 0 then
        return
    end

    local snapshot = {}
    local count = #list
    for i = 1, count do
        snapshot[i] = list[i]
    end

    local need_compact = false
    for i = 1, count do
        local entry = snapshot[i]
        if entry.active then
            if entry.once then
                self:_deactivate_entry(entry)
                need_compact = true
            end
            local fn = entry.target[entry.method]
            if type(fn) ~= "function" then
                require("log").failure(
                    self.log_tag,
                    tostring(entry.method),
                    string.format("事件回调方法不存在 event=%s method=%s", tostring(event), tostring(entry.method))
                )
            else
                local ok, err = xpcall(fn, debug.traceback, entry.target, ...)
                if not ok then
                    require("log").failure(self.log_tag, entry.method, err)
                end
            end
        end
    end
    if need_compact then
        self:_compact_event(event)
    end
end

---清空所有订阅（同步失效所有在途 emit 快照中的剩余监听者）。
function EventBus:clear()
    for _, entry in pairs(self.handles) do
        entry.active = false
    end
    self.listeners = {}
    self.handles = {}
    self.by_target = {}
end

return EventBus
