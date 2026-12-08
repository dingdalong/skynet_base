local raw = require("agent_crypto")
local client_crypt = require("client.crypt")

local M = {}

M.random_bytes = raw.random_bytes
M.derive = raw.derive
M.sha256 = raw.sha256
M.hex_encode = client_crypt.hexencode
M.hex_decode = client_crypt.hexdecode
M.base64_encode = client_crypt.base64encode

---@param data string
---@return string
function M.sha256_hex(data)
    assert(type(data) == "string", "sha256 输入必须是字符串")
    return client_crypt.hexencode(raw.sha256(data))
end

---@param bytes_len integer
---@return string
function M.random_hex(bytes_len)
    return client_crypt.hexencode(raw.random_bytes(bytes_len))
end

---@param left any
---@param right any
---@return boolean
function M.equals(left, right)
    if type(left) ~= "string" or type(right) ~= "string" then
        return false
    end
    return raw.equals(left, right)
end

---@param text string
---@return string
function M.base64_decode(text)
    assert(type(text) == "string", "base64 输入必须是字符串")
    return client_crypt.base64decode((text:gsub("%s+", "")))
end

return M
