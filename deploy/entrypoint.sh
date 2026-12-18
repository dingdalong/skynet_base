#!/bin/sh
# 把停机信号翻译成底座的停服请求，等待优雅关服完成后再退出；任何时候都不强杀进程。
base_dir=$(CDPATH= cd -P "$(dirname "$0")/.." && pwd)
control_dir="${NODE_CONTROL_DIR:-/tmp}"
rm -f "$control_dir/skynet-ready" "$control_dir/skynet-stop"

pid=
watcher_pid=
stop_pending=0
ready_seen=0

# 刚启动时写的请求会被节点当旧文件清掉，所以最多起一个后台观察者等就绪后再补写一次；进程退出时回收观察者避免残留。
wait_ready_and_stop() {
    while kill -0 "$pid" 2>/dev/null && [ ! -f "$control_dir/skynet-ready" ]; do
        sleep 0.2
    done
    if kill -0 "$pid" 2>/dev/null; then
        touch "$control_dir/skynet-stop"
    fi
}

handle_stop() {
    stop_pending=0
    touch "$control_dir/skynet-stop"
    if [ "$ready_seen" -eq 1 ] || [ -f "$control_dir/skynet-ready" ]; then
        ready_seen=1
        return
    fi
    if [ -z "$watcher_pid" ] || ! kill -0 "$watcher_pid" 2>/dev/null; then
        wait_ready_and_stop &
        watcher_pid=$!
    fi
}

trap 'stop_pending=1' TERM INT
"$base_dir/3rd/skynet/skynet" "$@" &
pid=$!

while :; do
    if [ "$stop_pending" -eq 1 ]; then
        handle_stop
    fi
    wait "$pid"
    status=$?
    if ! kill -0 "$pid" 2>/dev/null; then
        if [ -n "$watcher_pid" ]; then
            kill "$watcher_pid" 2>/dev/null || true
            wait "$watcher_pid" 2>/dev/null || true
        fi
        exit "$status"
    fi
done
