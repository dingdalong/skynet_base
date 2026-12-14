#include <lauxlib.h>
#include <lua.h>
#include <openssl/bio.h>
#include <openssl/crypto.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/rand.h>
#include <string.h>

#define MAX_PEM_BYTES (64 * 1024)
#define MAX_SIG_BYTES 2048
#define MAX_GCM_PLAINTEXT_BYTES (16 * 1024 * 1024)
#define MAX_GCM_AAD_BYTES (1024 * 1024)
#define GCM_NONCE_BYTES 12
#define GCM_TAG_BYTES 16

static int no_password_cb(char *buf, int size, int rwflag, void *userdata) {
    (void)buf;
    (void)size;
    (void)rwflag;
    (void)userdata;
    return 0;
}

static const EVP_CIPHER *resolve_aes_gcm_cipher(size_t key_len) {
    switch (key_len) {
    case 16:
        return EVP_aes_128_gcm();
    case 24:
        return EVP_aes_192_gcm();
    case 32:
        return EVP_aes_256_gcm();
    default:
        return NULL;
    }
}

static int random_bytes(lua_State *L) {
    lua_Integer length = luaL_checkinteger(L, 1);
    unsigned char bytes[64];
    luaL_argcheck(L, length >= 1 && length <= (lua_Integer)sizeof(bytes), 1, "invalid random length");
    if (RAND_bytes(bytes, (int)length) != 1) {
        OPENSSL_cleanse(bytes, sizeof(bytes));
        ERR_clear_error();
        return luaL_error(L, "secure random generation failed");
    }
    lua_pushlstring(L, (const char *)bytes, (size_t)length);
    OPENSSL_cleanse(bytes, sizeof(bytes));
    return 1;
}

static int derive(lua_State *L) {
    size_t size, salt_size;
    const char *password = luaL_checklstring(L, 1, &size);
    const unsigned char *salt = (const unsigned char *)luaL_checklstring(L, 2, &salt_size);
    unsigned char hash[32];
    luaL_argcheck(L, size <= 256, 1, "invalid password length");
    luaL_argcheck(L, salt_size == 16, 2, "invalid salt length");
    /* Keep one derivation within a single worker VM and cap its memory. */
    if (EVP_PBE_scrypt(password, size, salt, salt_size, 32768, 8, 3, 64 * 1024 * 1024, hash,
                       sizeof(hash)) != 1) {
        OPENSSL_cleanse(hash, sizeof(hash));
        ERR_clear_error();
        return luaL_error(L, "password derivation failed");
    }
    lua_pushlstring(L, (const char *)hash, sizeof(hash));
    OPENSSL_cleanse(hash, sizeof(hash));
    return 1;
}

static int sha256(lua_State *L) {
    size_t size;
    const char *input = luaL_checklstring(L, 1, &size);
    unsigned char digest[32];
    unsigned int digest_size = 0;
    if (EVP_Digest(input, size, digest, &digest_size, EVP_sha256(), NULL) != 1 ||
        digest_size != sizeof(digest)) {
        OPENSSL_cleanse(digest, sizeof(digest));
        ERR_clear_error();
        return luaL_error(L, "sha256 digest failed");
    }
    lua_pushlstring(L, (const char *)digest, sizeof(digest));
    OPENSSL_cleanse(digest, sizeof(digest));
    return 1;
}

static int equals(lua_State *L) {
    size_t left_size, right_size;
    const char *left = luaL_checklstring(L, 1, &left_size);
    const char *right = luaL_checklstring(L, 2, &right_size);
    lua_pushboolean(L, left_size == right_size && CRYPTO_memcmp(left, right, left_size) == 0);
    return 1;
}

static int sign_pem(lua_State *L) {
    size_t pem_len, data_len;
    const char *pem = luaL_checklstring(L, 1, &pem_len);
    const char *data = luaL_checklstring(L, 2, &data_len);
    luaL_argcheck(L, pem_len > 0 && pem_len <= MAX_PEM_BYTES, 1, "invalid PEM length");

    BIO *bio = BIO_new_mem_buf(pem, (int)pem_len);
    if (!bio) {
        ERR_clear_error();
        return luaL_error(L, "failed to allocate PEM bio");
    }

    EVP_PKEY *pkey = PEM_read_bio_PrivateKey(bio, NULL, no_password_cb, NULL);
    BIO_free(bio);
    if (!pkey) {
        ERR_clear_error();
        return luaL_error(L, "invalid private key PEM");
    }

    EVP_MD_CTX *ctx = EVP_MD_CTX_new();
    if (!ctx) {
        EVP_PKEY_free(pkey);
        ERR_clear_error();
        return luaL_error(L, "failed to allocate digest context");
    }

    unsigned char sig[MAX_SIG_BYTES];
    size_t sig_len = 0;
    int ok = 0;

    if (EVP_DigestSignInit(ctx, NULL, EVP_sha256(), NULL, pkey) == 1 &&
        EVP_DigestSign(ctx, NULL, &sig_len, (const unsigned char *)data, data_len) == 1 &&
        sig_len > 0 && sig_len <= sizeof(sig)) {
        if (EVP_DigestSign(ctx, sig, &sig_len, (const unsigned char *)data, data_len) == 1)
            ok = 1;
    }

    EVP_MD_CTX_free(ctx);
    EVP_PKEY_free(pkey);
    if (!ok) {
        OPENSSL_cleanse(sig, sizeof(sig));
        ERR_clear_error();
        return luaL_error(L, "sign_pem failed");
    }

    lua_pushlstring(L, (const char *)sig, sig_len);
    OPENSSL_cleanse(sig, sizeof(sig));
    return 1;
}

static int verify_pem(lua_State *L) {
    size_t pem_len, data_len, sig_len;
    const char *pem = luaL_checklstring(L, 1, &pem_len);
    const char *data = luaL_checklstring(L, 2, &data_len);
    const char *sig = luaL_checklstring(L, 3, &sig_len);
    luaL_argcheck(L, pem_len > 0 && pem_len <= MAX_PEM_BYTES, 1, "invalid PEM length");

    BIO *bio = BIO_new_mem_buf(pem, (int)pem_len);
    if (!bio) {
        ERR_clear_error();
        return luaL_error(L, "failed to allocate PEM bio");
    }

    EVP_PKEY *pkey = PEM_read_bio_PUBKEY(bio, NULL, no_password_cb, NULL);
    BIO_free(bio);
    if (!pkey) {
        ERR_clear_error();
        return luaL_error(L, "invalid public key PEM");
    }

    EVP_MD_CTX *ctx = EVP_MD_CTX_new();
    if (!ctx) {
        EVP_PKEY_free(pkey);
        ERR_clear_error();
        return luaL_error(L, "failed to allocate digest context");
    }

    int verified = 0;
    if (EVP_DigestVerifyInit(ctx, NULL, EVP_sha256(), NULL, pkey) == 1) {
        int rc = EVP_DigestVerify(ctx, (const unsigned char *)sig, sig_len,
                                  (const unsigned char *)data, data_len);
        if (rc == 1)
            verified = 1;
    }
    ERR_clear_error();
    EVP_MD_CTX_free(ctx);
    EVP_PKEY_free(pkey);

    lua_pushboolean(L, verified);
    return 1;
}

static int aes_gcm_encrypt(lua_State *L) {
    size_t key_len, nonce_len, plain_len, aad_len = 0;
    const unsigned char *key = (const unsigned char *)luaL_checklstring(L, 1, &key_len);
    const unsigned char *nonce = (const unsigned char *)luaL_checklstring(L, 2, &nonce_len);
    const unsigned char *plain = (const unsigned char *)luaL_checklstring(L, 3, &plain_len);
    const unsigned char *aad = NULL;
    if (!lua_isnoneornil(L, 4))
        aad = (const unsigned char *)luaL_checklstring(L, 4, &aad_len);

    const EVP_CIPHER *cipher = resolve_aes_gcm_cipher(key_len);
    luaL_argcheck(L, cipher != NULL, 1, "AES-GCM key must be 16, 24, or 32 bytes");
    luaL_argcheck(L, nonce_len == GCM_NONCE_BYTES, 2, "AES-GCM nonce must be 12 bytes");
    luaL_argcheck(L, plain_len <= MAX_GCM_PLAINTEXT_BYTES, 3, "plaintext too large");
    luaL_argcheck(L, aad_len <= MAX_GCM_AAD_BYTES, 4, "aad too large");

    /* 先由 Lua 托管缓冲区，避免 lua_pushlstring OOM 时泄漏 malloc 堆内存。 */
    size_t alloc_len = plain_len > 0 ? plain_len : 1;
    luaL_Buffer out_buf;
    unsigned char *out = (unsigned char *)luaL_buffinitsize(L, &out_buf, alloc_len);

    EVP_CIPHER_CTX *ctx = EVP_CIPHER_CTX_new();
    if (!ctx) {
        ERR_clear_error();
        return luaL_error(L, "failed to allocate cipher context");
    }

    unsigned char tag[GCM_TAG_BYTES];
    int len = 0, fin_len = 0;
    int ok = 1;

    if (EVP_EncryptInit_ex(ctx, cipher, NULL, NULL, NULL) != 1 ||
        EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_IVLEN, GCM_NONCE_BYTES, NULL) != 1 ||
        EVP_EncryptInit_ex(ctx, NULL, NULL, key, nonce) != 1) {
        ok = 0;
    }
    if (ok && aad_len > 0) {
        int aad_out = 0;
        if (EVP_EncryptUpdate(ctx, NULL, &aad_out, aad, (int)aad_len) != 1)
            ok = 0;
    }
    if (ok && plain_len > 0) {
        if (EVP_EncryptUpdate(ctx, out, &len, plain, (int)plain_len) != 1)
            ok = 0;
    }
    if (ok && EVP_EncryptFinal_ex(ctx, out + len, &fin_len) != 1)
        ok = 0;
    if (ok && EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_GET_TAG, GCM_TAG_BYTES, tag) != 1)
        ok = 0;

    EVP_CIPHER_CTX_free(ctx);
    if (!ok) {
        OPENSSL_cleanse(out, alloc_len);
        OPENSSL_cleanse(tag, sizeof(tag));
        ERR_clear_error();
        return luaL_error(L, "aes_gcm_encrypt failed");
    }

    luaL_pushresultsize(&out_buf, (size_t)(len + fin_len));
    lua_pushlstring(L, (const char *)tag, sizeof(tag));
    OPENSSL_cleanse(tag, sizeof(tag));
    return 2;
}

static int aes_gcm_decrypt(lua_State *L) {
    size_t key_len, nonce_len, ct_len, tag_len, aad_len = 0;
    const unsigned char *key = (const unsigned char *)luaL_checklstring(L, 1, &key_len);
    const unsigned char *nonce = (const unsigned char *)luaL_checklstring(L, 2, &nonce_len);
    const unsigned char *ct = (const unsigned char *)luaL_checklstring(L, 3, &ct_len);
    const unsigned char *tag = (const unsigned char *)luaL_checklstring(L, 4, &tag_len);
    const unsigned char *aad = NULL;
    if (!lua_isnoneornil(L, 5))
        aad = (const unsigned char *)luaL_checklstring(L, 5, &aad_len);

    const EVP_CIPHER *cipher = resolve_aes_gcm_cipher(key_len);
    luaL_argcheck(L, cipher != NULL, 1, "AES-GCM key must be 16, 24, or 32 bytes");
    luaL_argcheck(L, nonce_len == GCM_NONCE_BYTES, 2, "AES-GCM nonce must be 12 bytes");
    luaL_argcheck(L, ct_len <= MAX_GCM_PLAINTEXT_BYTES, 3, "ciphertext too large");
    luaL_argcheck(L, tag_len == GCM_TAG_BYTES, 4, "AES-GCM tag must be 16 bytes");
    luaL_argcheck(L, aad_len <= MAX_GCM_AAD_BYTES, 5, "aad too large");

    size_t alloc_len = ct_len > 0 ? ct_len : 1;
    luaL_Buffer out_buf;
    unsigned char *out = (unsigned char *)luaL_buffinitsize(L, &out_buf, alloc_len);

    EVP_CIPHER_CTX *ctx = EVP_CIPHER_CTX_new();
    if (!ctx) {
        ERR_clear_error();
        return luaL_error(L, "failed to allocate cipher context");
    }

    unsigned char tag_buf[GCM_TAG_BYTES];
    memcpy(tag_buf, tag, GCM_TAG_BYTES);

    int len = 0, fin_len = 0;
    int ok = 1;

    if (EVP_DecryptInit_ex(ctx, cipher, NULL, NULL, NULL) != 1 ||
        EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_IVLEN, GCM_NONCE_BYTES, NULL) != 1 ||
        EVP_DecryptInit_ex(ctx, NULL, NULL, key, nonce) != 1) {
        ok = 0;
    }
    if (ok && aad_len > 0) {
        int aad_out = 0;
        if (EVP_DecryptUpdate(ctx, NULL, &aad_out, aad, (int)aad_len) != 1)
            ok = 0;
    }
    if (ok && ct_len > 0) {
        if (EVP_DecryptUpdate(ctx, out, &len, ct, (int)ct_len) != 1)
            ok = 0;
    }
    if (ok && EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_TAG, GCM_TAG_BYTES, tag_buf) != 1)
        ok = 0;
    if (ok && EVP_DecryptFinal_ex(ctx, out + len, &fin_len) != 1)
        ok = 0;

    EVP_CIPHER_CTX_free(ctx);
    OPENSSL_cleanse(tag_buf, sizeof(tag_buf));

    if (!ok) {
        OPENSSL_cleanse(out, alloc_len);
        ERR_clear_error();
        lua_pushnil(L);
        lua_pushliteral(L, "auth_failed");
        return 2;
    }

    luaL_pushresultsize(&out_buf, (size_t)(len + fin_len));
    return 1;
}

LUAMOD_API int luaopen_skynet_crypto(lua_State *L) {
    const luaL_Reg api[] = {
        {"random_bytes", random_bytes},
        {"derive", derive},
        {"sha256", sha256},
        {"equals", equals},
        {"sign_pem", sign_pem},
        {"verify_pem", verify_pem},
        {"aes_gcm_encrypt", aes_gcm_encrypt},
        {"aes_gcm_decrypt", aes_gcm_decrypt},
        {NULL, NULL},
    };
    luaL_newlib(L, api);
    return 1;
}
