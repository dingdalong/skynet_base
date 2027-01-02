#!/bin/sh
set -eu

# 统一封装 docker buildx build：支持按配置透传可选代理（默认 auto，支持 off / system / <URL>），
# 无需开启 TUN 即可在构建阶段使用本机或指定代理加速海外包下载。
# 支持 OFFLINE=1（自动关闭代理并强制 --network=none）、BUILD_NETWORK 与 BUILD_PLATFORM。
# 上层项目可通过 BUILD_EXTRA_NO_PROXY 追加私有仓库等免代理地址。
# 当带 --load -t/--tag 覆盖已有同名标签成功后，自动回收被挤掉且已无任何标签引用的旧镜像 ID
# （不带 -f，仍有容器引用时安全跳过），从源头消灭悬空镜像堆积。

rewrite_loopback() {
    url=$1
    printf '%s' "$url" | sed -E 's#^(https?://)(127\.0\.0\.1|localhost|\[::1\])(:|/|$)#\1host.docker.internal\3#'
}

read_macos_proxy() {
    key_enable=$1
    key_host=$2
    key_port=$3
    command -v scutil >/dev/null 2>&1 || return 0
    scutil --proxy 2>/dev/null | awk -v ke="$key_enable" -v kh="$key_host" -v kp="$key_port" '
        $1 == ke && $2 == ":" { enabled = $3 }
        $1 == kh && $2 == ":" { host = $3 }
        $1 == kp && $2 == ":" { port = $3 }
        END {
            if (enabled == 1 && host != "" && port != "") {
                printf "http://%s:%s", host, port
            }
        }
    '
}

offline="${OFFLINE:-0}"
build_network="${BUILD_NETWORK:-}"
build_platform="${BUILD_PLATFORM:-}"
case "$offline" in
    1|true|TRUE|yes|YES)
        mode="off"
        if [ -z "$build_network" ]; then
            build_network="none"
        fi
        ;;
    *)
        mode="${BUILD_PROXY:-auto}"
        ;;
esac
http_p=""
https_p=""
no_p="${NO_PROXY:-${no_proxy:-}}"

case "$mode" in
    off|none|0|false|OFF|NONE|FALSE)
        ;;
    auto|system|AUTO|SYSTEM)
        if [ "$mode" = "auto" ] || [ "$mode" = "AUTO" ]; then
            http_p="${HTTP_PROXY:-${http_proxy:-}}"
            https_p="${HTTPS_PROXY:-${https_proxy:-}}"
        fi
        if [ -z "$http_p" ] && [ -z "$https_p" ] && [ "$(uname -s)" = "Darwin" ]; then
            http_p=$(read_macos_proxy HTTPEnable HTTPProxy HTTPPort)
            https_p=$(read_macos_proxy HTTPSEnable HTTPSProxy HTTPSPort)
        fi
        ;;
    *)
        http_p="$mode"
        https_p="$mode"
        ;;
esac

if [ "${1:-}" = "--print-build-proxy" ]; then
    if [ -n "$http_p" ]; then http_p=$(rewrite_loopback "$http_p"); fi
    if [ -n "$https_p" ]; then https_p=$(rewrite_loopback "$https_p"); fi
    printf '%s\n' "${https_p:-$http_p}"
    exit 0
fi

# 仅在带 --load 时记录各 -t/--tag 目标的旧 Image ID，供构建成功后回收被替换的悬空旧镜像。
has_load=0
tag_refs=""
skip_next=0
for arg in "$@"; do
    if [ "$skip_next" = "1" ]; then
        tag_refs="${tag_refs}${arg}
"
        skip_next=0
        continue
    fi
    case "$arg" in
        --)
            break
            ;;
        --load|--load=true)
            has_load=1
            ;;
        -t|--tag)
            skip_next=1
            ;;
        --tag=*)
            tag_refs="${tag_refs}${arg#--tag=}
"
            ;;
    esac
done

old_pairs=""
if [ "$has_load" = "1" ] && [ -n "$tag_refs" ] && command -v docker >/dev/null 2>&1; then
    while IFS= read -r ref; do
        [ -n "$ref" ] || continue
        old_id=$(docker image inspect --format '{{.Id}}' "$ref" 2>/dev/null || true)
        if [ -n "$old_id" ]; then
            old_pairs="${old_pairs}${ref}	${old_id}
"
        fi
    done <<EOF
$tag_refs
EOF
fi

if [ -n "$http_p" ] || [ -n "$https_p" ]; then
    default_no_proxy="localhost,127.0.0.1,::1,.local"
    if [ -n "${BUILD_EXTRA_NO_PROXY:-}" ]; then
        default_no_proxy="${default_no_proxy},${BUILD_EXTRA_NO_PROXY}"
    fi
    if [ -n "$no_p" ]; then
        no_p="${default_no_proxy},${no_p}"
    else
        no_p="$default_no_proxy"
    fi
    orig_http="$http_p"
    orig_https="$https_p"
    if [ -n "$http_p" ]; then http_p=$(rewrite_loopback "$http_p"); fi
    if [ -n "$https_p" ]; then https_p=$(rewrite_loopback "$https_p"); fi

    extra_host=0
    if [ "$(uname -s)" != "Darwin" ] && { [ "$orig_http" != "$http_p" ] || [ "$orig_https" != "$https_p" ]; }; then
        extra_host=1
    fi

    # 仅在确有代理值时追加 BuildKit 预定义代理参数（BuildKit 默认不将其计入缓存哈希）。
    set -- --build-arg "NO_PROXY=$no_p" --build-arg "no_proxy=$no_p" "$@"
    if [ -n "$https_p" ]; then
        set -- --build-arg "HTTPS_PROXY=$https_p" --build-arg "https_proxy=$https_p" "$@"
    fi
    if [ -n "$http_p" ]; then
        set -- --build-arg "HTTP_PROXY=$http_p" --build-arg "http_proxy=$http_p" "$@"
    fi
    if [ "$extra_host" = "1" ]; then
        set -- --add-host=host.docker.internal:host-gateway "$@"
    fi
fi

if [ -n "$build_network" ]; then
    set -- --network="$build_network" "$@"
fi
if [ -n "$build_platform" ]; then
    set -- --platform="$build_platform" "$@"
fi

if [ -z "$old_pairs" ]; then
    exec docker buildx build "$@"
fi

docker buildx build "$@"

seen_ids="|"
while IFS='	' read -r ref old_id; do
    [ -n "$old_id" ] || continue
    case "$seen_ids" in
        *"|${old_id}|"*) continue ;;
    esac
    new_id=$(docker image inspect --format '{{.Id}}' "$ref" 2>/dev/null || true)
    if [ -n "$new_id" ] && [ "$new_id" != "$old_id" ]; then
        tag_count=$(docker image inspect --format '{{len .RepoTags}}' "$old_id" 2>/dev/null || echo "")
        if [ "$tag_count" = "0" ]; then
            docker image rm "$old_id" >/dev/null 2>&1 || true
        fi
    fi
    seen_ids="${seen_ids}${old_id}|"
done <<EOF
$old_pairs
EOF
