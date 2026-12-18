#!/bin/sh
# 把停机信号翻译成底座的停服请求，等待优雅关服完成后再退出；任何时候都不强杀进程。
base_dir=$(CDPATH= cd -P "$(dirname "$0")/.." && pwd)
control_dir="${NODE_CONTROL_DIR:-/tmp}"
rm -f "$control_dir/skynet-ready" "$control_dir/skynet-stop"
trap 'touch "$control_dir/skynet-stop"' TERM INT
"$base_dir/3rd/skynet/skynet" "$@" &
pid=$!
while :; do
    wait "$pid"
    status=$?
    kill -0 "$pid" 2>/dev/null || exit "$status"
done
