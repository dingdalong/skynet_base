SHELL := /bin/sh
.DEFAULT_GOAL := help

export BASE_IMAGE_MODE BASE_IMAGE_REGISTRY BASE_IMAGE_TAG BASE_IMAGE_PULL_ALWAYS OFFLINE BUILD_NETWORK BUILD_PLATFORM EXPORT_PLATFORM

BASE_ROOT := $(CURDIR)
MOUNT_ROOT := $(shell top="$$(git rev-parse --show-superproject-working-tree 2>/dev/null || true)"; if [ -n "$$top" ]; then printf '%s' "$$top"; else git rev-parse --show-toplevel 2>/dev/null || pwd; fi)
GIT_COMMON_DIR := $(shell dir="$$(git -C "$(MOUNT_ROOT)" rev-parse --git-common-dir 2>/dev/null || true)"; if [ -n "$$dir" ]; then cd "$(MOUNT_ROOT)" && cd "$$dir" 2>/dev/null && pwd -P; fi)
EXTRA_GIT_MOUNT := $(if $(GIT_COMMON_DIR),$(if $(filter $(MOUNT_ROOT) $(MOUNT_ROOT)/%,$(GIT_COMMON_DIR)),,--mount "type=bind,src=$(GIT_COMMON_DIR),dst=$(GIT_COMMON_DIR),readonly"))
ENV_IMAGE_ENV := BASE_IMAGE_MODE="$(BASE_IMAGE_MODE)" BASE_IMAGE_REGISTRY="$(BASE_IMAGE_REGISTRY)" BASE_IMAGE_TAG="$(BASE_IMAGE_TAG)" BASE_IMAGE_PULL_ALWAYS="$(BASE_IMAGE_PULL_ALWAYS)" OFFLINE="$(OFFLINE)" BUILD_PLATFORM="$(BUILD_PLATFORM)" EXPORT_PLATFORM="$(EXPORT_PLATFORM)"
ENV_IMAGES := $(ENV_IMAGE_ENV) sh deploy/env-images.sh
BASE_TAG := $(shell $(ENV_IMAGES) tag)
BUILD_IMAGE := $(shell $(ENV_IMAGES) image build)
RUNTIME_IMAGE := $(shell $(ENV_IMAGES) image runtime)
DEV_IMAGE := $(shell $(ENV_IMAGES) image dev)
FORMAT_IMAGE := $(shell $(ENV_IMAGES) image formatter)
ENV_ARCHIVE ?= build/skynet-base-env-$(BASE_TAG).tar.gz
DEV_RUN := docker run --rm --init
SCOPE ?= changed
FORMAT_READONLY :=
FORMAT_IMAGE_DEP ?= formatter-image
FORMAT_RUN = $(DEV_RUN) --network none --user "$$(id -u):$$(id -g)" -e HOME=/tmp \
	-e GIT_CONFIG_COUNT=1 -e GIT_CONFIG_KEY_0=safe.directory -e 'GIT_CONFIG_VALUE_0=*' \
	--mount "type=bind,src=$(MOUNT_ROOT),dst=$(MOUNT_ROOT)$(FORMAT_READONLY)" \
	$(EXTRA_GIT_MOUNT) \
	--workdir "$(BASE_ROOT)" "$(FORMAT_IMAGE)"

.NOTPARALLEL:
.PHONY: help check-submodules check-sdk build-image runtime-image images dev-image formatter-image \
	export-env import-env dev-shell \
	test test-protobuf-shared test-hotfix-runtime test-service-runtime \
	test-shutdown-runtime test-hotfix-watch test-cluster-auth test-http-metrics \
	test-console-runtime test-dns test-example test-integration monitor-check \
	format format-changed check-format check-globals check

help:
	@printf '%s\n' \
		"  make images           准备底座 build / runtime 基础镜像（干净 tag 自动复用）" \
		"  make dev-image        准备底座开发测试镜像" \
		"  make formatter-image  准备代码格式化镜像" \
		"  make export-env       导出底座预制环境离线包（ENV_ARCHIVE / EXPORT_PLATFORM 可选）" \
		"  make import-env       导入底座预制环境离线包（ENV_ARCHIVE 指定归档路径）" \
		"  make dev-shell        以离线 dev 容器打开交互式开发终端" \
		"  make check-sdk        校验底座纯净度、文档覆盖与 SB-* 经验库" \
		"  make test             运行底座离线 Busted 单元测试" \
		"  make test-integration 运行底座 9 项 Skynet 集成冒烟测试" \
		"  make test-example     验证最小三层起手骨架（运行冒烟与离线示例镜像构建）" \
		"  make monitor-check    校验通用监控栈配置、告警规则单测、Alloy/Loki 与看板 JSON" \
		"  make check-format     检查底座源码与配置文件格式" \
		"  make check-globals    使用 Lua 5.5 静态检查全仓隐式全局变量" \
		"  make check            执行底座完整门禁（与 GitHub Actions CI 一致）"

check-submodules:
	@sh deploy/check-submodules.sh

check-sdk:
	@python3 -B .agents/skills/skynet-base/scripts/test_check_base_sdk.py
	@python3 .agents/skills/skynet-base/scripts/check_base_sdk.py

build-image:
	@$(ENV_IMAGES) ensure build

runtime-image:
	@$(ENV_IMAGES) ensure runtime

images:
	@$(ENV_IMAGES) ensure build runtime

dev-image:
	@$(ENV_IMAGES) ensure dev

formatter-image:
	@$(ENV_IMAGES) ensure formatter

export-env:
	@$(ENV_IMAGES) export "$(ENV_ARCHIVE)"

import-env:
	@$(ENV_IMAGES) import "$(ENV_ARCHIVE)"

dev-shell: $(DEV_IMAGE_DEP)
	@tty_flags="-i"; if [ -t 0 ] && [ -t 1 ]; then tty_flags="-it"; fi; \
	$(DEV_RUN) $$tty_flags --network none --user "$$(id -u):$$(id -g)" -e HOME=/tmp \
		--mount "type=bind,src=$(MOUNT_ROOT),dst=$(MOUNT_ROOT)" \
		$(EXTRA_GIT_MOUNT) \
		--workdir "$(BASE_ROOT)" "$(DEV_IMAGE)" /bin/bash

RUNTIME_IMAGE_DEP ?= runtime-image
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

test-cluster-auth: $(DEV_IMAGE_DEP)
	@$(DEV_RUN) "$(DEV_IMAGE)" sh tests/integration/cluster_auth_smoke.sh

test-http-metrics: $(DEV_IMAGE_DEP)
	@$(DEV_RUN) "$(DEV_IMAGE)" sh tests/integration/http_metrics_smoke.sh

test-console-runtime: $(DEV_IMAGE_DEP)
	@$(DEV_RUN) "$(DEV_IMAGE)" sh tests/integration/console_runtime_smoke.sh

test-dns: $(DEV_IMAGE_DEP)
	@$(DEV_RUN) "$(DEV_IMAGE)" sh tests/integration/dns_smoke.sh

test-example: $(RUNTIME_IMAGE_DEP) $(DEV_IMAGE_DEP)
	@$(DEV_RUN) "$(DEV_IMAGE)" sh tests/integration/example_smoke.sh
	@sh -eu -c ' \
		rt_tag="skynet-base-example-demo-node:test-$$$$"; \
		dev_tag="skynet-base-example-demo-dev:test-$$$$"; \
		cleanup() { docker rmi -f "$$rt_tag" "$$dev_tag" >/dev/null 2>&1 || true; }; \
		trap cleanup EXIT INT TERM; \
		BUILD_NETWORK=none sh deploy/docker-build.sh --load \
			--build-arg BASE_RUNTIME_IMAGE="$(RUNTIME_IMAGE)" \
			-f examples/minimal/server/demo_node/Dockerfile --target demo-node -t "$$rt_tag" examples/minimal; \
		BUILD_NETWORK=none sh deploy/docker-build.sh --load \
			--build-arg BASE_DEV_IMAGE="$(DEV_IMAGE)" \
			-f examples/minimal/server/demo_node/Dockerfile --target dev -t "$$dev_tag" examples/minimal; \
		$(DEV_RUN) "$$dev_tag" sh -eu -c '\'' \
			lpath="$$(../skynet_base/bin/lua ../skynet_base/etc/export_path.lua etc/config lua_path);./tests/?.lua;./tests/?/init.lua;../skynet_base/tests/?.lua;../skynet_base/tests/?/init.lua"; \
			cpath="$$(../skynet_base/bin/lua ../skynet_base/etc/export_path.lua etc/config lua_cpath)"; \
			busted --lpath="$$lpath" --cpath="$$cpath" --helper=../skynet_base/src/lualib/base/preload.lua tests/unit \
		'\'' \
	'

test-integration: $(DEV_IMAGE_DEP)
	@$(MAKE) DEV_IMAGE_DEP= test-protobuf-shared test-hotfix-runtime test-service-runtime test-shutdown-runtime test-hotfix-watch test-cluster-auth test-http-metrics test-console-runtime test-dns

monitor-check:
	@sh deploy/monitoring/check.sh

format: $(FORMAT_IMAGE_DEP)
	@$(FORMAT_RUN) lua tools/format_sources.lua --root "$(BASE_ROOT)" --scope "$(SCOPE)"

format-changed: $(FORMAT_IMAGE_DEP)
	@$(FORMAT_RUN) lua tools/format_sources.lua --root "$(BASE_ROOT)" --scope changed

check-format: FORMAT_READONLY := ,readonly
check-format: $(FORMAT_IMAGE_DEP)
	@$(FORMAT_RUN) bash tools/check_format.sh --root "$(BASE_ROOT)"

check-globals: FORMAT_READONLY := ,readonly
check-globals: $(FORMAT_IMAGE_DEP)
	@$(FORMAT_RUN) lua tools/check_globals.lua --root "$(BASE_ROOT)"

check: check-sdk images dev-image formatter-image
	@$(MAKE) RUNTIME_IMAGE_DEP= DEV_IMAGE_DEP= FORMAT_IMAGE_DEP= test test-integration test-example monitor-check check-format check-globals
