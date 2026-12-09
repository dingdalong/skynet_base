#include <lua.h>
#include <lauxlib.h>
#include <openssl/crypto.h>
#include <openssl/evp.h>
#include <openssl/rand.h>

static int random_bytes(lua_State *L) {
    lua_Integer length = luaL_checkinteger(L, 1);
    unsigned char bytes[64];
    luaL_argcheck(L, length >= 1 && length <= (lua_Integer)sizeof(bytes), 1, "invalid random length");
    if (RAND_bytes(bytes, (int)length) != 1)
        return luaL_error(L, "secure random generation failed");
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
                       sizeof(hash)) != 1)
        return luaL_error(L, "password derivation failed");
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
        digest_size != sizeof(digest))
        return luaL_error(L, "sha256 digest failed");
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

LUAMOD_API int luaopen_skynet_crypto(lua_State *L) {
    const luaL_Reg api[] = {
        {"random_bytes", random_bytes},
        {"derive", derive},
        {"sha256", sha256},
        {"equals", equals},
        {NULL, NULL},
    };
    luaL_newlib(L, api);
    return 1;
}
