local M = {}

---@param prefix string
---@param name string?
---@return string
function M.format(prefix, name)
    local target = (type(name) == "string" and name ~= "") and name or "world"
    return string.format("%s, %s!", prefix, target)
end

return M
