-- 底座框架错误码：仅认领底座实际使用的 4 个具体数值，未来底座新增框架码统一分配 900–999 段。
---@enum base_error
local base_error = {
    succ = 1,
    call_fail = 17,
    timeout = 18,
    invalid_command = 19,
}

return base_error
