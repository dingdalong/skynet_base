SHELL := /bin/sh
.DEFAULT_GOAL := help

BASE_ROOT := $(CURDIR)
MOUNT_ROOT := $(shell top="$$(git rev-parse --show-superproject-working-tree 2>/dev/null || true)"; if [ -n "$$top" ]; then printf '%s' "$$top"; else git rev-parse --show-toplevel 2>/dev/null || pwd; fi)
BUILD_IMAGE := skynet-base-build:local
RUNTIME_IMAGE := skynet-base-runtime:local
DEV_IMAGE := skynet-base-dev:local
FORMAT_IMAGE := skynet-base-formatter:local
DEV_RUN := docker run --rm --init
DOCKER_BUILD := sh deploy/docker-build.sh --load -f Dockerfile
SCOPE ?= changed
FORMAT_READONLY :=
FORMAT_RUN = $(DEV_RUN) --network none --user "$$(id -u):$$(id -g)" -e HOME=/tmp \
	-e GIT_CONFIG_COUNT=1 -e GIT_CONFIG_KEY_0=safe.directory -e 'GIT_CONFIG_VALUE_0=*' \
	--mount "type=bind,src=$(MOUNT_ROOT),dst=$(MOUNT_ROOT)$(FORMAT_READONLY)" \
	--workdir "$(BASE_ROOT)" "$(FORMAT_IMAGE)"

.NOTPARALLEL:
.PHONY: help check-submodules build-image runtime-image images dev-image formatter-image \
	test test-protobuf-shared test-hotfix-runtime test-service-runtime \
	test-shutdown-runtime test-hotfix-watch test-integration \
	format format-changed check-format

help:
	@printf '%s\n' \
		"  make images           构建底座 build / runtime 基础镜像" \
		"  make dev-image        构建底座开发测试镜像" \
		"  make formatter-image  构建代码格式化镜像" \
		"  make test             运行底座离线 Busted 单元测试" \
		"  make test-integration 运行底座 5 项 Skynet 集成冒烟测试" \
		"  make check-format     检查底座源码与配置文件格式"

check-submodules:
	@sh deploy/check-submodules.sh

build-image: check-submodules
	@$(DOCKER_BUILD) --target build -t "$(BUILD_IMAGE)" .

runtime-image: check-submodules
	@$(DOCKER_BUILD) --target runtime -t "$(RUNTIME_IMAGE)" .

images: build-image runtime-image

dev-image: check-submodules
	@$(DOCKER_BUILD) --target dev -t "$(DEV_IMAGE)" .

formatter-image: check-submodules
	@$(DOCKER_BUILD) --target formatter -t "$(FORMAT_IMAGE)" .

DEV_IMAGE_DEP ?= dev-image

test: $(DEV_IMAGE_DEP)
	@$(DEV_RUN) "$(DEV_IMAGE)" sh -eu -c ' \
		lpath="$$(bin/lua etc/export_path.lua etc/config.path lua_path);./tests/?.lua;./tests/?/init.lua"; \
		cpath="$$(bin/lua etc/export_path.lua etc/config.path lua_cpath)"; \
		busted --lpath="$$lpath" --cpath="$$cpath" \
			--helper=src/lualib/base/preload.lua tests/unit \
	'

test-protobuf-shared: $(DEV_IMAGE_DEP)
	@$(DEV_RUN) "$(DEV_IMAGE)" sh tests/integration/protobuf_shared_smoke.sh

test-hotfix-runtime: $(DEV_IMAGE_DEP)
	@$(DEV_RUN) "$(DEV_IMAGE)" sh tests/integration/hotfix_runtime_smoke.sh

test-service-runtime: $(DEV_IMAGE_DEP)
	@$(DEV_RUN) "$(DEV_IMAGE)" sh tests/integration/service_runtime_smoke.sh

test-shutdown-runtime: $(DEV_IMAGE_DEP)
	@$(DEV_RUN) "$(DEV_IMAGE)" sh tests/integration/shutdown_runtime_smoke.sh

test-hotfix-watch: $(DEV_IMAGE_DEP)
	@$(DEV_RUN) "$(DEV_IMAGE)" sh tests/integration/hotfix_watch_smoke.sh

test-integration: $(DEV_IMAGE_DEP)
	@$(MAKE) DEV_IMAGE_DEP= test-protobuf-shared test-hotfix-runtime test-service-runtime test-shutdown-runtime test-hotfix-watch

format: formatter-image
	@$(FORMAT_RUN) lua tools/format_sources.lua --root "$(BASE_ROOT)" --scope "$(SCOPE)"

format-changed: formatter-image
	@$(FORMAT_RUN) lua tools/format_sources.lua --root "$(BASE_ROOT)" --scope changed

check-format: FORMAT_READONLY := ,readonly
check-format: formatter-image
	@$(FORMAT_RUN) bash tools/check_format.sh --root "$(BASE_ROOT)"
