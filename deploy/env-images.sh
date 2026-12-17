#!/bin/sh
set -eu

# 统一管理 skynet_base 预制环境镜像（build / runtime / dev / formatter）：
# - 自动识别干净 tag（如 v0.2.0）实现本机跨项目复用，本地修改底座时自动回退 :local 源码构建；
# - 默认不依赖远程镜像仓库（BASE_IMAGE_REGISTRY 为空），配置后自动支持按 tag 拉取；
# - 支持 OFFLINE=1 / BASE_IMAGE_MODE=prebuilt 离线校验，以及 export / import 离线镜像归档。

BASE_DIR=$(CDPATH= cd -P "$(dirname "$0")/.." && pwd)
DEFAULT_TARGETS="build runtime dev formatter"

is_truthy() {
    case "${1:-}" in
        1|true|TRUE|yes|YES) return 0 ;;
        *) return 1 ;;
    esac
}

trim_trailing_slash() {
    printf '%s' "$1" | sed 's#/*$##'
}

detect_tag() {
    if [ -n "${BASE_IMAGE_TAG:-}" ]; then
        printf '%s' "$BASE_IMAGE_TAG"
        return 0
    fi
    if ! command -v git >/dev/null 2>&1 || ! git -C "$BASE_DIR" rev-parse --git-dir >/dev/null 2>&1; then
        printf '%s' "local"
        return 0
    fi
    tag=$(git -C "$BASE_DIR" describe --tags --exact-match HEAD 2>/dev/null || true)
    if [ -z "$tag" ]; then
        printf '%s' "local"
        return 0
    fi
    if [ -n "$(git -C "$BASE_DIR" status --porcelain 2>/dev/null)" ]; then
        printf '%s' "local"
        return 0
    fi
    printf '%s' "$tag"
}

resolve_state() {
    RAW_MODE="${BASE_IMAGE_MODE:-auto}"
    if is_truthy "${OFFLINE:-0}"; then
        case "$RAW_MODE" in
            ""|auto|prebuilt) RAW_MODE="prebuilt" ;;
            *)
                printf 'OFFLINE=1 与 BASE_IMAGE_MODE=%s 冲突；离线模式仅支持 prebuilt（或留空/auto）\n' "$RAW_MODE" >&2
                exit 2
                ;;
        esac
    fi

    BASE_TAG=$(detect_tag)
    BASE_REG=$(trim_trailing_slash "${BASE_IMAGE_REGISTRY:-}")

    case "$RAW_MODE" in
        local)
            BASE_MODE="local"
            ;;
        auto)
            if [ "$BASE_TAG" = "local" ]; then
                BASE_MODE="local"
            else
                BASE_MODE="auto-cached"
            fi
            ;;
        pull)
            if [ -z "$BASE_REG" ]; then
                printf '%s\n' "BASE_IMAGE_MODE=pull 需要同时配置 BASE_IMAGE_REGISTRY（例如 harbor.internal/skynet）" >&2
                exit 2
            fi
            if [ "$BASE_TAG" = "local" ]; then
                printf '%s\n' "BASE_IMAGE_MODE=pull 需要底座处于干净 tag 或显式指定 BASE_IMAGE_TAG" >&2
                exit 2
            fi
            BASE_MODE="pull"
            ;;
        prebuilt)
            BASE_MODE="prebuilt"
            ;;
        *)
            printf '无效的 BASE_IMAGE_MODE：%s（支持 auto / local / pull / prebuilt）\n' "$RAW_MODE" >&2
            exit 2
            ;;
    esac

    if [ -n "$BASE_REG" ]; then
        IMAGE_PREFIX="${BASE_REG}/"
    else
        IMAGE_PREFIX=""
    fi
}

image_ref() {
    target=$1
    case "$target" in
        build|runtime|dev|formatter)
            printf '%sskynet-base-%s:%s' "$IMAGE_PREFIX" "$target" "$BASE_TAG"
            ;;
        *)
            printf '未知底座镜像目标：%s（支持 build / runtime / dev / formatter）\n' "$target" >&2
            exit 2
            ;;
    esac
}

image_platform() {
    docker image inspect --format '{{.Os}}/{{.Architecture}}' "$1" 2>/dev/null || true
}

build_target() {
    target=$1
    ref=$2
    sh "$BASE_DIR/deploy/check-submodules.sh"
    (
        cd "$BASE_DIR"
        sh deploy/docker-build.sh --load -f Dockerfile --target "$target" -t "$ref" .
    )
}

ensure_target() {
    target=$1
    ref=$(image_ref "$target")
    want_platform="${BUILD_PLATFORM:-}"

    case "$BASE_MODE" in
        local)
            build_target "$target" "$ref"
            ;;
        auto-cached)
            if docker image inspect "$ref" >/dev/null 2>&1; then
                if [ -z "$want_platform" ] || [ "$(image_platform "$ref")" = "$want_platform" ]; then
                    return 0
                fi
            fi
            if [ -n "$BASE_REG" ]; then
                if [ -n "$want_platform" ]; then
                    docker pull --platform "$want_platform" "$ref"
                else
                    docker pull "$ref"
                fi
            else
                build_target "$target" "$ref"
            fi
            ;;
        pull)
            if ! is_truthy "${BASE_IMAGE_PULL_ALWAYS:-0}" && docker image inspect "$ref" >/dev/null 2>&1; then
                if [ -z "$want_platform" ] || [ "$(image_platform "$ref")" = "$want_platform" ]; then
                    return 0
                fi
            fi
            if [ -n "$want_platform" ]; then
                docker pull --platform "$want_platform" "$ref"
            else
                docker pull "$ref"
            fi
            ;;
        prebuilt)
            if ! docker image inspect "$ref" >/dev/null 2>&1; then
                printf '缺少离线预制底座镜像：%s\n' "$ref" >&2
                printf '%s\n' "请在有网环境执行 make export-env 导出，再在本机执行 make import-env 导入。" >&2
                exit 1
            fi
            if [ -n "$want_platform" ] && [ "$(image_platform "$ref")" != "$want_platform" ]; then
                printf '离线镜像架构不匹配：%s（需要 %s，当前 %s）\n' \
                    "$ref" "$want_platform" "$(image_platform "$ref")" >&2
                exit 1
            fi
            ;;
    esac
}

cmd_resolve() {
    resolve_state
    printf 'BASE_MODE=%s\n' "$BASE_MODE"
    printf 'BASE_TAG=%s\n' "$BASE_TAG"
    printf 'BASE_BUILD_IMAGE=%s\n' "$(image_ref build)"
    printf 'BASE_RUNTIME_IMAGE=%s\n' "$(image_ref runtime)"
    printf 'BASE_DEV_IMAGE=%s\n' "$(image_ref dev)"
    printf 'BASE_FORMATTER_IMAGE=%s\n' "$(image_ref formatter)"
}

cmd_export() {
    if [ $# -lt 1 ]; then
        printf '%s\n' "用法：env-images.sh export <输出归档路径.tar.gz> [额外镜像...]" >&2
        exit 2
    fi
    output=$1
    shift
    resolve_state

    if [ -n "${EXPORT_PLATFORM:-}" ]; then
        BUILD_PLATFORM="$EXPORT_PLATFORM"
        export BUILD_PLATFORM
    fi

    targets="${ENV_BASE_TARGETS:-$DEFAULT_TARGETS}"
    image_list=""
    for target in $targets; do
        ensure_target "$target"
        ref=$(image_ref "$target")
        image_list="${image_list} ${ref}"
    done

    for extra in "$@"; do
        [ -n "$extra" ] || continue
        case " $image_list " in
            *" $extra "*) continue ;;
        esac
        if ! docker image inspect "$extra" >/dev/null 2>&1 || \
            { [ -n "${EXPORT_PLATFORM:-}" ] && [ "$(image_platform "$extra")" != "$EXPORT_PLATFORM" ]; }; then
            if is_truthy "${OFFLINE:-0}" || [ "$BASE_MODE" = "prebuilt" ]; then
                printf '缺少待导出的镜像：%s\n' "$extra" >&2
                exit 1
            fi
            if [ -n "${EXPORT_PLATFORM:-}" ]; then
                docker pull --platform "$EXPORT_PLATFORM" "$extra"
            else
                docker pull "$extra"
            fi
        fi
        image_list="${image_list} ${extra}"
    done

    mon_env="$BASE_DIR/deploy/monitoring/images.env"
    if [ "${ENV_INCLUDE_MONITORING:-1}" != "0" ] && [ -f "$mon_env" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
            case "$line" in
                ""|\#*) continue ;;
                *_IMAGE=*)
                    mon_img=${line#*=}
                    [ -n "$mon_img" ] || continue
                    case " $image_list " in
                        *" $mon_img "*) continue ;;
                    esac
                    if ! docker image inspect "$mon_img" >/dev/null 2>&1 || \
                        { [ -n "${EXPORT_PLATFORM:-}" ] && [ "$(image_platform "$mon_img")" != "$EXPORT_PLATFORM" ]; }; then
                        if is_truthy "${OFFLINE:-0}" || [ "$BASE_MODE" = "prebuilt" ]; then
                            printf '缺少待导出的监控镜像：%s\n' "$mon_img" >&2
                            exit 1
                        fi
                        if [ -n "${EXPORT_PLATFORM:-}" ]; then
                            docker pull --platform "$EXPORT_PLATFORM" "$mon_img"
                        else
                            docker pull "$mon_img"
                        fi
                    fi
                    image_list="${image_list} ${mon_img}"
                    ;;
            esac
        done < "$mon_env"
    fi

    out_dir=$(dirname "$output")
    mkdir -p "$out_dir"
    tmp_out="${output}.tmp.$$"
    manifest="${output}.manifest.txt"
    trap 'rm -f "$tmp_out"' EXIT INT TERM

    # shellcheck disable=SC2086
    case "$output" in
        *.gz) docker save $image_list | gzip -c > "$tmp_out" ;;
        *) docker save -o "$tmp_out" $image_list ;;
    esac
    mv "$tmp_out" "$output"
    trap - EXIT INT TERM

    {
        printf 'created_at=%s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
        printf 'base_tag=%s\n' "$BASE_TAG"
        printf 'export_platform=%s\n' "${EXPORT_PLATFORM:-host}"
        for img in $image_list; do
            plat=$(image_platform "$img")
            id=$(docker image inspect --format '{{.Id}}' "$img")
            printf 'image=%s platform=%s id=%s\n' "$img" "$plat" "$id"
        done
    } > "$manifest"

    printf '已导出离线环境镜像包：%s\n' "$output"
    printf '清单文件：%s\n' "$manifest"
}

cmd_import() {
    if [ $# -lt 1 ]; then
        printf '%s\n' "用法：env-images.sh import <输入归档路径.tar.gz>" >&2
        exit 2
    fi
    input=$1
    if [ ! -f "$input" ]; then
        printf '找不到离线环境镜像包：%s\n' "$input" >&2
        exit 1
    fi

    case "$input" in
        *.gz) gzip -dc "$input" | docker load ;;
        *) docker load -i "$input" ;;
    esac

    manifest="${input}.manifest.txt"
    if [ -f "$manifest" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
            case "$line" in
                image=*)
                    img=$(printf '%s' "$line" | sed -n 's/^image=\([^ ]*\).*/\1/p')
                    if [ -n "$img" ] && ! docker image inspect "$img" >/dev/null 2>&1; then
                        printf '导入后校验失败，缺少镜像：%s\n' "$img" >&2
                        exit 1
                    fi
                    ;;
            esac
        done < "$manifest"
        printf '清单校验通过：%s\n' "$manifest"
    fi
    printf '%s\n' "离线环境镜像已导入；可使用 OFFLINE=1 运行离线构建与测试。"
}

subcmd="${1:-}"
[ -n "$subcmd" ] || {
    printf '%s\n' "用法：env-images.sh <resolve|mode|tag|image|ensure|export|import> [...]" >&2
    exit 2
}
shift

case "$subcmd" in
    resolve)
        cmd_resolve
        ;;
    mode)
        resolve_state
        printf '%s\n' "$BASE_MODE"
        ;;
    tag)
        resolve_state
        printf '%s\n' "$BASE_TAG"
        ;;
    image)
        [ $# -eq 1 ] || { printf '%s\n' "用法：env-images.sh image <build|runtime|dev|formatter>" >&2; exit 2; }
        resolve_state
        printf '%s\n' "$(image_ref "$1")"
        ;;
    ensure)
        [ $# -ge 1 ] || { printf '%s\n' "用法：env-images.sh ensure <target...>" >&2; exit 2; }
        resolve_state
        for target in "$@"; do
            ensure_target "$target"
        done
        ;;
    export)
        cmd_export "$@"
        ;;
    import)
        cmd_import "$@"
        ;;
    *)
        printf '未知子命令：%s\n' "$subcmd" >&2
        exit 2
        ;;
esac
