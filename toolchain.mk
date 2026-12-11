LUA_DIR := $(abspath 3rd/skynet/3rd/lua)
LUACLIB_DIR := $(abspath luaclib)
MODULE_FLAGS := -O2 -Wall -fPIC -shared -pthread -I"$(LUA_DIR)"

.PHONY: build skynet cjson protobuf lfs luautf8 crypto

build: skynet cjson protobuf lfs luautf8 crypto

bin luaclib:
	@mkdir -p "$@"

skynet: | bin
	@$(MAKE) -C 3rd/skynet linux MALLOC_STATICLIB= SKYNET_DEFINES=-DNOUSE_JEMALLOC \
		TLS_MODULE=ltls TLS_INC=/usr/include TLS_LIB=/usr/lib
	@cp "$(LUA_DIR)/lua" bin/lua

cjson: | luaclib
	@$(MAKE) -C 3rd/lua-cjson TARGET="$(LUACLIB_DIR)/cjson.so" CC="$(CC)" \
		LUA_INCLUDE_DIR="$(LUA_DIR)" CJSON_CFLAGS="-fPIC -pthread -DMULTIPLE_THREADS" \
		CJSON_LDFLAGS="-shared -pthread"

protobuf: | luaclib
	@$(CC) $(MODULE_FLAGS) 3rd/lua-protobuf/pb.c -o luaclib/pb.so

lfs: | luaclib
	@$(CC) $(MODULE_FLAGS) 3rd/lfs/src/lfs.c -o luaclib/lfs.so

luautf8: | luaclib
	@$(CC) $(MODULE_FLAGS) 3rd/luautf8/lutf8lib.c -o luaclib/lua-utf8.so

crypto: | luaclib
	@$(CC) $(MODULE_FLAGS) -Wextra -Werror native/crypto.c -o luaclib/skynet_crypto.so -lcrypto
