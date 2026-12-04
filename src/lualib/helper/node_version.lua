local M = {}

---读取节点随产物交付的发布号和构建标识。
---@return string
function M.read()
    local file <close> = assert(io.open("VERSION", "r"))
    return assert(file:read("l"))
end

return M
