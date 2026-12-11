local raw = require("skynet_crypto")
local client_crypt = require("client.crypt")

local HMAC_BLOCK_SIZE = 64

local M = {}

M.random_bytes = raw.random_bytes
M.derive = raw.derive
M.sha256 = raw.sha256
M.hex_encode = client_crypt.hexencode
M.hex_decode = client_crypt.hexdecode
M.base64_encode = client_crypt.base64encode
M.base64_decode = client_crypt.base64decode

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

---使用 PEM 私钥（支持 RSA / ECDSA）做 SHA-256 签名，返回原始签名字节串。
---@param private_pem string
---@param data string
---@return string
function M.sign_pem(private_pem, data)
    assert(type(private_pem) == "string" and private_pem ~= "", "private_pem 必须是非空字符串")
    assert(type(data) == "string", "sign_pem 数据必须是字符串")
    return raw.sign_pem(private_pem, data)
end

---使用 PEM 公钥（支持 RSA / ECDSA）校验 SHA-256 签名。
---@param public_pem string
---@param data string
---@param signature string
---@return boolean
function M.verify_pem(public_pem, data, signature)
    assert(type(public_pem) == "string" and public_pem ~= "", "public_pem 必须是非空字符串")
    assert(type(data) == "string", "verify_pem 数据必须是字符串")
    assert(type(signature) == "string", "verify_pem 签名必须是字符串")
    return raw.verify_pem(public_pem, data, signature)
end

---AES-128/192/256-GCM 认证加密（12 字节 nonce），返回 `ciphertext, tag`（16 字节认证标签）。
---@param key string
---@param nonce string
---@param plaintext string
---@param aad string?
---@return string ciphertext
---@return string tag
function M.aes_gcm_encrypt(key, nonce, plaintext, aad)
    assert(type(key) == "string", "aes_gcm_encrypt 密钥必须是字符串")
    assert(type(nonce) == "string", "aes_gcm_encrypt nonce 必须是字符串")
    assert(type(plaintext) == "string", "aes_gcm_encrypt 明文必须是字符串")
    assert(aad == nil or type(aad) == "string", "aes_gcm_encrypt aad 必须是字符串或 nil")
    return raw.aes_gcm_encrypt(key, nonce, plaintext, aad)
end

---AES-128/192/256-GCM 认证解密（12 字节 nonce、16 字节 tag），认证失败返回 `nil, "auth_failed"`。
---@param key string
---@param nonce string
---@param ciphertext string
---@param tag string
---@param aad string?
---@return string? plaintext
---@return string? err
function M.aes_gcm_decrypt(key, nonce, ciphertext, tag, aad)
    assert(type(key) == "string", "aes_gcm_decrypt 密钥必须是字符串")
    assert(type(nonce) == "string", "aes_gcm_decrypt nonce 必须是字符串")
    assert(type(ciphertext) == "string", "aes_gcm_decrypt 密文必须是字符串")
    assert(type(tag) == "string", "aes_gcm_decrypt tag 必须是字符串")
    assert(aad == nil or type(aad) == "string", "aes_gcm_decrypt aad 必须是字符串或 nil")
    return raw.aes_gcm_decrypt(key, nonce, ciphertext, tag, aad)
end

return M
