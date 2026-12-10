ARG BASE_RUNTIME_IMAGE=skynet-base-runtime:local
ARG BASE_DEV_IMAGE=skynet-base-dev:local

FROM ${BASE_RUNTIME_IMAGE} AS demo-node
WORKDIR /opt/skynet/server/demo_node
COPY server/domain_sdk/etc ../domain_sdk/etc
COPY server/domain_sdk/src ../domain_sdk/src
COPY server/demo_node/etc ./etc
COPY server/demo_node/src ./src
COPY server/demo_node/VERSION ./VERSION
RUN ../skynet_base/bin/lua ../skynet_base/deploy/check_modules.lua \
    && sh ../skynet_base/deploy/stamp-version.sh VERSION
CMD ["etc/config"]

FROM ${BASE_DEV_IMAGE} AS dev
WORKDIR /opt/skynet/server/demo_node
COPY server/domain_sdk/etc ../domain_sdk/etc
COPY server/domain_sdk/src ../domain_sdk/src
COPY server/demo_node/etc ./etc
COPY server/demo_node/src ./src
COPY server/demo_node/tests ./tests
COPY server/demo_node/VERSION ./VERSION
