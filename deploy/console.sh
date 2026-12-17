#!/bin/sh
set -eu

command=${1:-status}
port=${2:-18000}
case "$command" in
    status) method=status ;;
    stop) method=shutdown ;;
    *) printf '%s\n' '用法: console.sh status|stop [本机控制台端口]' >&2; exit 1 ;;
esac
case "$port" in
    ''|*[!0-9]*) printf '%s\n' '端口必须是整数' >&2; exit 1 ;;
esac
if [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
    printf '%s\n' '端口范围必须为 1..65535' >&2
    exit 1
fi

base_dir=$(CDPATH= cd -P "$(dirname "$0")/.." && pwd)
"$base_dir/3rd/skynet-console/bin/skynet-console" -p "$port" "call .main \"$method\""
printf '%s\n' '<CMD OK>'
