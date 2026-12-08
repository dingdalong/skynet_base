SHELL := /bin/sh
.DEFAULT_GOAL := help

REPOSITORY := $(abspath ../..)
TEMPLATE_DIR := $(abspath ../server_template)
DEV_RUN := docker run --rm --init
PROJECT_NAME ?= $(notdir $(CURDIR))
DEV_IMAGE ?= skynet-$(PROJECT_NAME)-dev:local
# 项目 dev 镜像同时从模板 build 镜像编译自有 C 模块。
DEV_IMAGE_DEPS ?= template-build-image template-dev-image
TEST_DEV_IMAGE_DEP ?= dev-image
POST_TEST_CMD ?=

.NOTPARALLEL:
.PHONY: template-images template-build-image template-dev-image dev-image test

template-images:
	@$(MAKE) -C "$(TEMPLATE_DIR)" images

template-build-image:
	@$(MAKE) -C "$(TEMPLATE_DIR)" build-image

template-dev-image:
	@$(MAKE) -C "$(TEMPLATE_DIR)" dev-image

dev-image: $(DEV_IMAGE_DEPS)
	@cd "$(REPOSITORY)" && sh deploy/docker-build.sh --load -f "server/$(PROJECT_NAME)/Dockerfile" --target dev -t "$(DEV_IMAGE)" .

test: $(TEST_DEV_IMAGE_DEP)
	@$(DEV_RUN) "$(DEV_IMAGE)" sh -eu -c ' \
		lpath="$$(../server_template/bin/lua ../server_template/etc/export_path.lua etc/config lua_path);./tests/?.lua;./tests/?/init.lua;../server_template/tests/?.lua;../server_template/tests/?/init.lua"; \
		cpath="$$(../server_template/bin/lua ../server_template/etc/export_path.lua etc/config lua_cpath)"; \
		busted --lpath="$$lpath" --cpath="$$cpath" \
			--helper=../server_template/src/lualib/base/preload.lua tests/unit \
	'
	$(POST_TEST_CMD)
