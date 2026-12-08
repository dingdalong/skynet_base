FROM debian:13 AS build-tools
RUN apt-get update && apt-get install -y --no-install-recommends build-essential libssl-dev libreadline-dev libarchive-dev \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /opt/skynet/server/server_template

FROM build-tools AS build
COPY common/native ../../common/native
COPY server/server_template/toolchain.mk ./toolchain.mk
COPY server/server_template/3rd ./3rd
COPY server/server_template/native ./native
COPY server/server_template/deploy/build-luaposix.sh ./deploy/build-luaposix.sh
RUN make -f toolchain.mk build
RUN --network=none sh deploy/build-luaposix.sh \
    && cp -R /opt/posix/posix ./luaclib/posix

FROM debian:13 AS runtime
RUN apt-get update && apt-get install -y --no-install-recommends libssl3t64 ca-certificates libarchive13t64 \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /opt/skynet/server/server_template
COPY --from=build /opt/skynet/server/server_template/3rd/skynet/skynet ./3rd/skynet/skynet
COPY --from=build /opt/skynet/server/server_template/3rd/skynet/cservice ./3rd/skynet/cservice
COPY --from=build /opt/skynet/server/server_template/3rd/skynet/luaclib ./3rd/skynet/luaclib
COPY --from=build /opt/skynet/server/server_template/luaclib ./luaclib
COPY --from=build /opt/skynet/server/server_template/bin ./bin
COPY server/server_template/3rd/skynet/lualib ./3rd/skynet/lualib
COPY server/server_template/3rd/skynet/service ./3rd/skynet/service
COPY server/server_template/3rd/lua-protobuf/*.lua ./3rd/lua-protobuf/
COPY server/server_template/3rd/luaposix/LICENSE /usr/share/doc/luaposix/copyright
COPY common/enum ../../common/enum
COPY common/proto/wire.json ../../common/proto/
COPY server/server_template/etc/config.path server/server_template/etc/export_path.lua ./etc/
COPY server/server_template/src/lualib ./src/lualib
COPY server/server_template/src/clusteragent.lua server/server_template/src/clustersender.lua ./src/
COPY server/server_template/src/service/init.lua ./src/service/init.lua
COPY server/server_template/src/service/database ./src/service/database
COPY server/server_template/deploy/check_protocol.lua server/server_template/deploy/check_modules.lua server/server_template/deploy/stamp-version.sh ./deploy/
ENTRYPOINT ["../server_template/3rd/skynet/skynet"]

FROM runtime AS app
COPY server/server_template/src/app_main.lua ./src/
COPY server/server_template/src/service/app_endpoint ./src/service/app_endpoint
# 派生应用沿用这个工作目录，只需加入协议、服务入口和 VERSION。
WORKDIR /opt/skynet/server/app
COPY server/server_template/etc/app ./etc
CMD ["etc/config"]

FROM app AS echo-fixture
ENV APP_SCHEMA=echo.proto APP_INSTANCES=1
COPY server/server_template/tests/fixtures/echo/echo.proto ../../common/proto/
COPY server/server_template/tests/fixtures/echo/init.lua ./src/service/echo/init.lua
COPY server/server_template/tests/fixtures/echo/VERSION ./VERSION
RUN ../server_template/bin/lua ../server_template/deploy/check_protocol.lua echo echo.proto \
    && ../server_template/bin/lua ../server_template/deploy/check_modules.lua
RUN sh ../server_template/deploy/stamp-version.sh VERSION

FROM build-tools AS dev-tools
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl \
    && rm -rf /var/lib/apt/lists/*

FROM dev-tools AS dev
RUN apt-get update && apt-get install -y --no-install-recommends \
    jq netcat-openbsd openssl unzip \
    && rm -rf /var/lib/apt/lists/*
COPY --from=build /opt/skynet /opt/skynet
RUN curl -fsSL https://luarocks.github.io/luarocks/releases/luarocks-3.13.0.tar.gz \
    | tar xz -C /tmp \
    && cd /tmp/luarocks-3.13.0 \
    && lua_dir=/opt/skynet/server/server_template/3rd/skynet/3rd/lua \
    && ./configure --lua-version=5.5 --with-lua-bin="$lua_dir" --with-lua-include="$lua_dir" \
    && make install \
    && luarocks install busted 2.3.0-1 \
    && rm -rf /tmp/luarocks-3.13.0
COPY common/enum ../../common/enum
COPY common/proto ../../common/proto
COPY server/server_template/etc ./etc
COPY server/server_template/src ./src
COPY server/server_template/deploy ./deploy
COPY server/server_template/tests ./tests

FROM dev-tools AS formatter
# 安装层不继承任何仓库源码，最后才从 build 取 Lua 和格式化脚本的 C 模块。
RUN apt-get update && apt-get install -y --no-install-recommends git clang-format-19 \
    && rm -rf /var/lib/apt/lists/* \
    && ln -s /usr/bin/clang-format-19 /usr/local/bin/clang-format
ARG TARGETARCH
RUN case "$TARGETARCH" in \
        arm64) arch=arm64; checksum=17b8e401a874440adeb649e5024c364f2bb9d15156c74a40e56d1ae9a1b2e4f2 ;; \
        amd64) arch=x64; checksum=93ad326b10f6c00911dd8c450fa098332dbd8f9f45d1052f5636a2d54479b947 ;; \
        *) printf '不支持 LuaLS 架构：%s\n' "$TARGETARCH" >&2; exit 1 ;; \
    esac \
    && curl -fSL --retry 3 -o /tmp/luals.tar.gz "https://github.com/LuaLS/lua-language-server/releases/download/3.19.2/lua-language-server-3.19.2-linux-$arch.tar.gz" \
    && printf '%s  %s\n' "$checksum" /tmp/luals.tar.gz | sha256sum -c - \
    && mkdir /opt/luals && tar -xzf /tmp/luals.tar.gz -C /opt/luals \
    && rm /tmp/luals.tar.gz
COPY --from=build /opt/skynet/server/server_template/bin/lua /usr/local/bin/lua
COPY --from=build /opt/skynet/server/server_template/luaclib/cjson.so \
    /opt/skynet/server/server_template/luaclib/lfs.so ./luaclib/
ENV PATH="/opt/luals/bin:${PATH}" \
    LUA_CPATH="/opt/skynet/server/server_template/luaclib/?.so;;"
