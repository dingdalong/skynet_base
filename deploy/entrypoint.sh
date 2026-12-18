#!/bin/sh
# 把停机信号翻译成底座的停服请求，等待优雅关服完成后再退出；任何时候都不强杀进程。
base_dir=$(CDPATH= cd -P "$(dirname "$0")/.." && pwd)
control_dir="${NODE_CONTROL_DIR:-/tmp}"
rm -f "$control_dir/skynet-ready" "$control_dir/skynet-stop"
"$base_dir/3rd/skynet/skynet" "$@" &
pid=$!
# 刚启动时写的请求会被节点当旧文件清掉，所以等就绪后再写一次；进程退出时停止等待，避免残留。
request_stop() {
    touch "$control_dir/skynet-stop"
    while kill -0 "$pid" 2>/dev/null && [ ! -f "$control_dir/skynet-ready" ]; do
        sleep 0.2
    done
    if kill -0 "$pid" 2>/dev/null; then
        touch "$control_dir/skynet-stop"
    fi
}
trap 'request_stop &' TERM INT
while :; do
    wait "$pid"
    status=$?
    kill -0 "$pid" 2>/dev/null || exit "$status"
done
