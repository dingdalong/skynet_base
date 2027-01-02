ARG DEBIAN_IMAGE=debian:13

FROM ${DEBIAN_IMAGE} AS build-tools
RUN apt-get update && apt-get install -y --no-install-recommends build-essential libssl-dev libreadline-dev \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /opt/skynet/server/skynet_base

FROM build-tools AS build-core
COPY toolchain.mk ./toolchain.mk
COPY 3rd ./3rd
COPY native ./native
COPY deploy/build-luaposix.sh ./deploy/build-luaposix.sh
RUN make -f toolchain.mk build
RUN --network=none sh deploy/build-luaposix.sh \
    && cp -R /opt/posix/posix ./luaclib/posix

FROM build-core AS build
ARG BASE_FINGERPRINT=dev
LABEL skynet.base.fingerprint="${BASE_FINGERPRINT}"

FROM ${DEBIAN_IMAGE} AS runtime
RUN apt-get update && apt-get install -y --no-install-recommends libssl3t64 ca-certificates \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /opt/skynet/server/skynet_base
COPY --from=build-core /opt/skynet/server/skynet_base/3rd/skynet/skynet ./3rd/skynet/skynet
COPY --from=build-core /opt/skynet/server/skynet_base/3rd/skynet/cservice ./3rd/skynet/cservice
COPY --from=build-core /opt/skynet/server/skynet_base/3rd/skynet/luaclib ./3rd/skynet/luaclib
COPY --from=build-core /opt/skynet/server/skynet_base/luaclib ./luaclib
COPY --from=build-core /opt/skynet/server/skynet_base/bin ./bin
COPY 3rd/skynet/lualib ./3rd/skynet/lualib
COPY 3rd/skynet/service ./3rd/skynet/service
COPY 3rd/lua-protobuf/*.lua ./3rd/lua-protobuf/
COPY 3rd/skynet-console/service ./3rd/skynet-console/service
COPY 3rd/skynet-console/lualib ./3rd/skynet-console/lualib
COPY 3rd/skynet-console/client ./3rd/skynet-console/client
COPY 3rd/skynet-console/bin ./3rd/skynet-console/bin
COPY 3rd/luaposix/LICENSE /usr/share/doc/luaposix/copyright
COPY etc/config.path etc/export_path.lua ./etc/
COPY src/lualib ./src/lualib
COPY src/clusteragent.lua src/clustersender.lua ./src/
COPY src/service/init.lua ./src/service/init.lua
COPY src/service/database ./src/service/database
COPY src/service/redis ./src/service/redis
COPY deploy/check_modules.lua deploy/console.sh deploy/entrypoint.sh deploy/healthcheck.lua deploy/stamp-version.sh ./deploy/
ENTRYPOINT ["/opt/skynet/server/skynet_base/deploy/entrypoint.sh"]
ARG BASE_FINGERPRINT=dev
LABEL skynet.base.fingerprint="${BASE_FINGERPRINT}"

FROM build-tools AS dev-tools
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl \
    && rm -rf /var/lib/apt/lists/*

FROM dev-tools AS dev
RUN apt-get update && apt-get install -y --no-install-recommends \
    jq netcat-openbsd openssl python3 unzip \
    && rm -rf /var/lib/apt/lists/*
COPY --from=build-core /opt/skynet /opt/skynet
ARG LUAROCKS_URL=https://luarocks.github.io/luarocks/releases/luarocks-3.13.0.tar.gz
RUN curl -fsSL "${LUAROCKS_URL}" \
    | tar xz -C /tmp \
    && cd /tmp/luarocks-3.13.0 \
    && lua_dir=/opt/skynet/server/skynet_base/3rd/skynet/3rd/lua \
    && ./configure --lua-version=5.5 --with-lua-bin="$lua_dir" --with-lua-include="$lua_dir" \
    && make install \
    && luarocks install busted 2.3.0-1 \
    && rm -rf /tmp/luarocks-3.13.0
COPY etc ./etc
COPY src ./src
COPY deploy ./deploy
COPY tests ./tests
COPY examples ./examples
ENV PATH="/opt/skynet/server/skynet_base/bin:/opt/skynet/server/skynet_base/3rd/skynet:${PATH}"
ARG BASE_FINGERPRINT=dev
LABEL skynet.base.fingerprint="${BASE_FINGERPRINT}"

FROM dev-tools AS formatter
# 安装层不继承任何仓库源码，最后才从 build 取 Lua 和格式化脚本的 C 模块。
RUN apt-get update && apt-get install -y --no-install-recommends git clang-format-19 \
    && rm -rf /var/lib/apt/lists/* \
    && ln -s /usr/bin/clang-format-19 /usr/local/bin/clang-format
ARG TARGETARCH
ARG LUALS_RELEASE_BASE_URL=https://github.com/LuaLS/lua-language-server/releases/download/3.19.2
RUN case "$TARGETARCH" in \
        arm64) arch=arm64; checksum=17b8e401a874440adeb649e5024c364f2bb9d15156c74a40e56d1ae9a1b2e4f2 ;; \
        amd64) arch=x64; checksum=93ad326b10f6c00911dd8c450fa098332dbd8f9f45d1052f5636a2d54479b947 ;; \
        *) printf '不支持 LuaLS 架构：%s\n' "$TARGETARCH" >&2; exit 1 ;; \
    esac \
    && curl -fSL --retry 3 -o /tmp/luals.tar.gz "${LUALS_RELEASE_BASE_URL}/lua-language-server-3.19.2-linux-$arch.tar.gz" \
    && printf '%s  %s\n' "$checksum" /tmp/luals.tar.gz | sha256sum -c - \
    && mkdir /opt/luals && tar -xzf /tmp/luals.tar.gz -C /opt/luals \
    && rm /tmp/luals.tar.gz
COPY --from=build-core /opt/skynet/server/skynet_base/bin/lua /usr/local/bin/lua
COPY --from=build-core /opt/skynet/server/skynet_base/luaclib/cjson.so \
    /opt/skynet/server/skynet_base/luaclib/lfs.so ./luaclib/
ENV PATH="/opt/luals/bin:${PATH}" \
    LUA_CPATH="/opt/skynet/server/skynet_base/luaclib/?.so;;"
ARG BASE_FINGERPRINT=dev
LABEL skynet.base.fingerprint="${BASE_FINGERPRINT}"
