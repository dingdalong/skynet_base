LUA_DIR := $(abspath 3rd/skynet/3rd/lua)
LUACLIB_DIR := $(abspath luaclib)
NATIVE_DIR := ../../common/native/agent_runtime
NATIVE_BUILD := $(abspath build/native)
MODULE_FLAGS := -O2 -Wall -fPIC -shared -pthread -I"$(LUA_DIR)"

.PHONY: build skynet cjson protobuf lfs native process filesystem crypto archive test-native

build: skynet cjson protobuf lfs process filesystem crypto archive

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

native: | bin
	@$(MAKE) -C "$(NATIVE_DIR)" BUILD_DIR="$(NATIVE_BUILD)" CC="$(CC)" \
		"$(NATIVE_BUILD)/libagent_runtime.a" "$(NATIVE_BUILD)/process_launcher"
	@cp "$(NATIVE_BUILD)/process_launcher" bin/

process filesystem: native | luaclib
	@$(CC) $(MODULE_FLAGS) -Wextra -I"$(NATIVE_DIR)" "native/$@.c" \
		"$(NATIVE_BUILD)/libagent_runtime.a" -o "luaclib/agent_$@.so"

crypto: | luaclib
	@$(CC) $(MODULE_FLAGS) -Wextra -Werror native/crypto.c -o luaclib/agent_crypto.so -lcrypto

archive: | luaclib
	@$(CC) $(MODULE_FLAGS) -Wextra -Werror native/archive.c -o luaclib/agent_archive.so -larchive

test-native:
	@$(MAKE) -C "$(NATIVE_DIR)" BUILD_DIR="$(NATIVE_BUILD)" CC="$(CC)" test
