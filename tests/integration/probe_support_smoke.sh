#!/bin/sh
set -eu

project_root=$(CDPATH= cd -P "$(dirname "$0")/../.." && pwd)
cd "$project_root"
output=$(3rd/skynet/skynet tests/integration/probe_support.config 2>&1) || {
    printf '%s\n' "$output" >&2
    exit 1
}
printf '%s\n' "$output" | grep -q PROBE_SUPPORT_OK || {
    printf '%s\n' "$output" >&2
    exit 1
}
printf '%s\n' 'Lua 探针支持测试通过：提前响应、超时恢复、编号边界、远端关闭与损坏响应'
