SHELL := /bin/sh
.DEFAULT_GOAL := help

REPOSITORY := $(abspath ../..)
BASE_DIR ?= $(abspath ../server_template)
DEV_RUN := docker run --rm --init
PROJECT_NAME ?= $(notdir $(CURDIR))
DEV_IMAGE ?= skynet-$(PROJECT_NAME)-dev:local
DEV_IMAGE_DEPS ?= base-build-image base-dev-image
TEST_DEV_IMAGE_DEP ?= dev-image
EXTRA_TEST_PATHS ?=
POST_TEST_CMD ?=

.NOTPARALLEL:
.PHONY: base-images base-build-image base-dev-image dev-image test

base-images:
	@$(MAKE) -C "$(BASE_DIR)" images

base-build-image:
	@$(MAKE) -C "$(BASE_DIR)" build-image

base-dev-image:
	@$(MAKE) -C "$(BASE_DIR)" dev-image

dev-image: $(DEV_IMAGE_DEPS)
	@cd "$(REPOSITORY)" && sh deploy/docker-build.sh --load -f "server/$(PROJECT_NAME)/Dockerfile" --target dev -t "$(DEV_IMAGE)" .

test: $(TEST_DEV_IMAGE_DEP)
	@$(DEV_RUN) "$(DEV_IMAGE)" sh -eu -c ' \
		lpath="$$(../server_template/bin/lua ../server_template/etc/export_path.lua etc/config lua_path);./tests/?.lua;./tests/?/init.lua;$(EXTRA_TEST_PATHS)../server_template/tests/?.lua;../server_template/tests/?/init.lua"; \
		cpath="$$(../server_template/bin/lua ../server_template/etc/export_path.lua etc/config lua_cpath)"; \
		busted --lpath="$$lpath" --cpath="$$cpath" \
			--helper=../server_template/src/lualib/base/preload.lua tests/unit \
	'
	$(POST_TEST_CMD)
