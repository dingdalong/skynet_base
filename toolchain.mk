SHELL := /bin/sh
.DEFAULT_GOAL := help

PROJECT_ROOT := $(CURDIR)
TOOLCHAIN_MAKEFILE := $(firstword $(MAKEFILE_LIST))
SKYNET_DIR := $(PROJECT_ROOT)/3rd/skynet
LUA_DIR := $(SKYNET_DIR)/3rd/lua
CJSON_DIR := $(PROJECT_ROOT)/3rd/lua-cjson
PROTOBUF_DIR := $(PROJECT_ROOT)/3rd/lua-protobuf
LFS_DIR := $(PROJECT_ROOT)/3rd/lfs
LUACLIB_DIR := $(PROJECT_ROOT)/luaclib
NATIVE_DIR := $(PROJECT_ROOT)/../../common/native/agent_runtime
TEMPLATE_BINDINGS := $(PROJECT_ROOT)/native
NATIVE_BUILD := $(PROJECT_ROOT)/build/native

CC ?= cc
UNAME_S := $(shell uname -s)
MINGW_CC ?= x86_64-w64-mingw32-gcc

ifeq ($(UNAME_S),Darwin)
OPENSSL_PREFIX ?= $(shell brew --prefix openssl 2>/dev/null)
DETECTED_PLATFORM := macosx
CJSON_CFLAGS := -fPIC -pthread -DMULTIPLE_THREADS
CJSON_LDFLAGS := -bundle -undefined dynamic_lookup -pthread
PROTOBUF_CFLAGS := -fPIC -pthread
PROTOBUF_LDFLAGS := -bundle -undefined dynamic_lookup -pthread
LFS_CFLAGS := -fPIC -pthread
LFS_LDFLAGS := -bundle -undefined dynamic_lookup -pthread
else ifeq ($(UNAME_S),FreeBSD)
OPENSSL_PREFIX ?= /usr/local
DETECTED_PLATFORM := freebsd
CJSON_CFLAGS := -fPIC -pthread -DMULTIPLE_THREADS
CJSON_LDFLAGS := -shared -pthread
PROTOBUF_CFLAGS := -fPIC -pthread
PROTOBUF_LDFLAGS := -shared -pthread
LFS_CFLAGS := -fPIC -pthread
LFS_LDFLAGS := -shared -pthread
else ifeq ($(UNAME_S),Linux)
DETECTED_PLATFORM := linux
CJSON_CFLAGS := -fPIC -pthread -DMULTIPLE_THREADS
CJSON_LDFLAGS := -shared -pthread
PROTOBUF_CFLAGS := -fPIC -pthread
PROTOBUF_LDFLAGS := -shared -pthread
LFS_CFLAGS := -fPIC -pthread
LFS_LDFLAGS := -shared -pthread
else
DETECTED_PLATFORM := unsupported
CJSON_CFLAGS := -fPIC -pthread -DMULTIPLE_THREADS
CJSON_LDFLAGS := -shared -pthread
PROTOBUF_CFLAGS := -fPIC -pthread
PROTOBUF_LDFLAGS := -shared -pthread
LFS_CFLAGS := -fPIC -pthread
LFS_LDFLAGS := -shared -pthread
endif

ifeq ($(strip $(OPENSSL_PREFIX)),)
OPENSSL_INCLUDE_DIR ?= /usr/include
OPENSSL_LIB_DIR ?= /usr/lib
else
OPENSSL_INCLUDE_DIR ?= $(OPENSSL_PREFIX)/include
OPENSSL_LIB_DIR ?= $(OPENSSL_PREFIX)/lib
endif

.NOTPARALLEL:
.PHONY: help build cjson protobuf lfs process filesystem native test-native \
	linux macosx freebsd mingw check-openssl mingw-cjson mingw-protobuf mingw-lfs mingw-tls \
	clean cleanall

help:
	@printf '%s\n' \
		"Skynet server_template 原生构建" \
		"" \
		"  make -f toolchain.mk build        当前平台构建（Linux/macOS/FreeBSD）" \
		"  make -f toolchain.mk test-native  运行共用 C 核心原生测试" \
		"  make -f toolchain.mk clean        删除编译产物" \
		"  make -f toolchain.mk cleanall     删除编译产物及第三方增量产物"

build:
ifeq ($(DETECTED_PLATFORM),unsupported)
	@printf '%s\n' "当前系统不受支持，请显式选择 linux、macosx、freebsd 或 mingw" >&2
	@exit 1
else
	@$(MAKE) -f "$(TOOLCHAIN_MAKEFILE)" $(DETECTED_PLATFORM)
endif

check-openssl:
	@if [ ! -f "$(OPENSSL_INCLUDE_DIR)/openssl/ssl.h" ]; then \
		printf '%s\n' "未找到 OpenSSL 头文件，请设置 OPENSSL_PREFIX 或 OPENSSL_INCLUDE_DIR" >&2; \
		exit 1; \
	fi

linux macosx freebsd: check-openssl
	@$(MAKE) -C "$(SKYNET_DIR)" "$@" \
		TLS_MODULE=ltls \
		TLS_INC="$(OPENSSL_INCLUDE_DIR)" \
		TLS_LIB="$(OPENSSL_LIB_DIR)"
	@mkdir -p "$(PROJECT_ROOT)/bin"
	@cp "$(LUA_DIR)/lua" "$(PROJECT_ROOT)/bin/lua"
	@$(MAKE) -f "$(TOOLCHAIN_MAKEFILE)" cjson protobuf lfs process filesystem

cjson:
	@mkdir -p "$(LUACLIB_DIR)"
	@$(MAKE) -C "$(CJSON_DIR)" clean TARGET="$(LUACLIB_DIR)/cjson.so"
	@$(MAKE) -C "$(CJSON_DIR)" \
		TARGET="$(LUACLIB_DIR)/cjson.so" \
		CC="$(CC)" \
		LUA_INCLUDE_DIR="$(LUA_DIR)" \
		CJSON_CFLAGS="$(CJSON_CFLAGS)" \
		CJSON_LDFLAGS="$(CJSON_LDFLAGS)"

protobuf:
	@mkdir -p "$(LUACLIB_DIR)"
	@$(CC) -O2 -Wall $(PROTOBUF_CFLAGS) \
		-I"$(LUA_DIR)" \
		"$(PROTOBUF_DIR)/pb.c" \
		-o "$(LUACLIB_DIR)/pb.so" \
		$(PROTOBUF_LDFLAGS)

lfs:
	@mkdir -p "$(LUACLIB_DIR)"
	@$(CC) -O2 -Wall $(LFS_CFLAGS) \
		-I"$(LUA_DIR)" \
		"$(LFS_DIR)/src/lfs.c" \
		-o "$(LUACLIB_DIR)/lfs.so" \
		$(LFS_LDFLAGS)

native:
	@$(MAKE) -C "$(NATIVE_DIR)" BUILD_DIR="$(NATIVE_BUILD)" CC="$(CC)" \
		"$(NATIVE_BUILD)/libagent_runtime.a" "$(NATIVE_BUILD)/process_launcher"
	@mkdir -p "$(PROJECT_ROOT)/bin"
	@cp "$(NATIVE_BUILD)/process_launcher" "$(PROJECT_ROOT)/bin/"

test-native:
	@$(MAKE) -C "$(NATIVE_DIR)" BUILD_DIR="$(NATIVE_BUILD)" CC="$(CC)" test

process: native
	@mkdir -p "$(LUACLIB_DIR)"
	@$(CC) -O2 -Wall -Wextra $(LFS_CFLAGS) -I"$(LUA_DIR)" -I"$(NATIVE_DIR)" \
		"$(TEMPLATE_BINDINGS)/process.c" "$(NATIVE_BUILD)/libagent_runtime.a" \
		-o "$(LUACLIB_DIR)/agent_process.so" $(LFS_LDFLAGS) $(if $(filter Linux,$(UNAME_S)),-lutil,)

filesystem: native
	@mkdir -p "$(LUACLIB_DIR)"
	@$(CC) -O2 -Wall -Wextra $(LFS_CFLAGS) -I"$(LUA_DIR)" -I"$(NATIVE_DIR)" \
		"$(TEMPLATE_BINDINGS)/filesystem.c" "$(NATIVE_BUILD)/libagent_runtime.a" \
		-o "$(LUACLIB_DIR)/agent_filesystem.so" $(LFS_LDFLAGS) $(if $(filter Linux,$(UNAME_S)),-lutil,)

mingw: check-openssl mingw-tls
	@$(MAKE) -f "$(TOOLCHAIN_MAKEFILE)" mingw-cjson mingw-protobuf mingw-lfs

mingw-cjson:
	@mkdir -p "$(LUACLIB_DIR)"
	@$(MAKE) -C "$(CJSON_DIR)" clean TARGET="$(LUACLIB_DIR)/cjson.so"
	@$(MAKE) -C "$(CJSON_DIR)" \
		TARGET="$(LUACLIB_DIR)/cjson.so" \
		CC="$(MINGW_CC)" \
		LUA_INCLUDE_DIR="$(LUA_DIR)" \
		CJSON_CFLAGS="-DMULTIPLE_THREADS -pthread -DDISABLE_INVALID_NUMBERS" \
		CJSON_LDFLAGS="-shared -pthread -Wl,--allow-shlib-undefined" \
		LDFLAGS="-L$(LUA_DIR) -llua54"

mingw-protobuf:
	@mkdir -p "$(LUACLIB_DIR)"
	@$(MINGW_CC) -O2 -Wall -fPIC -pthread \
		-I"$(LUA_DIR)" \
		"$(PROTOBUF_DIR)/pb.c" \
		-o "$(LUACLIB_DIR)/pb.so" \
		-shared -pthread -Wl,--allow-shlib-undefined \
		-L"$(LUA_DIR)" -llua54

mingw-lfs:
	@mkdir -p "$(LUACLIB_DIR)"
	@$(MINGW_CC) -O2 -Wall -fPIC -pthread \
		-I"$(LUA_DIR)" \
		"$(LFS_DIR)/src/lfs.c" \
		-o "$(LUACLIB_DIR)/lfs.so" \
		-shared -pthread -Wl,--allow-shlib-undefined \
		-L"$(LUA_DIR)" -llua54

mingw-tls:
	@$(MAKE) -C "$(SKYNET_DIR)" -f mingw.mk all CC="$(MINGW_CC)"
	@mkdir -p "$(SKYNET_DIR)/luaclib"
	@$(MINGW_CC) -g -O2 -Wall -std=gnu99 \
		-I"$(LUA_DIR)" \
		-I"$(SKYNET_DIR)/skynet-src" \
		-I"$(SKYNET_DIR)/3rd/compat-mingw" \
		-include "$(SKYNET_DIR)/3rd/compat-mingw/compat.h" \
		-I"$(OPENSSL_INCLUDE_DIR)" \
		-fPIC --shared \
		-Wl,--export-all-symbols,--enable-auto-import,--allow-shlib-undefined,--unresolved-symbols=ignore-all \
		"$(SKYNET_DIR)/lualib-src/ltls.c" \
		-o "$(SKYNET_DIR)/luaclib/ltls.so" \
		-L"$(LUA_DIR)" -llua54 \
		-L"$(SKYNET_DIR)" -lskynet \
		-L"$(OPENSSL_LIB_DIR)" -lssl -lcrypto \
		-lws2_32 -lcrypt32 -static-libgcc

clean:
	@-$(MAKE) -C "$(SKYNET_DIR)" clean
	@-$(MAKE) -C "$(CJSON_DIR)" clean TARGET="$(LUACLIB_DIR)/cjson.so"
	@rm -f "$(LUACLIB_DIR)/cjson.so" "$(LUACLIB_DIR)/pb.so" "$(LUACLIB_DIR)/lfs.so" \
		"$(LUACLIB_DIR)/agent_process.so" "$(LUACLIB_DIR)/agent_filesystem.so" \
		"$(PROJECT_ROOT)/bin/process_launcher" "$(PROJECT_ROOT)/bin/lua"
	@rm -rf "$(NATIVE_BUILD)"
	@-rmdir "$(LUACLIB_DIR)" "$(PROJECT_ROOT)/bin" 2>/dev/null || true

cleanall:
	@-$(MAKE) -C "$(SKYNET_DIR)" cleanall
	@-$(MAKE) -C "$(CJSON_DIR)" clean TARGET="$(LUACLIB_DIR)/cjson.so"
	@rm -rf "$(LUACLIB_DIR)" "$(PROJECT_ROOT)/bin" "$(NATIVE_BUILD)"
