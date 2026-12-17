#!/bin/sh
set -eu

mon_dir=$(CDPATH= cd -P "$(dirname "$0")" && pwd)
project_dir=${1:-}
if [ -n "$project_dir" ]; then
    project_dir=$(CDPATH= cd -P "$project_dir" && pwd)
fi

# shellcheck source=images.env
. "$mon_dir/images.env"

is_truthy() {
    case "${1:-}" in
        1|true|TRUE|yes|YES) return 0 ;;
        *) return 1 ;;
    esac
}

ensure_image() {
    img=$1
    if docker image inspect "$img" >/dev/null 2>&1; then
        return 0
    fi
    if is_truthy "${OFFLINE:-0}" || [ "${BASE_IMAGE_MODE:-auto}" = "prebuilt" ]; then
        printf '缺少离线监控镜像：%s（请先执行 make export-env / make import-env 导入）\n' "$img" >&2
        exit 1
    fi
    if [ -n "${BUILD_PLATFORM:-}" ]; then
        docker pull --platform "$BUILD_PLATFORM" "$img"
    else
        docker pull "$img"
    fi
}

ensure_image "$PROMETHEUS_IMAGE"
ensure_image "$ALERTMANAGER_IMAGE"
ensure_image "$ALLOY_IMAGE"
ensure_image "$LOKI_IMAGE"

project_rules_mount="$mon_dir/prometheus/empty"
if [ -n "$project_dir" ] && [ -d "$project_dir/prometheus/rules" ]; then
    project_rules_mount="$project_dir/prometheus/rules"
fi

# 1. Prometheus 主配置与规则语法检查（容器内 --network none）
docker run --rm --network none \
    --entrypoint promtool \
    --mount "type=bind,src=$mon_dir/prometheus/prometheus.yml,dst=/etc/prometheus/prometheus.yml,readonly" \
    --mount "type=bind,src=$mon_dir/prometheus/rules,dst=/etc/prometheus/rules/base,readonly" \
    --mount "type=bind,src=$project_rules_mount,dst=/etc/prometheus/rules/project,readonly" \
    "$PROMETHEUS_IMAGE" \
    check config /etc/prometheus/prometheus.yml

# 2. Prometheus 告警规则单测（底座 + 项目）
run_promtool_tests() {
    prom_root=$1
    label=$2
    if [ ! -d "$prom_root/tests" ]; then
        return 0
    fi
    test_args=""
    for f in "$prom_root"/tests/*.test.yml; do
        [ -f "$f" ] || continue
        test_args="$test_args /work/tests/$(basename "$f")"
    done
    if [ -n "$test_args" ]; then
        printf '运行 Prometheus 规则单测（%s）...\n' "$label"
        # shellcheck disable=SC2086
        docker run --rm --network none \
            --entrypoint promtool \
            --mount "type=bind,src=$prom_root,dst=/work,readonly" \
            "$PROMETHEUS_IMAGE" \
            test rules $test_args
    fi
}

run_promtool_tests "$mon_dir/prometheus" "skynet_base"
if [ -n "$project_dir" ] && [ -d "$project_dir/prometheus" ]; then
    run_promtool_tests "$project_dir/prometheus" "project"
fi

# 3. Alertmanager 配置校验
docker run --rm --network none \
    --entrypoint amtool \
    --mount "type=bind,src=$mon_dir/alertmanager/alertmanager.yml,dst=/etc/alertmanager/alertmanager.yml,readonly" \
    "$ALERTMANAGER_IMAGE" \
    check-config /etc/alertmanager/alertmanager.yml

# 4. Loki 配置校验
docker run --rm --network none \
    --mount "type=bind,src=$mon_dir/loki/loki.yml,dst=/etc/loki/loki.yml,readonly" \
    "$LOKI_IMAGE" \
    -config.file=/etc/loki/loki.yml -verify-config

# 5. Grafana Alloy 配置校验
docker run --rm --network none \
    -e PROMETHEUS_REMOTE_WRITE_URL="http://127.0.0.1:9090/api/v1/write" \
    -e LOKI_PUSH_URL="http://127.0.0.1:3100/loki/api/v1/push" \
    -e ALLOY_HOST_INSTANCE="check-host" \
    --mount "type=bind,src=$mon_dir/alloy/config.alloy,dst=/etc/alloy/config.alloy,readonly" \
    "$ALLOY_IMAGE" \
    validate /etc/alloy/config.alloy

# 6. Grafana 看板 JSON 语法与基础结构校验（底座 + 项目）
python3 - "$mon_dir/grafana/dashboards" "${project_dir:+$project_dir/grafana/dashboards}" <<'PY'
import json
import pathlib
import sys

dirs = [pathlib.Path(p) for p in sys.argv[1:] if p]
seen_uids = {}
checked = 0

for d in dirs:
    if not d.is_dir():
        continue
    for path in sorted(d.glob("*.json")):
        data = json.loads(path.read_text(encoding="utf-8"))
        assert isinstance(data, dict), f"{path}: 顶层必须是 JSON Object"
        title = data.get("title")
        uid = data.get("uid")
        panels = data.get("panels")
        assert isinstance(title, str) and title.strip(), f"{path}: 缺少非空 title"
        assert isinstance(uid, str) and uid.strip(), f"{path}: 缺少非空 uid"
        assert isinstance(panels, list) and len(panels) > 0, f"{path}: panels 必须为非空数组"
        if uid in seen_uids:
            raise AssertionError(f"重复的 Grafana 看板 uid={uid}: {seen_uids[uid]} 与 {path}")
        seen_uids[uid] = str(path)

        panel_ids = set()
        for panel in panels:
            pid = panel.get("id")
            assert isinstance(pid, int) and not isinstance(pid, bool), f"{path}: panel 缺少整数 id"
            assert pid not in panel_ids, f"{path}: 重复 panel id={pid}"
            panel_ids.add(pid)
        checked += 1

assert checked > 0, "未找到任何 Grafana 看板 JSON"
print(f"Grafana 看板 JSON 校验通过（共 {checked} 份）")
PY

# 7. Compose 配置离线校验（底座 + 项目；显式注入临时口令以满足必填校验）
GRAFANA_ADMIN_PASSWORD="check-dummy-password" \
    docker compose --env-file "$mon_dir/images.env" -f "$mon_dir/compose.center.yaml" config --quiet
docker compose --env-file "$mon_dir/images.env" -f "$mon_dir/compose.agent.yaml" config --quiet
if [ -n "$project_dir" ] && [ -f "$project_dir/compose.yaml" ]; then
    GRAFANA_ADMIN_PASSWORD="check-dummy-password" \
        docker compose -f "$project_dir/compose.yaml" config --quiet
fi

printf '%s\n' '监控配置、告警规则单测、Alloy/Loki/Alertmanager 与看板校验全部通过'
