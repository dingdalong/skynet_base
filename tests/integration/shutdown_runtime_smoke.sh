#!/bin/sh
set -eu

project_root=$(CDPATH= cd -P "$(dirname "$0")/../.." && pwd)
cd "$project_root"
temp_dir=$(mktemp -d)
runtime_pid=
runtime_log=
port=${SHUTDOWN_TEST_CONTROL_PORT:-18002}

cleanup() {
    result=$?
    if [ "$result" -ne 0 ] && [ -n "$runtime_log" ]; then
        cat "$runtime_log" >&2
    fi
    if [ -n "$runtime_pid" ]; then
        kill -KILL "$runtime_pid" 2>/dev/null || true
        wait "$runtime_pid" 2>/dev/null || true
    fi
    rm -rf "$temp_dir"
}
trap cleanup EXIT INT TERM

wait_for_marker() {
    attempt=0
    while [ "$attempt" -lt 200 ]; do
        if grep -Fq "$1" "$runtime_log"; then
            return
        fi
        if ! kill -0 "$runtime_pid" 2>/dev/null; then
            break
        fi
        attempt=$((attempt + 1))
        sleep 0.05
    done
    printf 'shutdown mode=%s 缺少标记: %s\n' "$mode" "$1" >&2
    exit 1
}

wait_for_file() {
    attempt=0
    while [ "$attempt" -lt 200 ]; do
        if [ -f "$1" ]; then
            return
        fi
        if ! kill -0 "$runtime_pid" 2>/dev/null; then
            break
        fi
        attempt=$((attempt + 1))
        sleep 0.05
    done
    printf 'shutdown mode=%s 未写出控制文件: %s\n' "$mode" "$1" >&2
    exit 1
}

for mode in normal in_flight begin_close_interrupt failure failure_recover close_slow slow_close startup_slow file_stop startup_wait closing_wait; do
    runtime_log="$temp_dir/$mode.log"
    control_dir="$temp_dir/ctrl-$mode"
    mkdir -p "$control_dir"
    SHUTDOWN_TEST_MODE="$mode" SHUTDOWN_TEST_CONTROL_PORT="$port" SHUTDOWN_TEST_CONTROL_DIR="$control_dir" \
        3rd/skynet/skynet tests/integration/shutdown_runtime.config >"$runtime_log" 2>&1 &
    runtime_pid=$!
    expected=0
    case "$mode" in
        startup_slow)
            wait_for_marker SHUTDOWN_FIXTURE_INIT_FINISHED
            wait_for_marker '启动完成'
            wait_for_file "$control_dir/skynet-ready"
            ./deploy/console.sh stop "$port" >"$temp_dir/control.log"
            grep -q '<CMD OK>' "$temp_dir/control.log"
            expected=0
            ;;
        file_stop)
            wait_for_marker SHUTDOWN_FIXTURE_READY
            wait_for_file "$control_dir/skynet-ready"
            touch "$control_dir/skynet-stop"
            expected=0
            ;;
        failure)
            wait_for_marker SHUTDOWN_FIXTURE_READY
            wait_for_file "$control_dir/skynet-ready"
            touch "$control_dir/skynet-stop"
            wait_for_marker '优雅关服失败'
            if [ -f "$control_dir/skynet-ready" ]; then
                printf 'shutdown mode=%s 关服开始后未删除 skynet-ready\n' "$mode" >&2
                exit 1
            fi
            ./deploy/console.sh status "$port" >"$temp_dir/failure-status.log"
            grep -q '.shutdown_worker_1 .* ready' "$temp_dir/failure-status.log"
            grep -q '.shutdown_worker_2 .* failed' "$temp_dir/failure-status.log"
            kill -KILL "$runtime_pid"
            expected=137
            ;;
        failure_recover)
            wait_for_marker SHUTDOWN_FIXTURE_READY
            wait_for_file "$control_dir/skynet-ready"
            touch "$control_dir/skynet-stop"
            wait_for_marker '优雅关服失败'
            if [ -f "$control_dir/skynet-ready" ]; then
                printf 'shutdown mode=%s 关服开始后未删除 skynet-ready\n' "$mode" >&2
                exit 1
            fi
            ./deploy/console.sh status "$port" >"$temp_dir/recover-status.log"
            grep -q '.shutdown_worker_1 .* ready' "$temp_dir/recover-status.log"
            grep -q '.shutdown_worker_2 .* failed' "$temp_dir/recover-status.log"
            touch "$control_dir/allow-recover"
            touch "$control_dir/skynet-stop"
            wait_for_marker 'SHUTDOWN_FIXTURE_CLOSE_RECOVERED attempt=2'
            expected=0
            ;;
        startup_wait)
            wait_for_marker SHUTDOWN_FIXTURE_INIT_WAITING
            ./deploy/console.sh status "$port" >"$temp_dir/status.log"
            grep -q initializing "$temp_dir/status.log"
            kill -KILL "$runtime_pid"
            expected=137
            ;;
        closing_wait)
            wait_for_marker SHUTDOWN_FIXTURE_READY
            ./deploy/console.sh stop "$port" >"$temp_dir/stop.log"
            ./deploy/console.sh stop "$port" >"$temp_dir/repeated-stop.log"
            grep -q '<CMD OK>' "$temp_dir/stop.log"
            grep -q '<CMD OK>' "$temp_dir/repeated-stop.log"
            wait_for_marker SHUTDOWN_FIXTURE_CLOSE_WAITING
            kill -KILL "$runtime_pid"
            expected=137
            ;;
        *)
            wait_for_marker "SHUTDOWN_FIXTURE_FINISHED $mode"
            ;;
    esac
    attempt=0
    while kill -0 "$runtime_pid" 2>/dev/null; do
        if [ "$attempt" -ge 400 ]; then
            printf 'shutdown mode=%s 测试进程未按预期退出\n' "$mode" >&2
            exit 1
        fi
        attempt=$((attempt + 1))
        sleep 0.05
    done
    status=0
    wait "$runtime_pid" || status=$?
    runtime_pid=
    if [ "$status" -ne "$expected" ]; then
        printf 'shutdown mode=%s status=%s expected=%s\n' "$mode" "$status" "$expected" >&2
        exit 1
    fi
done

# 测试 deploy/entrypoint.sh 停机信号翻译：就绪后停、启动途中停、关服途中再收信号、关服失败后再次发信号恢复
for mode in entrypoint_ready entrypoint_startup entrypoint_repeated_term entrypoint_failure_recover; do
    runtime_log="$temp_dir/$mode.log"
    control_dir="$temp_dir/ctrl-$mode"
    mkdir -p "$control_dir"
    case "$mode" in
        entrypoint_ready)
            fixture_mode="file_stop"
            ;;
        entrypoint_startup)
            fixture_mode="startup_slow"
            # 预先写入残留控制文件，确认 entrypoint.sh 启动前会清理掉，不会误判已就绪。
            touch "$control_dir/skynet-ready" "$control_dir/skynet-stop"
            ;;
        entrypoint_repeated_term)
            fixture_mode="file_slow_close"
            ;;
        entrypoint_failure_recover)
            fixture_mode="failure_recover"
            ;;
    esac
    NODE_CONTROL_DIR="$control_dir" \
        SHUTDOWN_TEST_MODE="$fixture_mode" \
        SHUTDOWN_TEST_CONTROL_PORT="$port" \
        SHUTDOWN_TEST_CONTROL_DIR="$control_dir" \
        ./deploy/entrypoint.sh tests/integration/shutdown_runtime.config >"$runtime_log" 2>&1 &
    runtime_pid=$!

    case "$mode" in
        entrypoint_ready)
            wait_for_marker SHUTDOWN_FIXTURE_READY
            wait_for_file "$control_dir/skynet-ready"
            kill -TERM "$runtime_pid"
            ;;
        entrypoint_startup)
            wait_for_marker SHUTDOWN_FIXTURE_INIT_WAITING
            kill -TERM "$runtime_pid"
            # 启动途中重复发信号也不应叠加多个后台观察者。
            kill -TERM "$runtime_pid"
            wait_for_marker SHUTDOWN_FIXTURE_INIT_FINISHED
            ;;
        entrypoint_repeated_term)
            wait_for_marker SHUTDOWN_FIXTURE_READY
            wait_for_file "$control_dir/skynet-ready"
            kill -TERM "$runtime_pid"
            wait_for_marker SHUTDOWN_FIXTURE_CLOSE_SLOW_START
            if [ -f "$control_dir/skynet-ready" ]; then
                printf 'shutdown mode=%s 关服开始后未删除 skynet-ready\n' "$mode" >&2
                exit 1
            fi
            kill -TERM "$runtime_pid"
            kill -TERM "$runtime_pid"
            ;;
        entrypoint_failure_recover)
            wait_for_marker SHUTDOWN_FIXTURE_READY
            wait_for_file "$control_dir/skynet-ready"
            kill -TERM "$runtime_pid"
            wait_for_marker '优雅关服失败'
            # 确认失败暂停态不会自动重试；恢复条件就绪后再次发 SIGTERM 应直接触发二次关服退出。
            sleep 0.4
            if grep -Fq 'attempt=2' "$runtime_log"; then
                printf 'shutdown mode=%s 关服失败后意外自动重试\n' "$mode" >&2
                exit 1
            fi
            touch "$control_dir/allow-recover"
            kill -TERM "$runtime_pid"
            wait_for_marker 'SHUTDOWN_FIXTURE_CLOSE_RECOVERED attempt=2'
            ;;
    esac

    attempt=0
    while kill -0 "$runtime_pid" 2>/dev/null; do
        if [ "$attempt" -ge 400 ]; then
            printf 'shutdown mode=%s entrypoint 进程未按预期退出\n' "$mode" >&2
            exit 1
        fi
        attempt=$((attempt + 1))
        sleep 0.05
    done
    status=0
    wait "$runtime_pid" || status=$?
    runtime_pid=
    if [ "$status" -ne 0 ]; then
        printf 'shutdown mode=%s status=%s expected=0\n' "$mode" "$status" >&2
        exit 1
    fi
    grep -Fq "清理完成 succeeded=true" "$runtime_log" || {
        printf 'shutdown mode=%s 缺少优雅关服完成日志\n' "$mode" >&2
        exit 1
    }
    grep -Fq "SHUTDOWN_FIXTURE_CLOSED $fixture_mode" "$runtime_log" || {
        printf 'shutdown mode=%s 缺少 worker 优雅关闭日志\n' "$mode" >&2
        exit 1
    }
done
printf '%s\n' 'Skynet 无超时启动与单阶段关闭、closing_commands、控制文件与 entrypoint 信号关服测试通过'
