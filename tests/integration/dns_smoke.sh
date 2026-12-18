#!/bin/sh
set -eu

project_root=$(CDPATH= cd -P "$(dirname "$0")/../.." && pwd)
cd "$project_root"
temp_dir=$(mktemp -d)
cleanup() {
    rm -rf "$temp_dir"
}
trap cleanup EXIT INT TERM

dns_port=${DNS_TEST_PORT:-18053}
tcp_port=${DNS_TEST_TCP_PORT:-18054}

output=$(DNS_TEST_TEMP_DIR="$temp_dir" DNS_TEST_PORT="$dns_port" DNS_TEST_TCP_PORT="$tcp_port" \
    3rd/skynet/skynet tests/integration/dns_probe.config 2>&1) || {
    printf '%s\n' "$output" >&2
    exit 1
}
printf '%s\n' "$output" | grep -q DNS_PROBE_OK || {
    printf '%s\n' "$output" >&2
    exit 1
}
printf '%s\n' 'Skynet 异步 DNS（hosts、search/ndots、末尾点、IPv6、超时与非阻塞网络线程）测试通过'
