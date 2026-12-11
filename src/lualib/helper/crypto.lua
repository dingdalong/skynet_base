local raw = require("skynet_crypto")
local client_crypt = require("client.crypt")

local HMAC_BLOCK_SIZE = 64

local M = {}

M.random_bytes = raw.random_bytes
M.derive = raw.derive
M.sha256 = raw.sha256
M.hex_encode = client_crypt.hexencode
M.hex_decode = client_crypt.hexdecode

---@param data string
---@return string
function M.sha256_hex(data)
    assert(type(data) == "string", "sha256 输入必须是字符串")
    return client_crypt.hexencode(raw.sha256(data))
end

---RFC 2104 HMAC-SHA256，返回 32 字节原始摘要。
---@param key string
---@param data string
---@return string
function M.hmac_sha256(key, data)
    assert(type(key) == "string", "hmac_sha256 密钥必须是字符串")
    assert(type(data) == "string", "hmac_sha256 数据必须是字符串")
    if #key > HMAC_BLOCK_SIZE then
        key = raw.sha256(key)
    end
    if #key < HMAC_BLOCK_SIZE then
        key = key .. string.rep("\0", HMAC_BLOCK_SIZE - #key)
    end
    local ipad = {}
    local opad = {}
    for i = 1, HMAC_BLOCK_SIZE do
        local byte = key:byte(i)
        ipad[i] = string.char(byte ~ 0x36)
        opad[i] = string.char(byte ~ 0x5c)
    end
    local inner = raw.sha256(table.concat(ipad) .. data)
    return raw.sha256(table.concat(opad) .. inner)
end

---RFC 2104 HMAC-SHA256，返回 64 字符小写十六进制摘要。
---@param key string
---@param data string
---@return string
function M.hmac_sha256_hex(key, data)
    return client_crypt.hexencode(M.hmac_sha256(key, data))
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

return M
