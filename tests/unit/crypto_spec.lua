local crypto = require("helper.crypto")

describe("helper.crypto", function()
    it("OpenSSL SHA-256 与标准测试向量一致", function()
        assert.are.equal(32, #crypto.sha256(""))
        assert.are.equal("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", crypto.sha256_hex(""))
        assert.are.equal("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", crypto.sha256_hex("abc"))
    end)

    it("random_bytes 与 random_hex 生成受限长度随机值", function()
        assert.are.equal(16, #crypto.random_bytes(16))
        local a = crypto.random_hex(32)
        local b = crypto.random_hex(32)
        assert.are.equal(64, #a)
        assert.matches("^[0-9a-f]+$", a)
        assert.are_not.equal(a, b)
        assert.has_error(function() crypto.random_bytes(0) end)
        assert.has_error(function() crypto.random_bytes(65) end)
    end)

    it("equals 常量时间比较支持空值和非字符串防御", function()
        assert.is_true(crypto.equals("secret-1", "secret-1"))
        assert.is_true(crypto.equals("", ""))
        assert.is_false(crypto.equals("secret-1", "secret-2"))
        assert.is_false(crypto.equals("short", "longer"))
        assert.is_false(crypto.equals(nil, "x"))
        assert.is_false(crypto.equals("x", 123))
    end)

    it("derive 经 OpenSSL scrypt 稳定派生 32 字节密钥", function()
        local salt = crypto.random_bytes(16)
        local d1 = crypto.derive("demo-pass", salt)
        local d2 = crypto.derive("demo-pass", salt)
        local d3 = crypto.derive("other-pass", salt)
        assert.are.equal(32, #d1)
        assert.is_true(crypto.equals(d1, d2))
        assert.is_false(crypto.equals(d1, d3))
    end)

    it("hex 编解码可逆", function()
        local raw = "\x00\x01\xfe\xffhello"
        assert.are.equal(raw, crypto.hex_decode(crypto.hex_encode(raw)))
    end)

    it("hmac_sha256 与 RFC 4231 全部 7 组标准测试向量及边界密钥长度一致", function()
        local vectors = {
            -- RFC 4231 Test Case 1
            {
                key = string.rep("\x0b", 20),
                data = "Hi There",
                hex = "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7",
            },
            -- RFC 4231 Test Case 2
            {
                key = "Jefe",
                data = "what do ya want for nothing?",
                hex = "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843",
            },
            -- RFC 4231 Test Case 3
            {
                key = string.rep("\xaa", 20),
                data = string.rep("\xdd", 50),
                hex = "773ea91e36800e46854db8ebd09181a72959098b3ef8c122d9635514ced565fe",
            },
            -- RFC 4231 Test Case 4
            {
                key = crypto.hex_decode("0102030405060708090a0b0c0d0e0f10111213141516171819"),
                data = string.rep("\xcd", 50),
                hex = "82558a389a443c0ea4cc819899f2083a85f0faa3e578f8077a2e3ff46729665b",
            },
            -- RFC 4231 Test Case 5 (完整 32 字节摘要；RFC 截断前 128 位为 a3b6167473100ee06e0c796c2955552b)
            {
                key = string.rep("\x0c", 20),
                data = "Test With Truncation",
                hex = "a3b6167473100ee06e0c796c2955552bfa6f7c0a6a8aef8b93f860aab0cd20c5",
            },
            -- RFC 4231 Test Case 6 (#key == 131 > 64)
            {
                key = string.rep("\xaa", 131),
                data = "Test Using Larger Than Block-Size Key - Hash Key First",
                hex = "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54",
            },
            -- RFC 4231 Test Case 7 (#key == 131 > 64, 长数据)
            {
                key = string.rep("\xaa", 131),
                data = "This is a test using a larger than block-size key and a larger than block-size data."
                    .. " The key needs to be hashed before being used by the HMAC algorithm.",
                hex = "9b09ffa71b942fcb27635fbcd5b0e944bfdc63644f0713938a7f51535c3a35e2",
            },
            -- 恰好等于块长度 (#key == 64，不应预哈希)
            {
                key = string.rep("\xab", 64),
                data = "exact block size key",
                hex = "2cc02d0d8359c2e5b6658850aab55c06b2d6c5671826e43967adfff341288dc4",
            },
            -- 空密钥与空数据
            {
                key = "",
                data = "",
                hex = "b613679a0814d9ec772f95d778c35fc5ff1697c493715653c6c712144292c5ad",
            },
        }

        for _, vec in ipairs(vectors) do
            local digest = crypto.hmac_sha256(vec.key, vec.data)
            assert.are.equal(32, #digest)
            local hex = crypto.hmac_sha256_hex(vec.key, vec.data)
            assert.are.equal(64, #hex)
            assert.matches("^[0-9a-f]+$", hex)
            assert.are.equal(vec.hex, hex)
            assert.are.equal(crypto.hex_decode(vec.hex), digest)
        end

        assert.has_error(function() crypto.hmac_sha256(nil, "data") end)
        assert.has_error(function() crypto.hmac_sha256("key", 123) end)
        assert.has_error(function() crypto.hmac_sha256_hex(123, "data") end)
    end)

    it("base64 编解码可逆", function()
        local raw = "\x00\x01hello world\xff"
        local encoded = crypto.base64_encode(raw)
        assert.are.equal(raw, crypto.base64_decode(encoded))
    end)

    it("sign_pem 与 verify_pem 支持 RSA 与 ECDSA 公私钥验签并拦截篡改", function()
        local function read_cmd(cmd)
            local p = assert(io.popen(cmd, "r"))
            local out = p:read("a")
            p:close()
            return out
        end

        local rsa_priv = read_cmd("openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 2>/dev/null")
        local tmp_rsa = os.tmpname()
        local f1 <close> = assert(io.open(tmp_rsa, "wb"))
        f1:write(rsa_priv)
        f1:close()
        local rsa_pub = read_cmd("openssl pkey -in " .. tmp_rsa .. " -pubout 2>/dev/null")
        os.remove(tmp_rsa)

        local rsa_sig = crypto.sign_pem(rsa_priv, "order_id=1001&amount=600")
        assert.is_true(#rsa_sig > 0)
        assert.is_true(crypto.verify_pem(rsa_pub, "order_id=1001&amount=600", rsa_sig))
        assert.is_false(crypto.verify_pem(rsa_pub, "order_id=1001&amount=601", rsa_sig))
        assert.is_false(crypto.verify_pem(rsa_pub, "order_id=1001&amount=600", "bad-sig"))

        local ec_priv = read_cmd("openssl ecparam -name prime256v1 -genkey -noout 2>/dev/null")
        local tmp_ec = os.tmpname()
        local f2 <close> = assert(io.open(tmp_ec, "wb"))
        f2:write(ec_priv)
        f2:close()
        local ec_pub = read_cmd("openssl pkey -in " .. tmp_ec .. " -pubout 2>/dev/null")
        os.remove(tmp_ec)

        local ec_sig = crypto.sign_pem(ec_priv, "payload-ecdsa")
        assert.is_true(#ec_sig > 0)
        assert.is_true(crypto.verify_pem(ec_pub, "payload-ecdsa", ec_sig))
        assert.is_false(crypto.verify_pem(ec_pub, "payload-tampered", ec_sig))
        assert.is_false(crypto.verify_pem(rsa_pub, "payload-ecdsa", ec_sig))

        assert.has_error(function() crypto.verify_pem("not-a-pem", "x", "y") end)
        assert.has_error(function() crypto.sign_pem("not-a-pem", "x") end)
    end)

    it("aes_gcm_encrypt 与 aes_gcm_decrypt 支持 128/192/256 位密钥与 AAD，并拦截篡改", function()
        for _, key_len in ipairs({ 16, 24, 32 }) do
            local key = crypto.random_bytes(key_len)
            local nonce = crypto.random_bytes(12)
            local plain = "sensitive game payload " .. tostring(key_len)
            local aad = "header:v1"

            local ct, tag = crypto.aes_gcm_encrypt(key, nonce, plain, aad)
            assert.are.equal(#plain, #ct)
            assert.are.equal(16, #tag)

            local dec, err = crypto.aes_gcm_decrypt(key, nonce, ct, tag, aad)
            assert.is_nil(err)
            assert.are.equal(plain, dec)

            -- 篡改密文 / tag / AAD 均认证失败
            local bad_ct = string.char(ct:byte(1) ~ 0x01) .. ct:sub(2)
            local dec_bad_ct, err_ct = crypto.aes_gcm_decrypt(key, nonce, bad_ct, tag, aad)
            assert.is_nil(dec_bad_ct)
            assert.are.equal("auth_failed", err_ct)

            local bad_tag = string.char(tag:byte(1) ~ 0x01) .. tag:sub(2)
            local dec_bad_tag, err_tag = crypto.aes_gcm_decrypt(key, nonce, ct, bad_tag, aad)
            assert.is_nil(dec_bad_tag)
            assert.are.equal("auth_failed", err_tag)

            local dec_bad_aad, err_aad = crypto.aes_gcm_decrypt(key, nonce, ct, tag, "header:v2")
            assert.is_nil(dec_bad_aad)
            assert.are.equal("auth_failed", err_aad)
        end

        -- 空明文无 AAD
        local key = crypto.random_bytes(32)
        local nonce = crypto.random_bytes(12)
        local ct, tag = crypto.aes_gcm_encrypt(key, nonce, "")
        assert.are.equal("", ct)
        assert.are.equal(16, #tag)
        assert.are.equal("", crypto.aes_gcm_decrypt(key, nonce, ct, tag))

        -- 超过 LUAL_BUFFERSIZE 的大明文验证 luaL_Buffer 动态托管路径（成功与认证失败清理）
        local big_plain = string.rep("0123456789abcdef", 4096)
        local big_ct, big_tag = crypto.aes_gcm_encrypt(key, nonce, big_plain, "big-aad")
        assert.are.equal(#big_plain, #big_ct)
        local big_dec, big_err = crypto.aes_gcm_decrypt(key, nonce, big_ct, big_tag, "big-aad")
        assert.is_nil(big_err)
        assert.are.equal(big_plain, big_dec)
        local big_bad, big_bad_err = crypto.aes_gcm_decrypt(key, nonce, big_ct, big_tag, "wrong-aad")
        assert.is_nil(big_bad)
        assert.are.equal("auth_failed", big_bad_err)

        -- 非法密钥/nonce/tag 长度
        assert.has_error(function() crypto.aes_gcm_encrypt("short", nonce, "x") end)
        assert.has_error(function() crypto.aes_gcm_encrypt(key, "short", "x") end)
        assert.has_error(function() crypto.aes_gcm_decrypt(key, nonce, "x", "short") end)
    end)
end)
