#!/usr/bin/env bash
set -euo pipefail
umask 077

config=/etc/sing-box/config.json
service=sing-box
mode=${1:---check}

fail() { printf '%s\n' "$*" >&2; exit 1; }
usage() { printf '用法：sudo bash migrate-log-level.sh [--check | --apply]\n'; }

if (( $# > 1 )); then usage >&2; exit 2; fi
case "$mode" in
    --help|-h) usage; exit 0 ;;
    --check|--apply) ;;
    *) usage >&2; exit 2 ;;
esac

(( EUID == 0 )) || fail '请以 root 运行。'
for cmd in jq sing-box; do
    command -v "$cmd" >/dev/null || fail "缺少依赖：$cmd"
done
[[ -f "$config" && ! -L "$config" ]] || fail "未找到常规配置文件（不支持符号链接）：$config"

work_dir=$(mktemp -d -- "${config%/*}/.log-level.XXXXXX")
trap 'rm -rf -- "$work_dir"' EXIT
snapshot=$work_dir/original.json
candidate=$work_dir/config.json
cp -a -- "$config" "$snapshot"

# Only lower verbosity. Keep disabled logging and stricter levels intact.
decision=$(jq -ers '
    if length != 1 or (.[0] | type) != "object" then error("invalid config") else .[0] end
    | if .log != null and (.log | type) != "object" then error("invalid log config")
      elif .log.disabled == true then "keep"
      elif .log.level == null or (.log.level | IN("trace", "debug", "info")) then "change"
      elif (.log.level | IN("warn", "error", "fatal", "panic")) then "keep"
      else error("unknown log level") end
' "$snapshot" 2>/dev/null) || fail '无法识别日志配置，未修改。'
if [[ "$decision" == keep ]]; then
    printf '已使用 warn 或更严格的日志级别，或已禁用日志；无需修改。\n'
    exit 0
fi

# Preserve ownership and mode, and keep the candidate on the same filesystem.
cp -a -- "$snapshot" "$candidate"
jq '.log.level = "warn"' "$snapshot" > "$candidate"
if ! sing-box check -c "$candidate" >/dev/null 2>&1; then
    fail '候选配置未通过 sing-box check，未修改原配置。请在本机检查配置错误，避免分享含凭据的输出。'
fi
if [[ "$mode" == --check ]]; then
    printf '候选配置已通过校验。加 --apply 才会修改配置并重启正在运行的服务。\n'
    exit 0
fi

if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null; then
    active() { systemctl is-active --quiet "$service"; }
    stopped() { [[ $(systemctl show -p ActiveState --value "$service") == inactive ]]; }
    restart() { systemctl restart "$service"; }
    [[ $(systemctl show -p LoadState --value "$service") == loaded ]] || fail '未找到 sing-box systemd 服务。'
elif command -v rc-service >/dev/null; then
    active() { rc-service "$service" status >/dev/null 2>&1; }
    stopped() { local rc=0; rc-service "$service" status >/dev/null 2>&1 || rc=$?; [[ $rc == 3 ]]; }
    restart() { rc-service "$service" restart; }
    rc-service -e "$service" || fail '未找到 sing-box OpenRC 服务。'
else
    fail '未找到受支持的服务管理器（systemd 或 OpenRC）。'
fi
was_active=false
if active; then
    was_active=true
elif ! stopped; then
    fail '服务未处于稳定的运行或停止状态，未修改配置。'
fi

[[ ! -L "$config" ]] && cmp -s -- "$snapshot" "$config" || fail '配置在迁移期间已变动，未覆盖。'
# The private directory protects the backup even if the original mode is loose.
backup_dir=$(mktemp -d -- "${config%/*}/.log-level-backup.XXXXXX")
backup=$backup_dir/config.json
cp -a -- "$snapshot" "$backup"
mv -fT -- "$candidate" "$config"
printf '已将日志级别设为 warn。原配置备份：%s\n' "$backup"

if ! "$was_active"; then
    printf '服务原本未运行，未启动服务。\n'
    exit 0
fi
if restart && sleep 2 && active; then
    printf '服务已重启并处于运行状态。请再从客户端确认连接。\n'
    exit 0
fi

printf '重启失败或服务未保持运行，正在恢复原配置。\n' >&2
if cp -a -- "$backup" "$candidate" && mv -fT -- "$candidate" "$config"; then
    if restart && sleep 2 && active; then
        fail '已回滚，服务已恢复运行；迁移未完成。'
    fi
    fail "已恢复原配置，但未能确认服务恢复，请手动检查。备份：$backup"
fi
fail "自动恢复配置失败，请手动恢复。备份：$backup"
