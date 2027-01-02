#!/bin/sh
set -eu

# 统一管理 skynet_base 预制环境镜像（build / runtime / dev / formatter）：
# - 本地开发（BASE_IMAGE_REGISTRY 为空且未指定 BASE_IMAGE_TAG）统一使用固定 :local 标签，
#   通过 LABEL skynet.base.fingerprint 毫秒级命中跳过、变化时原地覆盖并由 docker-build.sh 自动回收旧悬空 ID；
# - 配置远程镜像仓（BASE_IMAGE_REGISTRY 非空）时，干净 Git tag 自动采用正式版本标签支持拉取复用；
# - 支持 OFFLINE=1 / BASE_IMAGE_MODE=prebuilt 离线指纹校验，以及原子化 export / import 离线镜像归档。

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

sha256_stdin8() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum | awk '{print substr($1, 1, 8)}'
    else
        shasum -a 256 | awk '{print substr($1, 1, 8)}'
    fi
}

print_build_args_sig() {
    printf 'DEBIAN_IMAGE=%s\nLUAROCKS_URL=%s\nLUALS_RELEASE_BASE_URL=%s\n' \
        "${DEBIAN_IMAGE:-}" "${LUAROCKS_URL:-}" "${LUALS_RELEASE_BASE_URL:-}"
}

compute_native_hash() {
    {
        print_build_args_sig
        cat "$BASE_DIR/Dockerfile" "$BASE_DIR/Dockerfile.dockerignore" 2>/dev/null || true
        if command -v git >/dev/null 2>&1 && git -C "$BASE_DIR" rev-parse --git-dir >/dev/null 2>&1; then
            git -C "$BASE_DIR" ls-tree -r HEAD -- toolchain.mk 3rd native deploy/build-luaposix.sh 2>/dev/null || true
            git -C "$BASE_DIR" submodule status --recursive 2>/dev/null || true
            git -C "$BASE_DIR" diff HEAD -- toolchain.mk 3rd native deploy/build-luaposix.sh 2>/dev/null || true
            _untracked=$(git -C "$BASE_DIR" ls-files --others --exclude-standard -- toolchain.mk 3rd native deploy/build-luaposix.sh 2>/dev/null || true)
            for _f in $_untracked; do
                printf 'UNTRACKED:%s\n' "$_f"
                cat "$BASE_DIR/$_f" 2>/dev/null || true
            done
        else
            cat "$BASE_DIR/toolchain.mk" "$BASE_DIR/deploy/build-luaposix.sh" 2>/dev/null || true
        fi
    } | sha256_stdin8
}

compute_src_hash() {
    {
        print_build_args_sig
        cat "$BASE_DIR/Dockerfile" "$BASE_DIR/Dockerfile.dockerignore" 2>/dev/null || true
        if command -v git >/dev/null 2>&1 && git -C "$BASE_DIR" rev-parse --git-dir >/dev/null 2>&1; then
            git -C "$BASE_DIR" rev-parse HEAD 2>/dev/null || true
            git -C "$BASE_DIR" submodule status --recursive 2>/dev/null || true
            _dirty=$(git -C "$BASE_DIR" status --porcelain 2>/dev/null || true)
            if [ -n "$_dirty" ]; then
                printf '%s\n' "$_dirty"
                git -C "$BASE_DIR" diff HEAD 2>/dev/null || true
                _untracked=$(git -C "$BASE_DIR" ls-files --others --exclude-standard 2>/dev/null || true)
                for _f in $_untracked; do
                    printf 'UNTRACKED:%s\n' "$_f"
                    cat "$BASE_DIR/$_f" 2>/dev/null || true
                done
            fi
        else
            printf 'nogit\n'
        fi
    } | sha256_stdin8
}

detect_git_tag() {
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

    BASE_REG=$(trim_trailing_slash "${BASE_IMAGE_REGISTRY:-}")
    BASE_NATIVE_HASH=$(compute_native_hash)
    BASE_SRC_HASH=$(compute_src_hash)
    GIT_TAG=$(detect_git_tag)

    if [ -n "${BASE_IMAGE_TAG:-}" ]; then
        BASE_TAG="$BASE_IMAGE_TAG"
    elif [ -n "$BASE_REG" ]; then
        BASE_TAG="$GIT_TAG"
    else
        BASE_TAG="local"
    fi

    case "$RAW_MODE" in
        local)
            BASE_MODE="local"
            ;;
        auto)
            BASE_MODE="auto-cached"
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

target_fingerprint() {
    target=$1
    case "$target" in
        build|formatter)
            printf '%s' "$BASE_NATIVE_HASH"
            ;;
        runtime|dev)
            printf '%s' "$BASE_SRC_HASH"
            ;;
        *)
            printf '未知底座镜像目标：%s（支持 build / runtime / dev / formatter）\n' "$target" >&2
            exit 2
            ;;
    esac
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

image_fingerprint() {
    docker image inspect --format '{{index .Config.Labels "skynet.base.fingerprint"}}' "$1" 2>/dev/null || true
}

image_matches() {
    ref=$1
    want_fp=$2
    want_platform=$3
    docker image inspect "$ref" >/dev/null 2>&1 || return 1
    if [ -z "${BASE_IMAGE_TAG:-}" ]; then
        got_fp=$(image_fingerprint "$ref")
        [ "$got_fp" = "$want_fp" ] || return 1
    fi
    if [ -n "$want_platform" ]; then
        [ "$(image_platform "$ref")" = "$want_platform" ] || return 1
    fi
    return 0
}

build_target() {
    target=$1
    ref=$2
    fp=$3
    sh "$BASE_DIR/deploy/check-submodules.sh"
    set -- --load --build-arg "BASE_FINGERPRINT=$fp" -f Dockerfile --target "$target" -t "$ref"
    [ -z "${DEBIAN_IMAGE:-}" ] || set -- --build-arg "DEBIAN_IMAGE=$DEBIAN_IMAGE" "$@"
    [ -z "${LUAROCKS_URL:-}" ] || set -- --build-arg "LUAROCKS_URL=$LUAROCKS_URL" "$@"
    [ -z "${LUALS_RELEASE_BASE_URL:-}" ] || set -- --build-arg "LUALS_RELEASE_BASE_URL=$LUALS_RELEASE_BASE_URL" "$@"
    (
        cd "$BASE_DIR"
        sh deploy/docker-build.sh "$@" .
    )
}

ensure_target() {
    target=$1
    ref=$(image_ref "$target")
    want_fp=$(target_fingerprint "$target")
    want_platform="${BUILD_PLATFORM:-}"

    case "$BASE_MODE" in
        local)
            build_target "$target" "$ref" "$want_fp"
            ;;
        auto-cached)
            if image_matches "$ref" "$want_fp" "$want_platform"; then
                return 0
            fi
            if [ -n "$BASE_REG" ] && [ "$BASE_TAG" != "local" ]; then
                if [ -n "$want_platform" ]; then
                    docker pull --platform "$want_platform" "$ref"
                else
                    docker pull "$ref"
                fi
            else
                build_target "$target" "$ref" "$want_fp"
            fi
            ;;
        pull)
            if ! is_truthy "${BASE_IMAGE_PULL_ALWAYS:-0}" && image_matches "$ref" "$want_fp" "$want_platform"; then
                return 0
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
            if [ -z "${BASE_IMAGE_TAG:-}" ]; then
                got_fp=$(image_fingerprint "$ref")
                if [ "$got_fp" != "$want_fp" ]; then
                    printf '离线预制底座镜像指纹不匹配：%s（需要 %s，当前 %s）；请重新执行 make export-env / import-env\n' \
                        "$ref" "$want_fp" "${got_fp:-无}" >&2
                    exit 1
                fi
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
    printf 'BASE_NATIVE_HASH=%s\n' "$BASE_NATIVE_HASH"
    printf 'BASE_SRC_HASH=%s\n' "$BASE_SRC_HASH"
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

    out_dir=$(dirname "$output")
    mkdir -p "$out_dir"
    tmp_tar="${output}.tar.tmp.$$"
    tmp_out="${output}.tmp.$$"
    manifest="${output}.manifest.txt"
    tmp_manifest="${manifest}.tmp.$$"
    trap 'rm -f "$tmp_tar" "$tmp_out" "$tmp_manifest"' EXIT INT TERM

    # shellcheck disable=SC2086
    case "$output" in
        *.gz)
            docker save -o "$tmp_tar" $image_list
            gzip -c "$tmp_tar" > "$tmp_out"
            rm -f "$tmp_tar"
            ;;
        *)
            docker save -o "$tmp_out" $image_list
            ;;
    esac

    {
        printf 'created_at=%s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
        printf 'base_tag=%s\n' "$BASE_TAG"
        printf 'base_src_hash=%s\n' "$BASE_SRC_HASH"
        printf 'export_platform=%s\n' "${EXPORT_PLATFORM:-host}"
        for img in $image_list; do
            plat=$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "$img")
            id=$(docker image inspect --format '{{.Id}}' "$img")
            fp=$(image_fingerprint "$img")
            printf 'image=%s fingerprint=%s platform=%s id=%s\n' "$img" "${fp:-none}" "$plat" "$id"
        done
    } > "$tmp_manifest"

    mv -f "$tmp_out" "$output"
    mv -f "$tmp_manifest" "$manifest"
    trap - EXIT INT TERM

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
        *.gz)
            gzip -t "$input"
            gzip -dc "$input" | docker load
            ;;
        *) docker load -i "$input" ;;
    esac

    manifest="${input}.manifest.txt"
    if [ -f "$manifest" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
            case "$line" in
                image=*)
                    img=$(printf '%s' "$line" | sed -n 's/^image=\([^ ]*\).*/\1/p')
                    exp_fp=$(printf '%s' "$line" | sed -n 's/.* fingerprint=\([^ ]*\).*/\1/p')
                    if [ -n "$img" ] && ! docker image inspect "$img" >/dev/null 2>&1; then
                        printf '导入后校验失败，缺少镜像：%s\n' "$img" >&2
                        exit 1
                    fi
                    if [ -n "$exp_fp" ] && [ "$exp_fp" != "none" ]; then
                        got_fp=$(image_fingerprint "$img")
                        if [ "$got_fp" != "$exp_fp" ]; then
                            printf '导入后指纹校验失败：%s（清单 %s，实际 %s）\n' "$img" "$exp_fp" "${got_fp:-无}" >&2
                            exit 1
                        fi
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
    printf '%s\n' "用法：env-images.sh <resolve|mode|tag|fingerprint|image|ensure|export|import> [...]" >&2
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
    fingerprint)
        [ $# -eq 1 ] || { printf '%s\n' "用法：env-images.sh fingerprint <build|runtime|dev|formatter>" >&2; exit 2; }
        resolve_state
        printf '%s\n' "$(target_fingerprint "$1")"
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
