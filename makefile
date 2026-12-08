SHELL := /bin/sh
.DEFAULT_GOAL := help

REPOSITORY := $(abspath ../..)
BUILD_IMAGE := skynet-server-template-build:local
RUNTIME_IMAGE := skynet-server-template-runtime:local
APP_IMAGE := skynet-server-template-app:local
DEV_IMAGE := skynet-server-template-dev:local
FORMAT_IMAGE := skynet-agent-server-formatter:local
DEV_RUN := docker run --rm --init
DOCKER_BUILD := sh deploy/docker-build.sh --load -f server/server_template/Dockerfile

.NOTPARALLEL:
.PHONY: help check-submodules build-image runtime-image app-image images dev-image formatter-image \
	test test-native test-protobuf-shared test-probe-support test-hotfix-runtime test-service-runtime \
	test-shutdown-runtime test-hotfix-watch test-integration

help:
	@printf '%s\n' \
		"  make images           构建模板 build / runtime / app 基础镜像" \
		"  make dev-image        构建模板开发测试镜像" \
		"  make formatter-image  构建代码格式化镜像" \
		"  make test             运行模板 C 核心与离线 Busted 单元测试" \
		"  make test-integration 运行模板集成测试"

check-submodules:
	@cd "$(REPOSITORY)" && sh server/server_template/deploy/check-submodules.sh

build-image: check-submodules
	@cd "$(REPOSITORY)" && $(DOCKER_BUILD) --target build -t "$(BUILD_IMAGE)" .

runtime-image: check-submodules
	@cd "$(REPOSITORY)" && $(DOCKER_BUILD) --target runtime -t "$(RUNTIME_IMAGE)" .

app-image: check-submodules
	@cd "$(REPOSITORY)" && $(DOCKER_BUILD) --target app -t "$(APP_IMAGE)" .

images: build-image runtime-image app-image

dev-image: check-submodules
	@cd "$(REPOSITORY)" && $(DOCKER_BUILD) --target dev -t "$(DEV_IMAGE)" .

formatter-image: check-submodules
	@cd "$(REPOSITORY)" && $(DOCKER_BUILD) --target formatter -t "$(FORMAT_IMAGE)" .

DEV_IMAGE_DEP ?= dev-image

test-native: $(DEV_IMAGE_DEP)
	@$(DEV_RUN) "$(DEV_IMAGE)" make -f toolchain.mk test-native

test: test-native
	@$(DEV_RUN) "$(DEV_IMAGE)" sh -eu -c ' \
		lpath="$$(bin/lua etc/export_path.lua etc/config.path lua_path);./tests/?.lua;./tests/?/init.lua"; \
		cpath="$$(bin/lua etc/export_path.lua etc/config.path lua_cpath)"; \
		busted --lpath="$$lpath" --cpath="$$cpath" \
			--helper=src/lualib/base/preload.lua tests/unit \
	'

test-protobuf-shared: $(DEV_IMAGE_DEP)
	@$(DEV_RUN) "$(DEV_IMAGE)" sh tests/integration/protobuf_shared_smoke.sh

test-probe-support: $(DEV_IMAGE_DEP)
	@$(DEV_RUN) "$(DEV_IMAGE)" sh tests/integration/probe_support_smoke.sh

test-hotfix-runtime: $(DEV_IMAGE_DEP)
	@$(DEV_RUN) "$(DEV_IMAGE)" sh tests/integration/hotfix_runtime_smoke.sh

test-service-runtime: $(DEV_IMAGE_DEP)
	@$(DEV_RUN) "$(DEV_IMAGE)" sh tests/integration/service_runtime_smoke.sh

test-shutdown-runtime: $(DEV_IMAGE_DEP)
	@$(DEV_RUN) "$(DEV_IMAGE)" sh tests/integration/shutdown_runtime_smoke.sh

test-hotfix-watch: $(DEV_IMAGE_DEP)
	@$(DEV_RUN) "$(DEV_IMAGE)" sh tests/integration/hotfix_watch_smoke.sh

test-integration: $(DEV_IMAGE_DEP)
	@$(MAKE) DEV_IMAGE_DEP= test-protobuf-shared test-probe-support test-hotfix-runtime test-service-runtime test-shutdown-runtime test-hotfix-watch
