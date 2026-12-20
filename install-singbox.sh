#!/usr/bin/env bash
# Sing-box 一键部署（Alpine / Debian / Ubuntu / RHEL 系）。
# 下载本文件后使用 root 执行：bash install-singbox.sh
# 主分支：https://raw.githubusercontent.com/tuwt/singbox-deploy/main/install-singbox.sh
# 管理面板：/usr/local/bin/singbox-deploy-sb（sb 未被占用时也可直接输入 sb）。
# 已有部署默认保留；新增入站或 Google / Gemini 出口可在管理面板操作。
# 面板更新会先准备当前版本的软件包；无法取得原包时不会执行更新。
set +x  # 后续包含隐藏凭据输入
set -euo pipefail

# -----------------------
# 彩色输出函数
info() { echo -e "\033[1;34m[INFO]\033[0m $*"; }
warn() { echo -e "\033[1;33m[WARN]\033[0m $*"; }
err()  { echo -e "\033[1;31m[ERR]\033[0m $*" >&2; }

# -----------------------
# 检测系统类型
detect_os() {
    if [ -f /etc/os-release ]; then
        . /etc/os-release
        OS_ID="${ID:-}"
        OS_ID_LIKE="${ID_LIKE:-}"
    else
        OS_ID=""
        OS_ID_LIKE=""
    fi

    if echo "$OS_ID $OS_ID_LIKE" | grep -qi "alpine"; then
        OS="alpine"
    elif echo "$OS_ID $OS_ID_LIKE" | grep -Ei "debian|ubuntu" >/dev/null; then
        OS="debian"
    elif echo "$OS_ID $OS_ID_LIKE" | grep -Ei "centos|rhel|fedora" >/dev/null; then
        OS="redhat"
    else
        OS="unknown"
    fi
}

detect_os
info "检测到系统: $OS (${OS_ID:-unknown})"

# -----------------------
# 检查 root 权限
check_root() {
    if [ "$(id -u)" != "0" ]; then
        err "此脚本需要 root 权限"
        err "请使用: sudo bash -c \"\$(curl -fsSL ...)\" 或切换到 root 用户"
        exit 1
    fi
}

check_root

# -----------------------
# 安装依赖
install_deps() {
    info "安装系统依赖..."

    case "$OS" in
        alpine)
            apk update || { err "apk update 失败"; exit 1; }
            apk add --no-cache bash curl ca-certificates openssl openrc jq flock iproute2-ss || {
                err "依赖安装失败"
                exit 1
            }
            ;;
        debian)
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -y || { err "apt update 失败"; exit 1; }
            apt-get install -y curl ca-certificates openssl jq util-linux iproute2 || {
                err "依赖安装失败"
                exit 1
            }
            ;;
        redhat)
            yum install -y curl ca-certificates openssl jq util-linux iproute || {
                err "依赖安装失败"
                exit 1
            }
            ;;
        *)
            warn "未识别的系统类型,尝试继续..."
            ;;
    esac

    info "依赖安装完成"
}


# 锁文件独立于配置目录，卸载也不会移除它。子命令不继承锁描述符。
with_config_lock() (
    if ! command -v flock >/dev/null 2>&1; then
        err "缺少 flock，未执行配置操作"
        return 1
    fi
    exec 9>>/run/singbox-deploy.lock || return 1
    if ! flock -n 9; then
        err "另一个部署或管理操作正在运行，请稍后重试"
        return 1
    fi
    "$@" 9>&-
)

CONFIG_PATH="/etc/sing-box/config.json"
SERVICE_NAME=sing-box

valid_port() {
    [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$1 <= 65535 ))
}

# 同端口的 TCP/UDP 可以分别由不同入站使用。
configured_listeners() {
    jq -r '
      [.inbounds[]? | select(.listen_port != null)
       | if (.listen_port | type) != "number" then error("listen_port 必须为整数")
         elif (.listen_port < 1 or .listen_port > 65535 or (.listen_port | floor) != .listen_port)
         then error("listen_port 必须在 1–65535 之间") else . end
       | {port: .listen_port, address: (.listen // "::"), protocols:
           (if .type == "shadowsocks" then (if .network == "tcp" or .network == "udp" then [.network]
               elif (.network | type) == "array" and (.network | length) > 0 then (.network | unique)
               else ["tcp", "udp"] end)
            elif .type == "hysteria2" or .type == "tuic" then ["udp"]
            elif .type == "vless" or .type == "anytls" or .type == "http" or .type == "mixed" or .type == "socks" then ["tcp"]
            else ["any"] end)}
       | . + {proto: .protocols[]} | del(.protocols)]
      | if any(group_by([.address, .port, .proto])[]; length > 1)
        then error("多个入站重复使用同一监听地址、端口和传输协议")
        else .[] | [.proto, .port] | @tsv end
    ' "$1"
}

check_candidate() {
    configured_listeners "$1" >/dev/null && sing-box check -c "$1"
}

service_ctl() {
    if [ "$OS" = alpine ]; then
        rc-service "$SERVICE_NAME" "$1"
    else
        systemctl "$1" "$SERVICE_NAME"
    fi
}

service_is_active() {
    if [ "$OS" = alpine ]; then
        service_ctl status >/dev/null 2>&1
    else
        systemctl is-active --quiet "$SERVICE_NAME"
    fi
}

service_pid() {
    if [ "$OS" = alpine ]; then
        local pid
        pid=$(<"/run/$SERVICE_NAME.pid") || return 1
        printf '%s\n' "$pid"
    else
        systemctl show -p MainPID --value "$SERVICE_NAME"
    fi
}

listener_owned_by_service() {
    local sockets="$1" protocol="$2" port="$3" main_pid="$4" pid parent depth
    while IFS= read -r pid; do
        for ((depth=0; depth<8 && pid>1; depth++)); do
            if [ "$pid" = "$main_pid" ]; then return 0; fi
            if [ "$OS" != alpine ]; then break; fi
            # OpenRC 的 pidfile 可能记录 supervise-daemon，监听者是它的子进程。
            parent=$(awk '/^PPid:/ {print $2; exit}' "/proc/$pid/status" 2>/dev/null) || break
            if ! [[ "$parent" =~ ^[0-9]+$ ]]; then break; fi
            pid=$parent
        done
    done < <(awk -v proto="$protocol" -v port="$port" '
        ($1 == proto || proto == "any") && $5 ~ (":" port "$") {
            while (match($0, /pid=[0-9]+/)) {
                print substr($0, RSTART + 4, RLENGTH - 4)
                $0 = substr($0, RSTART + RLENGTH)
            }
        }' <<< "$sockets")
    return 1
}

wait_service_ready() {
    local timeout="${1:-45}" expected deadline pid sockets protocol port ready
    command -v ss >/dev/null 2>&1 || { err "缺少 ss，无法确认入站是否就绪"; return 1; }
    expected=$(configured_listeners "$CONFIG_PATH") || return 1
    deadline=$((SECONDS + timeout))
    while (( SECONDS < deadline )); do
        if service_is_active && pid=$(service_pid 2>/dev/null) && [[ "$pid" =~ ^[1-9][0-9]*$ ]]; then
            ready=true
            if [ -n "$expected" ]; then
                sockets=$(ss -H -lntup) || return 1
                while IFS=$'\t' read -r protocol port; do
                    if ! listener_owned_by_service "$sockets" "$protocol" "$port" "$pid"; then
                        ready=false
                        break
                    fi
                done <<< "$expected"
            fi
            if $ready && service_is_active; then return 0; fi
        fi
        sleep 1
    done
    err "sing-box 未在 ${timeout} 秒内就绪，请检查服务日志和监听端口"
    return 1
}

# 兼容 GNU coreutils 和 Alpine BusyBox：拒绝把文件移入同名目录。
atomic_mv() {
    [ ! -d "$2" ] || { err "目标路径是目录，无法覆盖: $2"; return 1; }
    mv -f -- "$1" "$2"
}

valid_ip() {
    if [[ "$1" == *:* ]]; then valid_ss_ipv6 "$1"; else valid_ss_ipv4 "$1"; fi
}

# 便于主安装、面板和线路机复用同一份就绪检查与基础校验。
print_service_helpers() {
    declare -f atomic_mv valid_port valid_ss_ipv4 valid_ss_ipv6 valid_ip verify_sing_box_version \
        fetch_official_package alpine_installed_version fetch_alpine_package remember_alpine_package \
        configured_listeners check_candidate service_ctl service_is_active \
        service_pid listener_owned_by_service wait_service_ready setup_service restore_deployment
}

# 线路机使用独立的安装脚本。不要让主安装器覆盖已有的全量落地转发配置。
require_direct_deployment() {
    if [ -f "$CONFIG_PATH" ] && jq -e '
        any(.outbounds[]?; .tag == "relay-out" and .type == "shadowsocks")
    ' "$CONFIG_PATH" >/dev/null 2>&1; then
        err "检测到已配置落地机的线路机，本安装器不覆盖该配置，也不会询问 Google / Gemini 专用出口"
        return 1
    fi
}


# -----------------------
# 工具函数
# 生成随机端口
rand_port() {
    local port
    port=$(shuf -i 10000-60000 -n 1 2>/dev/null) || port=$((RANDOM % 50001 + 10000))
    echo "$port"
}

# 生成随机密码
rand_pass() {
    local pass
    pass=$(openssl rand -base64 16 2>/dev/null | tr -d '\n\r') || pass=$(head -c 16 /dev/urandom | base64 2>/dev/null | tr -d '\n\r')
    echo "$pass"
}

# 生成UUID
rand_uuid() {
    if [ -r /proc/sys/kernel/random/uuid ]; then
        cat /proc/sys/kernel/random/uuid
    elif command -v sing-box >/dev/null 2>&1; then
        sing-box generate uuid
    else
        openssl rand -hex 16 | sed 's/^\(........\)\(....\)\(....\)\(....\)\(............\)$/\1-\2-\3-\4-\5/'
    fi
}

valid_domain_name() {
    local LC_ALL=C
    [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$ ]] && (( ${#1} <= 253 ))
}

# -----------------------
# Google / Gemini 分流（只在主安装器的直出流程中询问）
supported_ss_exit_method() {
    case "$1" in
        2022-blake3-aes-128-gcm|2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305|aes-128-gcm|aes-256-gcm|chacha20-ietf-poly1305) return 0 ;;
        *) return 1 ;;
    esac
}

valid_ss_ipv4() {
    local octet
    [[ "$1" =~ ^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$ ]] || return 1
    local -a octets
    IFS=. read -r -a octets <<< "$1"
    for octet in "${octets[@]}"; do
        (( octet <= 255 )) || return 1
    done
}

valid_ss_ipv6() {
    local LC_ALL=C address="$1" left right='' part colons count=0 compressed=false
    if [[ "$address" == *.* ]]; then
        valid_ss_ipv4 "${address##*:}" || return 1
        address="${address%:*}:0:0" # 内嵌 IPv4 占两个 IPv6 字段。
    fi
    if [[ "$address" == *::* ]]; then
        left=${address%%::*}
        right=${address#*::}
        compressed=true
    else
        left=$address
    fi
    for part in "$left" "$right"; do
        [ -n "$part" ] || continue
        [[ "$part" =~ ^[[:xdigit:]]{1,4}(:[[:xdigit:]]{1,4})*$ ]] || return 1
        colons=${part//[^:]/}
        count=$((count + ${#colons} + 1))
    done
    if $compressed; then (( count < 8 )); else (( count == 8 )); fi
}

valid_ss_exit_host() {
    local LC_ALL=C host="$1"
    if [[ "$host" == *:* ]]; then valid_ss_ipv6 "$host"; return; fi
    if [[ "$host" =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then valid_ss_ipv4 "$host"; return; fi
    # 域名可用单标签或带末尾根点；每个标签须为 1–63 字节，首尾不能为连字符。
    host=${host%.}
    (( ${#host} <= 253 )) && [[ "$host" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*$ ]]
}

ss_utf8_text() {
    # jq 会把无效字节替换为 U+FFFD；调用者必须做字节往返比较。
    jq -Rrs -e 'select(length > 0 and (explode | all(. >= 32 and . != 127)))' 2>/dev/null
}

valid_ss_exit_password() {
    local LC_ALL=C method="$1" password="$2" text part more pattern
    text=$(printf '%s' "$password" | ss_utf8_text) && [ "$text" = "$password" ] || return 1
    case "$method" in
        2022-blake3-aes-128-gcm) pattern='^[A-Za-z0-9+/]{22}==$' ;;
        2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305) pattern='^[A-Za-z0-9+/]{43}=$' ;;
        *) return 0 ;;
    esac
    if [[ "$method" == 2022-blake3-chacha20-poly1305 && "$password" == *:* ]]; then return 1; fi
    # 2022 AES 还支持以冒号分隔的多用户密钥；每段都必须是正确长度的标准 Base64。
    while :; do
        part=${password%%:*}
        [[ "$part" =~ $pattern ]] || return 1
        more=${password#*:}
        if [ "$more" = "$password" ]; then return 0; fi
        password=$more
    done
}

# URI 用户信息不是表单数据：保留原样的 +，只还原 %XX。
decode_ss_percent() {
    local LC_ALL=C rest="$1" result='' hex byte
    while [[ "$rest" == *%* ]]; do
        result+=${rest%%\%*}
        rest=${rest#*%}
        hex=${rest:0:2}
        if ! [[ "$hex" =~ ^[[:xdigit:]]{2}$ ]] || (( 16#$hex < 32 || 16#$hex == 127 )); then return 1; fi
        printf -v byte '%b' "\\x$hex" || return 1
        result+=$byte
        rest=${rest:2}
    done
    result+=$rest
    if [[ "$result" == *[[:cntrl:]]* ]]; then return 1; fi
    printf '%s' "$result"
}

# 支持标准 Base64 和 Base64URL，有无标准填充都可。
decode_ss_base64() {
    local LC_ALL=C encoded="$1" core padding needed decoded reencoded
    if ! [[ "$encoded" =~ ^[A-Za-z0-9_+/-]+={0,2}$ ]]; then return 1; fi
    core=${encoded%%=*}
    padding=$((${#encoded} - ${#core}))
    case $((${#core} % 4)) in
        0) needed=0 ;; 2) needed=2 ;; 3) needed=1 ;; *) return 1 ;;
    esac
    if (( padding != 0 && padding != needed )); then return 1; fi
    core=${core//-/+}
    core=${core//_/\/}
    case "$needed" in 1) core+='=' ;; 2) core+='==' ;; esac
    decoded=$(printf '%s' "$core" | openssl base64 -d -A 2>/dev/null | ss_utf8_text) || return 1
    reencoded=$(printf '%s' "$decoded" | openssl base64 -A 2>/dev/null) || return 1
    [ "$reencoded" = "$core" ] || return 1
    printf '%s' "$decoded"
}

# SIP002 明文 / Base64 用户信息，以及早期整段 Base64 的 SS 链接。
parse_ss_exit_link() {
    local rest userinfo authority decoded method password host port
    [[ "$1" == ss://* ]] || return 1
    rest=${1#ss://}
    rest=${rest%%\#*}
    if [[ "$rest" == *\?* ]]; then
        if [ -n "${rest#*\?}" ]; then
            warn "不支持含插件或其他查询参数的 SS 链接；请使用不依赖插件的出口"
            return 1
        fi
        rest=${rest%\?}
    fi

    if [[ "$rest" == *@* ]]; then
        userinfo=${rest%@*}
        authority=${rest##*@}
        [[ "$userinfo" != *@* ]] || return 1
        if [[ "$userinfo" == *:* ]]; then
            method=$(decode_ss_percent "${userinfo%%:*}") || return 1
            password=$(decode_ss_percent "${userinfo#*:}") || return 1
        else
            decoded=$(decode_ss_percent "$userinfo") || return 1
            # 也兼容旧版脚本对分隔冒号一并编码的链接。
            if [[ "$decoded" != *:* ]]; then decoded=$(decode_ss_base64 "$decoded") || return 1; fi
            [[ "$decoded" == *:* ]] || return 1
            method=${decoded%%:*}
            password=${decoded#*:}
        fi
    else
        decoded=$(decode_ss_base64 "$rest") || return 1
        [[ "$decoded" == *@* ]] || return 1
        userinfo=${decoded%@*}
        authority=${decoded##*@}
        [[ "$userinfo" == *:* ]] || return 1
        method=${userinfo%%:*}
        password=${userinfo#*:}
    fi

    authority=${authority%/}
    if [[ "$authority" =~ ^\[([[:xdigit:]:.]+)\]:([0-9]+)$ ]]; then
        host=${BASH_REMATCH[1]}
        port=${BASH_REMATCH[2]}
        [[ "$host" == *:*:* ]] || return 1
    elif [[ "$authority" =~ ^([[:alnum:]][[:alnum:].-]*):([0-9]+)$ ]]; then
        host=${BASH_REMATCH[1]}
        port=${BASH_REMATCH[2]}
    else
        return 1
    fi
    if ! valid_ss_exit_host "$host" || ! valid_port "$port"; then
        warn "SS 链接中的地址或端口无效"
        return 1
    fi
    if ! supported_ss_exit_method "$method" || ! valid_ss_exit_password "$method" "$password"; then
        warn "SS 链接中的加密方式或密码无效；请检查编码和 SS 2022 密钥长度"
        return 1
    fi
    GOOGLE_GEMINI_HOST=$host
    GOOGLE_GEMINI_PORT=$port
    GOOGLE_GEMINI_METHOD=$method
    GOOGLE_GEMINI_PASSWORD=$password
}

prompt_ss_exit_details() {
    local host port method password
    while :; do
        read -r -p "Shadowsocks 出口地址（域名或 IP）: " host || return 1
        case "$host" in \[*\]) host=${host:1:${#host}-2} ;; esac
        if valid_ss_exit_host "$host"; then break; fi
        warn "请输入域名、IPv4 或 IPv6 地址，不要附带协议或端口"
    done
    while :; do
        read -r -p "Shadowsocks 出口端口: " port || return 1
        if valid_port "$port"; then break; fi
        warn "端口必须是 1–65535 之间的整数"
    done
    info "支持 2022-blake3-aes-128-gcm、2022-blake3-aes-256-gcm、2022-blake3-chacha20-poly1305 及常用旧版 AEAD"
    while :; do
        read -r -p "Shadowsocks 加密方式 [2022-blake3-aes-128-gcm]: " method || return 1
        method=${method:-2022-blake3-aes-128-gcm}
        if supported_ss_exit_method "$method"; then break; fi
        warn "不支持该方式，请输入与出口服务器一致的加密方式"
    done
    while :; do
        if ! IFS= read -r -s -p "Shadowsocks 出口密码（不回显）: " password; then
            printf '\n'
            return 1
        fi
        printf '\n'
        if valid_ss_exit_password "$method" "$password"; then break; fi
        warn "密码不能为空或包含无效 UTF-8；SS 2022 请填写对应长度的标准 Base64 密钥"
    done
    GOOGLE_GEMINI_HOST=$host
    GOOGLE_GEMINI_PORT=$port
    GOOGLE_GEMINI_METHOD=$method
    GOOGLE_GEMINI_PASSWORD=$password
}

# -----------------------
verify_sing_box_version() {
    local expected="$1" version
    hash -r
    if ! version=$(sing-box version); then
        err "软件包操作后无法读取 sing-box 版本"
        return 1
    fi
    version=${version%%$'\n'*}
    if [[ "$version" != "sing-box version $expected" && "$version" != "sing-box version v$expected" ]]; then
        err "目标版本为 ${expected}，但当前命令返回 ${version}；请检查 PATH 是否优先使用了其他 sing-box"
        return 1
    fi
}

# 获取官方发布包。显式版本用于在更新前准备原版安装包。
fetch_official_package() (
    local target="$1" requested="${2:-latest}" arch ext release tag name package digest endpoint=latest
    case "$OS" in
        debian) arch=$(dpkg --print-architecture) || return 1; ext=deb ;;
        redhat) arch=$(uname -m) || return 1; ext=rpm ;;
        *) err "不支持从官方发布页安装此系统的软件包"; return 1 ;;
    esac
    [[ "$arch" =~ ^[a-zA-Z0-9_]+$ ]] || return 1
    if [ "$requested" != latest ]; then
        [[ "$requested" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
        endpoint="tags/$requested"
    fi
    release="$target/release.json"
    if ! curl -fsSL --connect-timeout 10 --max-time 45 -H 'Accept: application/vnd.github+json' \
        -o "$release" "https://api.github.com/repos/SagerNet/sing-box/releases/$endpoint"; then
        err "获取 sing-box 官方版本失败"
        return 1
    fi
    tag=$(jq -er '.tag_name | select(type == "string" and test("^v[0-9]+\\.[0-9]+\\.[0-9]+$"))' "$release") || {
        err "无法识别 sing-box 最新稳定版本"; return 1;
    }
    if [[ "$requested" != latest && "$requested" != "$tag" ]]; then
        err "官方发布的版本不匹配: ${tag}（预期 ${requested}）"
        return 1
    fi
    name="sing-box_${tag#v}_linux_${arch}.${ext}"
    digest=$(jq -er --arg name "$name" '
        first(.assets[] | select(.name == $name)) | (.digest // "") | strings
    ' "$release") || { err "官方发布未提供软件包: $name"; return 1; }
    package="$target/$name"
    if ! curl -fsSL --connect-timeout 10 --max-time 180 -o "$package" \
        "https://github.com/SagerNet/sing-box/releases/download/$tag/$name" || [ ! -s "$package" ]; then
        err "下载 sing-box 软件包失败: $name"
        return 1
    fi
    if [ -n "$digest" ]; then
        if ! [[ "$digest" =~ ^sha256:[a-fA-F0-9]{64}$ ]] || ! (
            cd -- "$target" && printf '%s  %s\n' "${digest#sha256:}" "$name" | sha256sum --check --status
        ); then
            err "sing-box 软件包校验失败: $name"
            return 1
        fi
    fi
    printf '%s\n' "$package"
)

# 下载或校验失败不需要动旧服务；仅在真正调用包管理器时标记事务。
install_official_package() (
    local marker="${1:-}" tmp package expected
    tmp=$(mktemp -d "${TMPDIR:-/tmp}/sing-box-install.XXXXXX") || return 1
    trap 'rm -rf -- "$tmp"' EXIT
    package=$(fetch_official_package "$tmp") || return 1
    expected=${package##*/sing-box_}
    expected=${expected%%_linux_*}
    if [ -n "$marker" ]; then : > "$marker" || return 1; fi
    case "$OS" in
        debian) DEBIAN_FRONTEND=noninteractive dpkg --force-confdef --force-confold -i "$package" || return 1 ;;
        redhat)
            if command -v dnf >/dev/null 2>&1; then
                if [ "$(rpm -q --qf '%{VERSION}' sing-box 2>/dev/null || true)" = "$expected" ]; then
                    dnf reinstall -y --nogpgcheck "$package" || return 1
                else
                    dnf install -y --nogpgcheck "$package" || return 1
                fi
            elif command -v yum >/dev/null 2>&1; then
                if [ "$(rpm -q --qf '%{VERSION}' sing-box 2>/dev/null || true)" = "$expected" ]; then
                    yum reinstall -y --nogpgcheck "$package" || return 1
                else
                    yum localinstall -y --nogpgcheck "$package" || return 1
                fi
            else
                rpm -U --replacepkgs --nosignature "$package" || return 1
            fi ;;
    esac
    verify_sing_box_version "$expected"
)

alpine_installed_version() {
    local installed
    installed=$(apk info -v | awk '
        /^sing-box-[0-9][A-Za-z0-9._+~-]*-r[0-9]+$/ { sub(/^sing-box-/, ""); print }
    ') || return 1
    [[ "$installed" =~ ^[0-9][A-Za-z0-9._+~-]*-r[0-9]+$ ]] || return 1
    printf '%s\n' "$installed"
}

fetch_alpine_package() {
    local dest="$1" version="$2" name
    name="sing-box-$version.apk"
    apk fetch --repository=https://dl-cdn.alpinelinux.org/alpine/edge/community \
        -o "$dest" "sing-box=$version" >&2 || return 1
    [ -s "$dest/$name" ] && apk verify "$dest/$name" >&2 || return 1
    printf '%s\n' "$dest/$name"
}

# Edge 仓库可能很快下架旧版本；保留最近一次部署成功的软件包供 sb 回退。
remember_alpine_package() (
    umask 077
    local version archive="${CONFIG_PATH%/*}/.apk-archive" tmp package file
    version=$(alpine_installed_version) || return 1
    if [ -L "$archive" ]; then return 1; fi
    mkdir -p "$archive" && chmod 700 "$archive" || return 1
    if [ -s "$archive/sing-box-$version.apk" ] && apk verify "$archive/sing-box-$version.apk" >/dev/null 2>&1; then return 0; fi
    tmp=$(mktemp -d "$archive/.fetch.XXXXXX") || return 1
    trap 'rm -rf -- "$tmp"' EXIT
    package=$(fetch_alpine_package "$tmp" "$version") || return 1
    atomic_mv "$package" "$archive/${package##*/}" || return 1
    for file in "$archive"/sing-box-*.apk; do
        if [ "$file" != "$archive/${package##*/}" ]; then rm -f -- "$file" || return 1; fi
    done
)

install_singbox() {
    local marker="$1" version
    info "开始安装 sing-box..."

    case "$OS" in
        alpine)
            info "使用 Edge 仓库安装 sing-box"
            : > "$marker" || return 1
            apk add --no-cache --repository=https://dl-cdn.alpinelinux.org/alpine/edge/community sing-box || {
                err "sing-box 安装失败"
                exit 1
            }
            ;;
        debian|redhat)
            install_official_package "$marker" || {
                err "sing-box 安装失败"
                exit 1
            }
            ;;
        *)
            err "未支持的系统,无法安装 sing-box"
            exit 1
            ;;
    esac

    if ! command -v sing-box >/dev/null 2>&1; then
        err "sing-box 安装后未找到可执行文件"
        exit 1
    fi

    version=$(sing-box version) || { err "无法读取已安装的 sing-box 版本"; return 1; }
    info "sing-box 安装成功: ${version%%$'\n'*}"
}

# -----------------------
# 生成 HY2/TUIC 自签证书(仅在需要时)
generate_cert() (
    if ! $ENABLE_HY2 && ! $ENABLE_TUIC; then
        info "跳过证书生成(未选择 HY2 或 TUIC)"
        return 0
    fi

    local cert_dir="${CONFIG_PATH%/*}/certs" work
    info "生成 HY2/TUIC 自签证书..."
    mkdir -p "$cert_dir" || return 1

    if [ -f "$cert_dir/fullchain.pem" ] && [ -f "$cert_dir/privkey.pem" ]; then
        info "证书已存在"
        return 0
    fi
    if [ -L "$cert_dir" ]; then err "证书目录为符号链接且证书不完整，未替换: $cert_dir"; return 1; fi
    umask 077
    work=$(mktemp -d "$cert_dir/.cert.XXXXXX") || return 1
    trap 'rm -rf -- "$work"' EXIT
    if ! openssl req -x509 -newkey rsa:2048 -nodes \
        -keyout "$work/privkey.pem" -out "$work/fullchain.pem" \
        -days 3650 -subj "/CN=www.bing.com"; then
        err "证书生成失败，未覆盖原证书"
        return 1
    fi
    # 两个文件生成成功后才发布；替换链接本身，不改写外部证书或私钥。
    : > "$1" || return 1
    atomic_mv "$work/privkey.pem" "$cert_dir/privkey.pem" || return 1
    atomic_mv "$work/fullchain.pem" "$cert_dir/fullchain.pem" || return 1
    info "证书已生成"
)

# -----------------------
# 生成配置文件
if [ "$OS" = alpine ]; then
    SERVICE_PATH=/etc/init.d/sing-box
else
    SERVICE_PATH=/etc/systemd/system/sing-box.service
fi

# 管理分流前先比对在线规则与旧状态，拒绝覆盖手工规则。
# 生成时使用工作副本与更新后的状态，且输出到单独文件。

_gg_json() {
    local op=$1 config=$2 state=$3 modern=${4:-false} cache
    cache="${CONFIG_PATH%/*}/.rule-set-cache.db"
    jq -s --slurpfile state "$state" --arg op "$op" --arg prefix 'gg-ss-' \
        --arg cache "$cache" --argjson modern "$modern" '
      def legacy: "google-gemini-out";
      def exit_tag: type == "string" and (. == legacy or (startswith($prefix) and length > ($prefix|length)));
      def reserved: . == $prefix or exit_tag or . == "google" or . == "gemini" or . == "system-dns";
      def need($ok; $message): if $ok then . else error($message) end;
      def nonempty: type == "string" and length > 0;
      def ss_exit:
        type == "object" and keys == ["method","password","server","server_port","tag","type"]
        and .type == "shadowsocks" and (.tag | exit_tag) and (.server | nonempty)
        and (.method | nonempty) and (.password | nonempty)
        and (.server_port | type == "number" and . == floor and . >= 1 and . <= 65535);
      def dns: {servers:[{type:"local",tag:"system-dns"}],final:"system-dns"};
      def cache: {enabled:true,path:$cache};
      def remote($tag; $file; $new):
        {type:"remote",tag:$tag,format:"binary",update_interval:"24h",
         url:("https://raw.githubusercontent.com/senshinya/singbox_ruleset/main/rule/"+$file)}
        + (if $new then {http_client:{domain_resolver:"system-dns"}} else {} end);
      def sniff($in): {inbound:$in,port:[443],action:"sniff",sniffer:["tls","quic"]};
      def route($map; $new):
        {final:"direct-out",default_domain_resolver:"system-dns",
         rules:([sniff($map|keys)] + ($map|to_entries|group_by(.value)|map({
           inbound:(map(.key)|sort),rule_set:["google","gemini"],action:"route",outbound:.[0].value
         }))),
         rule_set:[remote("google";"Google/Google.srs";$new),remote("gemini";"Gemini/Gemini.srs";$new)]};
      def clean: (has("route") or has("dns") or (.experimental // {} | has("cache_file"))) | not;
      def canonical_route:
        .rules |= map(if (.inbound | type) == "array" then .inbound |= sort else . end);
      def overlay_map:
        if clean then {}
        else . as $c
          | [ .route.rules[1:][]? | .outbound as $out | .inbound
              | if type == "array" then .[] else . end
              | select(type == "string") | {key:.,value:$out} ] as $pairs
          | ($pairs | from_entries) as $map
          | if ($map | length) > 0 and ($map | all(.[]; exit_tag))
               and $c.dns == dns and $c.experimental.cache_file == cache
               and (($c.route | canonical_route) == route($map;false) or ($c.route | canonical_route) == route($map;true))
            then $map else error("非托管的 Google / Gemini 路由、DNS 或缓存配置") end
        end;
      def exits: [.outbounds[] | select(.tag | exit_tag)];
      def direct: [.outbounds[] | select(.tag == "direct-out")] | length == 1 and .[0].type == "direct";
      def in_tags: [.inbounds[] | .tag | strings];
      def existing($map): (in_tags) as $in | $map | with_entries(select(.key as $k | $in | index($k) != null));
      def check_base:
        need(type == "object" and (.outbounds|type) == "array" and (.inbounds|type) == "array"
             and ((has("experimental")|not) or (.experimental|type) == "object"); "无效的 sing-box 配置")
        | need((.outbounds | all(.[]; type == "object")) and (.inbounds | all(.[]; type == "object")); "无效的入站或出站")
        | need(((exits|map(.tag)|length) == (exits|map(.tag)|unique|length)) and (exits|all(.[]; ss_exit));
               "保留的 Google / Gemini 出站重复或含非托管字段")
        | need((del(.route,.dns,.experimental.cache_file) | .outbounds |= map(select(.tag|exit_tag|not)) |
          [.. | objects | to_entries[] | select(.key as $k | ["tag","outbound","outbounds","detour","domain_resolver","final","inbound","rule_set"] | index($k) != null) |
          .value | if type == "array" then .[] else . end | select(type=="string" and reserved)] | length) == 0;
          "保留的 Google / Gemini 名称被非托管配置使用");
      def live_legacy($map):
        direct and (exits | map(.tag)) == [legacy] and ($map|length) > 0 and ($map|all(.[]; . == legacy));
      def validate_state:
        need(type == "object" and (.google|type) == "object"; "缺少 Google / Gemini 状态")
        | .google
        | need((.default == "" or (.default|exit_tag)) and (.bindings|type) == "object" and (.labels|type) == "object";
            "无效的 Google / Gemini 状态")
        | need(all(.bindings|to_entries[]; (.key|nonempty) and (.value == "default" or (.value | exit_tag)))
               and all(.labels|to_entries[]; (.key|exit_tag) and (.value|type) == "string"); "无效的出站绑定或标签");
      def effective($g): $g.bindings | with_entries(if .value == "default" then .value = $g.default else . end);
      def check_targets($g; $map):
        (exits | map(.tag) | sort) as $out
        | need($out == ([$g.default | select(. != "")] + ($g.labels|keys) + [$map[]] | unique);
            "Google / Gemini 状态与保留出站不符（包括无效的默认出站或绑定）")
        | need(existing($map) == $map; "Google / Gemini 绑定指向不存在的入站")
        | need(if ($map|length) > 0 then direct
          elif ($out|length) > 0 then (.outbounds[0].tag|exit_tag|not)
          else true end; "缺少 direct-out，或未绑定的 Google / Gemini 出站排在默认位置");
      def apply_overlay($map):
        (if clean then . else del(.route,.dns,.experimental.cache_file)
           | if .experimental == {} then del(.experimental) else . end end)
        | if ($map|length) == 0 then .
          else .dns = dns | .route = route($map;$modern) | .experimental.cache_file = cache end;

      need(length == 1 and ($state|length) == 1; "需要单个配置和状态 JSON")
      | .[0] as $c | $state[0] as $s
      | if $op == "load" then
          if $s.google.default != "" then empty else
            (try ($c | check_base | overlay_map) catch null) as $map
            | if $map != null and ($c | live_legacy($map)) then
                $s | .google.default = legacy | .google.labels[legacy] = "原有出口"
                   | .google.bindings = ($c | existing($map) | map_values("default"))
              else empty end
          end
        else
          ($s | validate_state) as $g | effective($g) as $want
          | $c | check_base | overlay_map as $seen | check_targets($g;$want)
          | if $op == "assert" then
              (if live_legacy($seen) then existing($seen) else $seen end) as $actual
              | need($actual == $want; "Google / Gemini 路由与状态不符") | true
            elif $op == "needs_rules" then ($want | length)
            else apply_overlay($want) end
        end
    ' "$config"
}

gg_load_legacy() (
    umask 077
    local tmp
    [ ! -d "$2" ] || return 1
    tmp=$(mktemp "${2}.gg.XXXXXX") || return 1
    trap 'rm -f -- "$tmp"' EXIT
    _gg_json load "$1" "$2" > "$tmp" || return 1
    [ -s "$tmp" ] || return 0
    mv -f -- "$tmp" "$2"
)

gg_assert_managed() {
    if ! _gg_json assert "$1" "$2" >/dev/null; then
        err '无法安全合并现有分流或手写规则，未修改配置'
        return 1
    fi
}

gg_render() {
    local count version major minor modern=false
    if [[ "$1" -ef /dev/fd/1 || "$2" -ef /dev/fd/1 ]]; then
        printf '%s\n' '请将 gg_render 的输出重定向到独立的候选文件' >&2
        return 1
    fi
    count=$(_gg_json needs_rules "$1" "$2") || return 1
    if (( count > 0 )); then
        version=$(sing-box version) || return 1
        if [[ "$version" =~ ^sing-box[[:blank:]]version[[:blank:]]v?([0-9]+)\.([0-9]+)\. ]]; then
            major=${BASH_REMATCH[1]} minor=${BASH_REMATCH[2]}
            if (( 10#$major > 1 || (10#$major == 1 && 10#$minor >= 14) )); then
                modern=true
            elif (( 10#$major != 1 || 10#$minor < 12 )); then
                printf '%s\n' 'Google / Gemini 分流需要 sing-box 1.12 或更新版本' >&2
                return 1
            fi
        else
            printf '%s\n' '无法识别 sing-box 版本' >&2
            return 1
        fi
    fi
    _gg_json render "$1" "$2" "$modern"
}

gg_prompt_outbound() (
    set +x
    local tag=$1 link GOOGLE_GEMINI_HOST GOOGLE_GEMINI_PORT GOOGLE_GEMINI_METHOD GOOGLE_GEMINI_PASSWORD
    case "$tag" in
        google-gemini-out) ;;
        gg-ss-?*) ;;
        *) printf '%s\n' '无效的 Google / Gemini 出站名称' >&2; return 1 ;;
    esac
    while :; do
        printf '%s' '粘贴 Shadowsocks 出口 ss:// 链接（不回显，留空手动填写）: ' >&2
        if ! IFS= read -rs link; then printf '\n' >&2; return 1; fi
        printf '\n' >&2
        if [ -z "$link" ]; then
            prompt_ss_exit_details >&2 || return 1
            break
        fi
        if parse_ss_exit_link "$link" >&2; then break; fi
        printf '%s\n' '未能解析该 SS 链接，请重试，或按回车手动填写' >&2
    done
    printf '%s' "$GOOGLE_GEMINI_PASSWORD" | jq -n --arg tag "$tag" --arg server "$GOOGLE_GEMINI_HOST" \
        --argjson server_port "$GOOGLE_GEMINI_PORT" --arg method "$GOOGLE_GEMINI_METHOD" \
        --rawfile password /dev/stdin \
        '{type:"shadowsocks",tag:$tag,server:$server,server_port:$server_port,method:$method,password:$password}'
)

# 管理数据只保存显示信息和分流选择；凭据只在 sing-box 配置内。
managed_state_path() { printf '%s/.deploy-state.json\n' "${CONFIG_PATH%/*}"; }

write_empty_state() {
    jq -n --arg host "$1" --arg suffix "$2" '{host:$host,suffix:$suffix,nodes:{},google:{default:"",bindings:{},labels:{}}}' > "$3"
}

load_managed_state() {
    local config="$1" state="$2" existing host='' suffix='' key='' dir
    existing=$(managed_state_path) || return 1
    dir=${config%/*}
    jq -e 'type == "object" and (.inbounds|type == "array") and (.outbounds|type == "array")' "$config" >/dev/null || {
        err '现有配置不是可管理的 sing-box JSON，未修改配置'; return 1;
    }
    if [ -e "$existing" ] || [ -L "$existing" ]; then
        if ! jq -e 'type == "object" and (.host|type == "string") and (.suffix|type == "string") and
          (.nodes|type == "object") and (.google.default|type == "string") and
          (.google.bindings|type == "object") and (.google.labels|type == "object")' "$existing" >/dev/null; then
            err "部署元数据无法读取，未修改配置: $existing"
            return 1
        fi
        cp -- "$existing" "$state" || return 1
    else
        if [ -f "$dir/.config_cache" ]; then
            host=$(awk '/^CUSTOM_IP=/ {sub(/^CUSTOM_IP=/,""); print}' "$dir/.config_cache") || return 1
            host=${host//\\[/[}; host=${host//\\]/]}
            case "$host" in "''"|'""') host='' ;; esac
            valid_ss_exit_host "${host#[}" || {
                if [[ "$host" != \[*\] ]] || ! valid_ss_ipv6 "${host:1:${#host}-2}"; then host=''; fi
            }
        fi
        if [ -f /root/node_names.txt ]; then suffix=$(</root/node_names.txt) || return 1; fi
        key=$(_multi_uri_legacy_public_key "$config") || key=''
        jq --arg host "$host" --arg suffix "$suffix" --arg key "$key" '
          {"ss-in":"ss","hy2-in":"hy2","tuic-in":"tuic","vless-in":"reality","anytls-in":"anytls"} as $names
          | {host:$host,suffix:$suffix,google:{default:"",bindings:{},labels:{}},nodes:
              ([.inbounds[]? | select(.tag and $names[.tag])
                | {key:.tag,value:({legacy_name:$names[.tag]} +
                  (if .tls.reality.enabled == true then {public_key:$key} else {} end))}] | from_entries)}
        ' "$config" > "$state" || return 1
    fi
    gg_load_legacy "$config" "$state"
}

# 允许带配置的节点共用端口，但 TCP 和 UDP 的占用分别检测。
plan_port_free() {
    local config="$1" plan="$2" type="$3" port="$4" listeners sockets
    listeners=$(configured_listeners "$config") || return 1
    if ! jq -e --arg type "$type" --argjson port "$port" '
        def net($t): if $t == "shadowsocks" then ["tcp","udp"]
          elif $t == "hysteria2" or $t == "tuic" then ["udp"] else ["tcp"] end;
        all(.[]; .port != $port or (net(.type) - net($type) == net(.type)))
    ' "$plan" >/dev/null; then return 1; fi
    case "$type" in shadowsocks) type=both ;; hysteria2|tuic) type=udp ;; *) type=tcp ;; esac
    if awk -v p="$port" -v net="$type" '$2 == p && ($1 == net || $1 == "any" || net == "both") {used=1} END {exit !used}' <<< "$listeners"; then return 1; fi
    sockets=$(ss -H -lntu) || return 1
    ! awk -v p="$port" -v net="$type" '($1 == net || net == "both") && $5 ~ (":" p "$") {used=1} END {exit !used}' <<< "$sockets"
}

choose_plan_port() {
    local config="$1" plan="$2" type="$3" custom="$4" port i
    while $custom; do
        read -r -p '端口 [自动]：' port || return 1
        [ -n "$port" ] || break
        if valid_port "$port" && plan_port_free "$config" "$plan" "$type" "$port"; then printf '%s\n' "$port"; return; fi
        warn '端口无效或已被同一传输协议占用' >&2
    done
    for ((i=0; i<100; i++)); do
        port=$(rand_port) || return 1
        if plan_port_free "$config" "$plan" "$type" "$port"; then printf '%s\n' "$port"; return; fi
    done
    err '未能找到可用端口'
    return 1
}

prompt_inbound_auth() {
    local type="$1" method="$2" pass='' uuid='' user='' text
    if [[ "$type" = vless || "$type" = tuic ]]; then
        while :; do
            read -r -p 'UUID [自动生成]：' uuid || return 1
            if [ -z "$uuid" ] || [[ "$uuid" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]]; then break; fi
            warn '请输入合法 UUID' >&2
        done
    fi
    if [ "$type" = anytls ]; then
        while :; do
            read -r -p 'AnyTLS 用户名 [自动生成]：' user || return 1
            if [ -z "$user" ] || [[ "$user" =~ ^[A-Za-z0-9_.-]{1,48}$ ]]; then break; fi
            warn '用户名仅支持 1–48 个字母、数字、点、下划线或横线' >&2
        done
    fi
    if [ "$type" != vless ]; then
        while :; do
            if ! IFS= read -rs -p '密码 [自动生成，不回显]：' pass; then printf '\n' >&2; return 1; fi
            printf '\n' >&2
            if [ -z "$pass" ]; then break; fi
            if [ "$type" = shadowsocks ]; then
                # 此处是入站服务器的单一密钥，而不是多用户客户端的拼接密钥。
                if valid_ss_exit_password "$method" "$pass" && [[ "$method" != 2022-* || "$pass" != *:* ]]; then break; fi
            elif text=$(printf '%s' "$pass" | ss_utf8_text) && [ "$text" = "$pass" ]; then break; fi
            warn '无效密码；SS 2022 需填写对应长度的单个 Base64 密钥' >&2
        done
    fi
    printf '%s\n' "$pass" "$uuid" "$user" | jq -Rn '[inputs] | {password:.[0],uuid:.[1],user:.[2]}'
}

append_plan() {
    local config="$1" plan="$2" type="$3" custom="$4" method="${5:-2022-blake3-aes-128-gcm}" sni="${6:-addons.mozilla.org}"
    local prefix tag choice port n=1 tmp="$2.next" auth="$2.auth"
    case "$type" in shadowsocks) prefix=ss ;; hysteria2) prefix=hy2 ;; *) prefix="$type" ;; esac
    until jq -e --slurpfile plan "$plan" --arg tag "$prefix-$n" '
        all(.inbounds[]?; .tag != $tag) and all($plan[0][]; .tag != $tag)' "$config" >/dev/null; do ((n+=1)); done
    tag="$prefix-$n"
    printf '配置 %s (%s)\n' "$tag" "$type"
    if $custom; then
        while :; do
            read -r -p "实例名称 [$tag]（字母、数字、-_）：" choice || return 1
            choice=${choice:-$tag}
            if [[ "$choice" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,47}$ ]] && jq -e --slurpfile plan "$plan" --arg tag "$choice" '
                all(.inbounds[]?; .tag != $tag) and all($plan[0][]; .tag != $tag)' "$config" >/dev/null; then
                tag="$choice"; break
            fi
            warn '实例名称无效或已存在'
        done
        if [ "$type" = shadowsocks ]; then
            while :; do
                read -r -p "SS 加密方式 [$method]：" choice || return 1
                choice=${choice:-$method}
                if supported_ss_exit_method "$choice"; then method="$choice"; break; fi
                warn '不支持该 SS 加密方式'
            done
        fi
        if [[ "$type" = vless || "$type" = anytls ]]; then
            while :; do
                read -r -p "Reality SNI [$sni]：" choice || return 1
                choice=${choice:-$sni}
                if valid_domain_name "$choice"; then sni="$choice"; break; fi
                warn '请输入合法域名'
            done
        fi
    fi
    port=$(choose_plan_port "$config" "$plan" "$type" "$custom") || return 1
    if $custom; then prompt_inbound_auth "$type" "$method" > "$auth" || return 1; else printf '{}\n' > "$auth" || return 1; fi
    jq --arg type "$type" --arg tag "$tag" --argjson port "$port" --arg method "$method" --arg sni "$sni" --slurpfile auth "$auth" '
        . += [{type:$type,tag:$tag,port:$port,method:$method,sni:$sni,auth:$auth[0]}]
    ' "$plan" > "$tmp" && atomic_mv "$tmp" "$plan" && rm -f -- "$auth"
}

plan_new_inbounds() {
    local config="$1" plan="$2" choice entry idx count n total custom=false valid
    local -a types=(shadowsocks hysteria2 tuic vless anytls) entries counts
    printf '%s\n' '1) Shadowsocks  2) Hysteria2  3) TUIC  4) VLESS Reality  5) AnyTLS Reality'
    while :; do
        read -r -a entries -p '选择协议（如 1 2 4x2，0 返回）：' || return 1
        if [ -z "${entries[0]:-}" ]; then warn '请至少选择一种协议'; continue; fi
        [ "${entries[*]}" != 0 ] || return 1
        counts=(0 0 0 0 0); total=0; valid=true
        for entry in "${entries[@]}"; do
            if [[ ! "$entry" =~ ^([1-5])(x([1-9][0-9]?))?$ ]]; then valid=false; break; fi
            idx=$((BASH_REMATCH[1]-1)); count=${BASH_REMATCH[3]:-1}
            counts[idx]=$((counts[idx]+count)); total=$((total+count))
        done
        if $valid && ((total > 0 && total <= 50)); then break; fi
        warn '请输入有效的编号和数量，一次最多新增 50 个入站'
    done
    read -r -p '端口和凭据：[回车] 自动生成 / [e] 自定义名称、端口和凭据：' choice || return 1
    if [[ "$choice" == [Ee] ]]; then custom=true; fi
    for idx in "${!types[@]}"; do
        for ((n=0; n<counts[idx]; n++)); do
            append_plan "$config" "$plan" "${types[idx]}" "$custom" || return 1
        done
    done
}

# 确认后才生成凭据。密码和 Reality 私钥走标准输入，不作为外部命令参数。
realize_plan() {
    local config="$1" state="$2" plan="$3" object fields type tag port method sni copy_from pass uuid user kp key pub sid size obfs
    while IFS= read -r object; do
        fields=$(jq -r '[.type,.tag,.port,.method,.sni] | @tsv' <<< "$object") || return 1
        IFS=$'\t' read -r type tag port method sni <<< "$fields" || return 1
        pass=$(jq -r '.auth.password // ""' <<< "$object") || return 1
        uuid=$(jq -r '.auth.uuid // ""' <<< "$object") || return 1
        user=$(jq -r '.auth.user // ""' <<< "$object") || return 1
        copy_from=$(jq -r '.copy_from // ""' <<< "$object") || return 1
        key='' pub='' sid='' obfs=''
        case "$type" in
            shadowsocks)
                size=16; case "$method" in 2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305) size=32 ;; esac
                if [ -z "$pass" ]; then pass=$(openssl rand -base64 "$size") || return 1; fi ;;
            hysteria2|tuic|vless|anytls) ;;
            *) return 1 ;;
        esac
        if [[ "$type" != shadowsocks && "$type" != vless && -z "$pass" ]]; then pass=$(rand_pass) || return 1; fi
        if [[ ( "$type" = vless || "$type" = tuic ) && -z "$uuid" ]]; then uuid=$(rand_uuid) || return 1; fi
        if [[ "$type" = anytls && -z "$user" ]]; then user=$(openssl rand -hex 4) || return 1; fi
        if [[ "$type" = hysteria2 && -n "$copy_from" ]] && jq -e --arg tag "$copy_from" '
            any(.inbounds[]; .tag==$tag and .obfs.password!=null)' "$config" >/dev/null; then
            obfs=$(rand_pass) || return 1
        fi
        if [[ "$type" = vless || "$type" = anytls ]]; then
            kp=$(sing-box generate reality-keypair) || return 1
            key=$(awk '/PrivateKey/{print $NF}' <<< "$kp") && pub=$(awk '/PublicKey/{print $NF}' <<< "$kp") || return 1
            sid=$(openssl rand -hex 8) || return 1
            [ -n "$key" ] && [ -n "$pub" ] || return 1
        fi
        printf '%s\n' "$pass" "$uuid" "$user" "$key" "$sid" "$obfs" | jq --rawfile secrets /dev/stdin \
          --arg type "$type" --arg tag "$tag" --argjson port "$port" --arg method "$method" --arg sni "$sni" \
          --arg certdir "${CONFIG_PATH%/*}/certs" --arg copy_from "$copy_from" '
          ($secrets | split("\n")) as [$pass,$uuid,$user,$key,$sid,$obfs]
          | {enabled:true,alpn:["h3"],certificate_path:($certdir+"/fullchain.pem"),key_path:($certdir+"/privkey.pem")} as $cert
          | {enabled:true,server_name:$sni,reality:{enabled:true,handshake:{server:$sni,server_port:443},private_key:$key,short_id:[$sid]}} as $reality
          | .inbounds += [(
            if $copy_from != "" then
              first(.inbounds[]|select(.tag==$copy_from)) | .tag=$tag | .listen_port=$port
              | if $type=="shadowsocks" then .password=$pass else
                  (if $type=="vless" or $type=="tuic" then .users[0].uuid=$uuid else . end)
                  | (if $type!="vless" then .users[0].password=$pass else . end)
                  | (if $type=="anytls" then .users[0].name=$user else . end)
                  | (if $obfs!="" then .obfs.password=$obfs else . end)
                  | (if $key!="" then .tls.reality.private_key=$key | .tls.reality.short_id=[$sid] else . end)
                end
            else {type:$type,tag:$tag,listen:"::",listen_port:$port} +
              (if $type=="shadowsocks" then {method:$method,password:$pass}
               elif $type=="hysteria2" then {users:[{password:$pass}],tls:$cert}
               elif $type=="tuic" then {users:[{uuid:$uuid,password:$pass}],congestion_control:"bbr",tls:$cert}
               elif $type=="vless" then {users:[{uuid:$uuid,flow:"xtls-rprx-vision"}],tls:$reality}
               else {users:[{name:$user,password:$pass}],padding_scheme:[],tls:$reality} end)
            end)]
        ' "$config" > "$config.next" && atomic_mv "$config.next" "$config" || return 1
        jq --arg tag "$tag" --arg pub "$pub" '.nodes[$tag] = (if $pub == "" then {} else {public_key:$pub} end)' \
            "$state" > "$state.next" && atomic_mv "$state.next" "$state" || return 1
    done < <(jq -c '.[]' "$plan")
}

assign_binding() {
    local state="$1" tag="$2" mode="$3"
    jq --arg tag "$tag" --arg mode "$mode" '
        if $mode == "off" then del(.google.bindings[$tag]) else .google.bindings[$tag] = $mode end
    ' "$state" > "$state.next" && atomic_mv "$state.next" "$state"
}

binding_overview() {
    jq -r --slurpfile s "$2" '
      $s[0].google as $g | "SS 出口：" + (if ($g.labels | length) == 0 then "无" else ($g.labels | values | join("、")) end),
      "默认出口：" + ($g.labels[$g.default] // "未设置"),
      (.inbounds[]? | select(.tag) | .tag as $tag | ($g.bindings[$tag] // "off") as $m
       | "  \($tag | @json) (\(.type), 端口 \(.listen_port // "-")) → " +
          (if $m == "off" then "不分流/未托管" elif $m == "default" then "继承默认（" + ($g.labels[$g.default] // "未设置") + "）"
           else ($g.labels[$m] // "出口缺失") end))' "$1"
}

choose_exit() {
    local state="$1" allow_modes="${2:-false}" answer row n=0
    local -a tags=()
    while IFS= read -r row; do
        tags[n]="${row%%$'\t'*}"
        ((n+=1))
        printf '  %d) %s\n' "$n" "${row#*$'\t'}" >&2
    done < <(jq -r '.google.labels|to_entries[]|[.key,.value]|@tsv' "$state")
    if ((n == 0)); then err '还没有 SS 出口，请先添加'; return 1; fi
    if $allow_modes; then printf '  d) 继承默认  n) 不分流\n' >&2; fi
    while :; do
        read -r -p '选择出口 [回车取消]：' answer || return 1
        case "$answer" in '') return 1 ;; d) if $allow_modes; then echo default; return; fi ;; n) if $allow_modes; then echo off; return; fi ;; esac
        if [[ "$answer" =~ ^[1-9][0-9]{0,5}$ ]] && ((answer <= n)); then printf '%s\n' "${tags[answer-1]}"; return; fi
        warn '请输入列表中的选项' >&2
    done
}

choose_inbound() {
    local config="$1" type="${2:-}" answer row n=0
    local -a entries=()
    while IFS= read -r row; do
        entries[n]="${row%%$'\t'*}"
        ((n+=1))
        printf '  %d) %s\n' "$n" "${row#*$'\t'}" >&2
    done < <(jq -r --arg type "$type" '.inbounds[]? | select(.tag and ($type == "" or .type == $type))
        | (.tag|@json) + "\t" + "\(.tag|@json) · \(.type) · 端口 \(.listen_port // "-")"' "$config")
    if ((n == 0)); then err '没有可选的入站'; return 1; fi
    while :; do
        read -r -p '选择入站 [回车取消]：' answer || return 1
        [ -n "$answer" ] || return 1
        if [[ "$answer" =~ ^[1-9][0-9]{0,5}$ ]] && ((answer <= n)); then
            jq -r '.' <<< "${entries[answer-1]}"
            return $?
        fi
        warn '请输入列表中的编号' >&2
    done
}

add_named_exit() {
    local config="$1" state="$2" label tag n=1 tmp="$1.exit"
    while :; do
        read -r -p 'SS 出口名称（如 日本、新加坡）：' label || return 1
        [ -n "$label" ] || return 1
        if [[ "${#label}" -le 48 && ! "$label" =~ [[:cntrl:]] ]] && jq -e --arg label "$label" 'all(.google.labels[]; . != $label)' "$state" >/dev/null; then break; fi
        warn '名称无效或已存在'
    done
    until jq -e --arg tag "gg-ss-$n" 'all(.outbounds[]?; .tag != $tag)' "$config" >/dev/null; do ((n+=1)); done
    tag="gg-ss-$n"
    gg_prompt_outbound "$tag" > "$tmp" || return 1
    jq --slurpfile exit "$tmp" '.outbounds += $exit' "$config" > "$config.next" && atomic_mv "$config.next" "$config" || return 1
    rm -f -- "$tmp" || return 1
    jq --arg tag "$tag" --arg label "$label" '.google.labels[$tag] = $label | if .google.default == "" then .google.default=$tag else . end' \
        "$state" > "$state.next" && atomic_mv "$state.next" "$state" || return 1
    NEW_EXIT="$tag"
}

fresh_gg_wizard() {
    local config="$1" state="$2" plan="$3" answer tag mode selection
    read -r -p '启用 Google / Gemini 分流？[y/N] ' answer || return 1
    [[ "$answer" =~ ^[Yy]$ ]] || return 0
    while :; do
        add_named_exit "$config" "$state" || return 1
        read -r -p '继续添加 SS 出口？[y/N] ' answer || return 1
        [[ "$answer" =~ ^[Yy]$ ]] || break
    done
    if jq -e '.google.labels|length > 1' "$state" >/dev/null; then
        info '选择默认分流出口'
        selection=$(choose_exit "$state") || return 1
        jq --arg tag "$selection" '.google.default=$tag' "$state" > "$state.next" && atomic_mv "$state.next" "$state" || return 1
    fi
    jq --slurpfile p "$plan" '.google.bindings=($p[0]|map({key:.tag,value:"default"})|from_entries)' \
        "$state" > "$state.next" && atomic_mv "$state.next" "$state" || return 1
    read -r -p '分流：[回车] 全部继承默认 / [e] 设置例外：' answer || return 1
    if [[ "$answer" =~ ^[Ee]$ ]]; then
        jq --slurpfile p "$plan" '.inbounds=($p[0]|map({tag,type,listen_port:.port}))' "$config" > "$config.preview" || return 1
        while tag=$(choose_inbound "$config.preview"); do
            mode=$(choose_exit "$state" true) || continue
            assign_binding "$state" "$tag" "$mode" || return 1
        done
    fi
}

create_config() (
    local config="$FRESH_WORK/config.json" state="$FRESH_WORK/state.json" plan="$FRESH_WORK/plan.json" path
    realize_plan "$config" "$state" "$plan" || return 1
    gg_render "$config" "$state" > "$config.next" || return 1
    check_candidate "$config.next" || { err '候选配置校验失败，未发布'; return 1; }
    path=$(managed_state_path) || return 1
    : > "$1" || return 1
    atomic_mv "$config.next" "$CONFIG_PATH" && atomic_mv "$state" "$path"
)

prepare_fresh_configuration() (
    umask 077
    local expected="$1" current host suffix answer preview FRESH_WORK ENABLE_HY2=false ENABLE_TUIC=false
    if [ "$expected" = new ]; then
        if [ -e "$CONFIG_PATH" ] || [ -L "$CONFIG_PATH" ]; then err '已出现现有配置，请重新运行'; return 1; fi
    else
        current=$(sha256sum -- "$CONFIG_PATH") || return 1
        if [ "$current" != "$expected" ]; then err '配置已改变，请重新确认'; return 1; fi
    fi
    require_direct_deployment || return 1
    mkdir -p -- "${CONFIG_PATH%/*}" || return 1
    FRESH_WORK=$(mktemp -d "${CONFIG_PATH%/*}/.fresh.XXXXXX") || return 1
    trap 'rm -rf -- "$FRESH_WORK"' EXIT
    jq -n '{log:{level:"info",timestamp:true},ntp:{enabled:true,server:"time.apple.com",server_port:123,interval:"30m"},inbounds:[],outbounds:[{type:"direct",tag:"direct-out"}]}' \
        > "$FRESH_WORK/config.json" || return 1
    printf '[]\n' > "$FRESH_WORK/plan.json" || return 1
    plan_new_inbounds "$FRESH_WORK/config.json" "$FRESH_WORK/plan.json" || return 1
    read -r -p '节点名称后缀 [无]：' suffix || return 1
    if [ -n "$suffix" ]; then suffix="-$suffix"; fi
    while :; do
        read -r -p '节点连接域名或 IP [自动检测]：' host || return 1
        case "$host" in \[*\]) host=${host:1:${#host}-2} ;; esac
        if [ -z "$host" ] || valid_ss_exit_host "$host"; then break; fi
        warn '请输入有效域名、IPv4 或 IPv6 地址'
    done
    write_empty_state "$host" "$suffix" "$FRESH_WORK/state.json" || return 1
    fresh_gg_wizard "$FRESH_WORK/config.json" "$FRESH_WORK/state.json" "$FRESH_WORK/plan.json" || return 1
    preview="$FRESH_WORK/preview.json"
    jq '{inbounds:map({tag,type,listen_port:.port})}' "$FRESH_WORK/plan.json" > "$preview" || return 1
    binding_overview "$preview" "$FRESH_WORK/state.json" || return 1
    if [ "$expected" != new ]; then warn '本次为全量重建：旧入站和分流将被替换，旧配置会保留在备份目录'; fi
    read -r -p '确认应用？[y/N] ' answer || return 1
    [[ "$answer" =~ ^[Yy]$ ]] || return 0
    if jq -e 'any(.[]; .type=="hysteria2" or .type=="tuic")' "$FRESH_WORK/plan.json" >/dev/null; then ENABLE_HY2=true; fi
    deploy_config "$expected" || return 1
    multi_save_uris "$CONFIG_PATH" "$(managed_state_path)" || warn '客户端链接未写入，请通过面板重试'
    publish_management_panel || return 1
    info '部署完成。客户端链接也可通过管理面板查看。'
)

run_installer() {
    local choice expected=new
    if [ -e "$CONFIG_PATH" ] || [ -L "$CONFIG_PATH" ]; then
        printf '%s\n' '检测到已有配置：' '1) 新增入站（保留原节点和分流）' \
            '2) 管理现有入站或 Google / Gemini 出口' '3) 全量重建（覆盖配置）' '0) 退出 [默认]'
        read -r -p '选项 [0]：' choice || return 0
        case "$choice" in
            1|2)
                if ! command -v jq >/dev/null || ! command -v flock >/dev/null || ! command -v ss >/dev/null; then install_deps || return 1; fi
                publish_management_panel || return 1
                if [ "$choice" = 1 ]; then "$PANEL_PATH" --add-inbounds; else "$PANEL_PATH"; fi
                return $? ;;
            3)
                if [ ! -f "$CONFIG_PATH" ]; then err '现有配置不是普通文件，不会覆盖'; return 1; fi
                expected=$(sha256sum -- "$CONFIG_PATH") || return 1
                warn '全量重建不会保留原有端口、凭据或分流绑定'
                read -r -p '输入 REBUILD 继续（最终应用前还会确认）：' choice || return 0
                [ "$choice" = REBUILD ] || return 0 ;;
            *) return 0 ;;
        esac
    fi
    install_deps || return 1
    with_config_lock prepare_fresh_configuration "$expected"
}

setup_service() (
    local singbox_bin candidate
    info "配置系统服务..."
    singbox_bin=$(command -v sing-box 2>/dev/null || true)
    if [ -z "$singbox_bin" ] || [ ! -x "$singbox_bin" ]; then
        err "未找到可执行的 sing-box 二进制文件"
        return 1
    fi
    if [ -L "$SERVICE_PATH" ] && [ "$SERVICE_PATH" -ef /dev/null ]; then
        err "服务已被屏蔽，请先解除屏蔽: $SERVICE_PATH"
        return 1
    fi
    # 原子替换路径本身。若它原先是符号链接，绝不改写其目标文件。
    candidate=$(mktemp "$SERVICE_PATH.new.XXXXXX") || return 1
    trap 'rm -f -- "$candidate"' EXIT

    if [ "$OS" = "alpine" ]; then
        if ! {
            if ! cat <<'OPENRC_HEAD'
#!/sbin/openrc-run

name="sing-box"
description="Sing-box Proxy Server"
OPENRC_HEAD
            then return 1; fi
            printf 'command="%s"\n' "$singbox_bin" || return 1
            cat <<'OPENRC_TAIL'
command_args="run -c /etc/sing-box/config.json"
pidfile="/run/${RC_SVCNAME}.pid"
output_log="/var/log/sing-box.log"
error_log="/var/log/sing-box.err"
# 自动拉起（程序崩溃、OOM、被 kill 后自动恢复）
supervisor=supervise-daemon
supervise_daemon_args="--respawn-max 0 --respawn-delay 5"

depend() {
    need net
    after firewall
}

start_pre() {
    checkpath --directory --mode 0755 /var/log
    checkpath --directory --mode 0755 /run
}
OPENRC_TAIL
        } > "$candidate"; then return 1; fi

        chmod 755 "$candidate" && atomic_mv "$candidate" "$SERVICE_PATH" || return 1
        if ! service_ctl restart || ! wait_service_ready; then
            err "服务启动失败"
            tail -20 /var/log/sing-box.err 2>/dev/null || tail -20 /var/log/sing-box.log 2>/dev/null || true
            return 1
        fi
        rc-update add "$SERVICE_NAME" default >/dev/null 2>&1 || warn "添加开机自启失败"
        info "✅ OpenRC 入站已就绪"
    else
        if ! {
            if ! cat <<'SYSTEMD_HEAD'
[Unit]
Description=Sing-box Proxy Server
Documentation=https://sing-box.sagernet.org
After=network.target nss-lookup.target
Wants=network.target

[Service]
Type=simple
User=root
WorkingDirectory=/etc/sing-box
SYSTEMD_HEAD
            then return 1; fi
            printf 'ExecStart=%s run -c /etc/sing-box/config.json\n' "$singbox_bin" || return 1
            cat <<'SYSTEMD_TAIL'
ExecReload=/bin/kill -HUP $MAINPID
Restart=on-failure
RestartSec=10s
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
SYSTEMD_TAIL
        } > "$candidate"; then return 1; fi

        chmod 644 "$candidate" && atomic_mv "$candidate" "$SERVICE_PATH" || return 1
        systemctl daemon-reload || return 1
        if ! service_ctl restart || ! wait_service_ready; then
            err "服务启动失败"
            journalctl -u "$SERVICE_NAME" -n 30 --no-pager || true
            return 1
        fi
        service_ctl enable >/dev/null 2>&1 || warn "添加开机自启失败"
        info "✅ Systemd 入站已就绪"
    fi

    info "服务配置完成: $SERVICE_PATH"
)

restore_deployment() {
    local snapshot="$1" was_running="$2" service_changed="$3" file saved restore_path link_target failed=false
    shift 3
    if $service_changed && ! $was_running; then
        # 先停止失败的新服务，再恢复或移除它的服务定义。
        if ! service_ctl stop >/dev/null 2>&1 && service_is_active; then failed=true; fi
    fi
    for file in "$@"; do
        saved="$snapshot/${file##*/}"
        if [ -L "$saved" ]; then
            if ! link_target=$(readlink "$saved") || ! restore_path=$(mktemp "$file.restore.XXXXXX"); then
                failed=true
            elif ! ln -sf -- "$link_target" "$restore_path" || ! atomic_mv "$restore_path" "$file"; then
                failed=true
                rm -f -- "$restore_path" || true
            fi
        elif [ -e "$saved" ]; then
            if ! restore_path=$(mktemp "$file.restore.XXXXXX"); then
                failed=true
            elif ! cp -af -- "$saved" "$restore_path" || ! atomic_mv "$restore_path" "$file"; then
                failed=true
                rm -f -- "$restore_path" || true
            fi
        elif ! rm -f -- "$file"; then
            failed=true
        fi
    done
    if $failed; then
        err "无法完整恢复部署文件，请检查备份目录: $snapshot"
        return 1
    fi
    if ! $service_changed; then return 0; fi
    if [ "$OS" != alpine ]; then systemctl daemon-reload || return 1; fi
    if ! $was_running; then return 0; fi

    service_ctl restart && wait_service_ready
}

deploy_config() (
    require_direct_deployment || return 1
    local config_dir was_running=false service_changed=false package_started=false committed=false
    local snapshot file reinstall=n expected="$1"
    config_dir=$(dirname "$CONFIG_PATH") || return 1
    local -a files=("$CONFIG_PATH" "$config_dir/.deploy-state.json" "$config_dir/uris.txt" "$config_dir/.config_cache" "$config_dir/.protocols"
        "$config_dir/.reality_pub" "$config_dir/.reality_sid" "$SERVICE_PATH"
        "$config_dir/certs/fullchain.pem" "$config_dir/certs/privkey.pem")
    mkdir -p "$config_dir" || return 1
    snapshot=$(mktemp -d "$config_dir/.deployment.XXXXXX") || return 1
    trap '
        if [ -f "$snapshot/.package-started" ]; then
            package_started=true
            service_changed=true
        fi
        if ! $committed && { $package_started || [ -f "$snapshot/.applying" ]; }; then
            warn "部署失败，正在恢复原配置和服务"
            if $package_started; then warn "不会自动回退软件包版本；如需降级，请通过系统包管理器处理"; fi
            if restore_deployment "$snapshot" "$was_running" "$service_changed" "${files[@]}"; then
                info "原配置和服务运行状态已恢复"
            else
                err "回滚未完成，请检查服务日志和备份目录: $snapshot"
                exit 1
            fi
        fi
        if $committed && [ "$expected" != new ]; then
            info "重建前的备份已保留（含凭据，仅管理员可访问）: $snapshot"
        else
            rm -rf -- "$snapshot"
        fi
    ' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    if service_is_active; then was_running=true; fi
    for file in "${files[@]}"; do
        if [ -d "$file" ] || { [ -e "$file" ] && [ ! -f "$file" ] && [ ! -L "$file" ]; }; then
            err "预期为普通文件或符号链接，未修改部署: $file"
            return 1
        fi
        if [ -e "$file" ] || [ -L "$file" ]; then
            cp -a -- "$file" "$snapshot/${file##*/}" || return 1
        fi
    done

    # 重新配置不重新安装包；独立的软件包更新有自己的回退事务。
    if ! command -v sing-box >/dev/null 2>&1; then reinstall=y; fi
    if [ "$reinstall" = y ]; then install_singbox "$snapshot/.package-started" || return 1; fi
    generate_cert "$snapshot/.applying" || return 1
    create_config "$snapshot/.applying" || return 1
    service_changed=true
    setup_service || return 1
    committed=true
    if [ "$OS" = alpine ]; then remember_alpine_package || warn "未能保存 Alpine 软件包供将来回退"; fi
)

# -----------------------
# 链接参数使用 UTF-8 字节编码；SS 2022 必须保留 method:password 的冒号。
uri_encode() { printf '%s' "$1" | jq -Rjs '@uri'; }

ss_uri_userinfo() {
    if [[ "$1" == 2022-* ]]; then
        uri_encode "$1" && printf ':' && uri_encode "$2"
    else
        printf '%s:%s' "$1" "$2" | base64 | tr -d '\r\n=' | tr '/+' '_-'
    fi
}

_multi_uri_err() { printf 'URI export: %s\n' "$*" >&2; }

_multi_uri_encode() { uri_encode "$1"; }

# Optional migration helper for the state initializer. Assign the result only
# to matching legacy Reality nodes. Never source the old shell cache.
_multi_uri_legacy_public_key() (
    set +x
    local cfg_dir value line
    cfg_dir=$(dirname -- "$1") || return 1
    if [[ -f "$cfg_dir/.reality_pub" && -r "$cfg_dir/.reality_pub" ]]; then
        value=$(<"$cfg_dir/.reality_pub")
        value=${value%$'\r'}
        if [[ "$value" =~ ^[a-zA-Z0-9_-]+$ ]]; then
            printf '%s\n' "$value"
            return
        fi
    fi
    [[ -f "$cfg_dir/.config_cache" && -r "$cfg_dir/.config_cache" ]] || return 1
    while IFS= read -r line || [[ -n "$line" ]]; do
        case "$line" in
            REALITY_PUB=*) value=${line#REALITY_PUB=}; value=${value%$'\r'} ;;
            *) continue ;;
        esac
        [[ "$value" =~ ^[a-zA-Z0-9_-]+$ ]] || return 1
        printf '%s\n' "$value"
        return
    done < "$cfg_dir/.config_cache"
    return 1
)

_multi_uri_records() {
    # NUL framing preserves tabs/newlines in credentials (JSON NUL is rejected).
    # Only project client fields; never project private TLS/Reality keys or outbounds.
    jq -nj --slurpfile cf "$1" --slurpfile st "$2" --arg tag "${3-}" '
        def must($ok): if $ok then . else error("unsupported or invalid URI input") end;
        def str: must(type == "string" and index("\u0000") == null);
        def req: str | must(length > 0);
        def legacy:
            if .type == "shadowsocks" and .tag == "ss-in" then "ss"
            elif .type == "shadowsocks" and .tag == "ss2022-in" then "singbox-ss2022"
            elif .type == "hysteria2" and .tag == "hy2-in" then "hy2"
            elif .type == "tuic" and .tag == "tuic-in" then "tuic"
            elif .type == "vless" and .tag == "vless-in" then "reality"
            elif .type == "anytls" and .tag == "anytls-in" then "anytls"
            else "" end;
        def supported:
            .type as $t | ["shadowsocks","hysteria2","tuic","vless","anytls"] | index($t) != null;
        def row($s):
            . as $i | (.tag | req) as $t | (.type) as $type | legacy as $legacy
            | ($s.nodes[$t] // {} | must(type == "object")) as $n
            | ($n.legacy_name // "" | str) as $old_name
            | (if $old_name != "" then $old_name elif $legacy != "" then $legacy else $t end) as $name
            | (.listen_port | must(type == "number" and . == floor and . >= 1 and . <= 65535) | tostring) as $port
            | [$type, $t, $legacy, ($name + ($s.suffix // "" | str)), $port]
            + (if $type == "shadowsocks" then
                 ($i.method | req) as $method
                 | ($i.users // [] | must(type == "array")) as $users
                 | must(($i.destinations // []) == [])
                 | [$method, (if ($users | length) == 0 then ($i.password | req)
                              elif $method == "2022-blake3-aes-128-gcm" or $method == "2022-blake3-aes-256-gcm"
                              then ($i.password | req) + ":" + ($users[0].password | req)
                              else error("unsupported SS multi-user method") end),
                    "", "", "", "", "", "", ""]
               else
                 must(.tls.enabled == true and ($type != "vless" or .transport == null))
                 | (.tls.reality.enabled == true) as $reality
                 | ($type == "hysteria2" or $type == "tuic") as $quic
                 | must(($reality and $quic) | not)
                 | (.tls.server_name // "" | str) as $sni
                 | ($quic and ($legacy != "" or $old_name != "" or
                       .tls.certificate_path == "/etc/sing-box/certs/fullchain.pem")) as $installer_tls
                 | (if $sni != "" then $sni
                    elif $reality then (.tls.reality.handshake.server // "" | str)
                    elif $installer_tls then "www.bing.com" else "" end) as $server_name
                 | [ (if $type == "vless" or $type == "tuic" then (.users[0].uuid | req) else "" end),
                     (if $type == "vless" then "" else (.users[0].password | req) end),
                     (if $type == "vless" then (.users[0].flow // "" | str)
                      elif $type == "tuic" then (.congestion_control //
                           (if $legacy != "" or $old_name != "" then "bbr" else "cubic" end) | str)
                      elif $type == "hysteria2" then (.obfs.type // "" | str) else "" end),
                     (if $type == "hysteria2" and .obfs.type != null and .obfs.type != ""
                      then (.obfs.password | req) else "" end),
                     $server_name,
                     (if $reality then "reality" else "tls" end),
                     (if $reality then ($n.public_key // "" | str)
                      elif $quic then (.tls.alpn // ["h3"] | must(type == "array") | map(req | @uri) | join(","))
                      else "" end),
                     (if $reality then (.tls.reality.short_id[0] // "" | str) else "" end),
                     (if .tls.insecure == true or (.tls.insecure == null and $installer_tls)
                      then "1" else "" end) ]
               end);
        must(($cf | length) == 1 and ($st | length) == 1)
        | ($st[0] | must(type == "object" and ((.nodes // {}) | type == "object"))) as $s
        | ($cf[0].inbounds | must(type == "array") | map(select(supported and ($tag == "" or .tag == $tag)))) as $in
        | must(($tag == "" or ($in | length) == 1) and (($in | map(.tag) | unique | length) == ($in | length)))
        | ($in | map(row($s))) as $rows
        | if ($rows | length) == 0 then "\u0000"
          else ($s.host // "" | str), "\u0000", ($rows[] | .[] | ., "\u0000") end
    ' 2>/dev/null
}

_multi_uri_render() {
    local cfg_dir="$1" host type tag legacy name port a b c d sni security param sid insecure
    local LC_ALL=C label auth uri query value
    if ! IFS= read -r -d '' host; then
        _multi_uri_err 'invalid configuration/state, unsupported inbound shape, or unknown/ambiguous tag'
        return 1
    fi
    # Resolve the address only if a selected row exists.
    while IFS= read -r -d '' type; do
        for value in tag legacy name port a b c d sni security param sid insecure; do
            IFS= read -r -d '' "$value" || return 1
        done
        if [[ -z "$host" ]]; then
            if ! declare -F get_public_ip >/dev/null; then
                _multi_uri_err 'set state.host or provide get_public_ip'; return 1
            fi
            host=$(get_public_ip 2>/dev/null) || host=YOUR_SERVER_IP
            host=${host:-YOUR_SERVER_IP}
        fi
        case "$host" in
            \[*\]) value=${host:1:${#host}-2} ;;
            *) value=$host ;;
        esac
        if [[ "$value" == *:*:* && "$value" =~ ^[a-zA-Z0-9:.%_-]+$ ]]; then
            host="[$value]"
        elif [[ "$value" == "$host" && "$value" =~ ^[[:alnum:]._-]+$ ]]; then
            host=$value
        else
            _multi_uri_err 'invalid connection host (expected host without port or scheme)'; return 1
        fi
        label=$(_multi_uri_encode "$name") || return 1
        if [[ $security == reality ]]; then
            # Never apply the legacy shared key to a new tag. The initializer
            # should put imported keys in state.nodes[tag].public_key instead.
            if [[ -z "$param" && -n "$legacy" && -f "$cfg_dir/.reality_pub" && -r "$cfg_dir/.reality_pub" ]]; then
                param=$(<"$cfg_dir/.reality_pub")
                param=${param%$'\r'}
            fi
            if ! [[ "$param" =~ ^[a-zA-Z0-9_-]+$ ]]; then
                value=$(_multi_uri_encode "$tag") || return 1
                _multi_uri_err "missing or invalid Reality public key for tag $value"; return 1
            fi
            sni=${sni:-${legacy:+addons.mozilla.org}}
            [[ -n "$sni" ]] || { _multi_uri_err 'missing Reality SNI'; return 1; }
        fi
        sni=$(_multi_uri_encode "$sni") || return 1
        case "$type" in
            shadowsocks)
                auth=$(ss_uri_userinfo "$a" "$b") || return 1
                uri="ss://${auth}@${host}:${port}" ;;
            hysteria2|tuic)
                auth=$(_multi_uri_encode "$b") || return 1
                if [[ $type == hysteria2 ]]; then
                    uri="hy2://${auth}@${host}:${port}/"
                    query="sni=${sni}${param:+&alpn=$param}"
                    if [[ -n "$c" ]]; then
                        c=$(_multi_uri_encode "$c") && d=$(_multi_uri_encode "$d") || return 1
                        query+="&obfs=${c}&obfs-password=${d}"
                    fi
                else
                    a=$(_multi_uri_encode "$a") && c=$(_multi_uri_encode "$c") || return 1
                    uri="tuic://${a}:${auth}@${host}:${port}/"
                    query="congestion_control=${c}${param:+&alpn=$param}&sni=${sni}"
                fi
                # Empty SNI means let the client use the connection host.
                query=${query/#sni=&/}
                query=${query/%&sni=/}
                [[ "$query" != 'sni=' ]] || query=''
                query+="${insecure:+${query:+&}insecure=1}"
                uri+="${query:+?$query}" ;;
            vless|anytls)
                if [[ $type == vless ]]; then
                    a=$(_multi_uri_encode "$a") && c=$(_multi_uri_encode "$c") || return 1
                    uri="vless://${a}@${host}:${port}"
                    query="encryption=none${c:+&flow=$c}&"
                else
                    auth=$(_multi_uri_encode "$b") || return 1
                    uri="anytls://${auth}@${host}:${port}/"
                    query=''
                fi
                query+="security=${security}${sni:+&sni=$sni}"
                if [[ $security == reality ]]; then
                    sid=$(_multi_uri_encode "$sid") || return 1
                    query+="&fp=chrome&pbk=${param}&sid=${sid}"
                else
                    query+="${insecure:+&insecure=1}"
                fi
                uri+="?${query}" ;;
        esac
        printf '%s\n' "${uri}#${label}" || return 1
    done
}

# Print raw client URI lines, in config order (one line per selected inbound).
# No headings or diagnostics on stdout. A failed export prints no partial list.
multi_uri_lines() (
    set +x
    set +a
    set -o pipefail
    if (( $# < 2 || $# > 3 )); then _multi_uri_err 'usage: multi_uri_lines CONFIG STATE [tag]'; return 2; fi
    if ! declare -F uri_encode >/dev/null || ! declare -F ss_uri_userinfo >/dev/null; then
        _multi_uri_err 'uri_encode and ss_uri_userinfo are required'; return 1
    fi
    local cfg_dir links
    cfg_dir=$(dirname -- "$1") || return 1
    links=$(_multi_uri_records "$@" | _multi_uri_render "$cfg_dir") || return 1
    if [[ -n "$links" ]]; then printf '%s\n' "$links"; fi
)

# 整份链接文件原子发布；单个入站直接用 multi_uri_lines。
multi_save_uris() (
    set +x
    if (( $# != 2 )); then _multi_uri_err 'usage: multi_save_uris CONFIG STATE'; return 2; fi
    local cfg_dir dest temp=''
    cfg_dir=$(dirname -- "$1") || return 1
    case "$cfg_dir" in -*) cfg_dir="./$cfg_dir" ;; esac
    dest="$cfg_dir/uris.txt"
    if [[ -d "$dest" || "$dest" -ef "$1" || "$dest" -ef "$2" ]]; then
        _multi_uri_err 'uris.txt is a directory or aliases an input'; return 1
    fi
    umask 077
    trap 'if [[ -n "$temp" ]]; then rm -f -- "$temp"; fi' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    temp=$(mktemp "$cfg_dir/.uris.XXXXXX") || return 1
    chmod 600 "$temp" || return 1
    multi_uri_lines "$1" "$2" > "$temp" || return 1
    atomic_mv "$temp" "$dest" || return 1
    temp=''
    if declare -F info >/dev/null; then info "URI 已保存到: $dest"
    else printf 'URI saved to: %s\n' "$dest"; fi
)

# -----------------------
# 创建管理脚本，不覆盖其他软件的 sb 命令。
is_managed_panel() {
    [ -f "$1" ] && { grep -Fqx -- '# tuwt/singbox-deploy 管理面板' "$1" ||
        grep -Fqx -- ' Sing-box 管理面板 (快速指令sb)' "$1"; }
}

publish_panel_alias() (
    local target="$1" alias="$2" system_alias="$3" temp
    if is_managed_panel "$alias"; then
        if [ -L "$alias" ] && [[ "$alias" -ef "$target" ]]; then return 0; fi
        temp=$(mktemp "$alias.link.XXXXXX") || return 1
        trap 'rm -f -- "$temp"' EXIT
        ln -sf -- "$target" "$temp" && atomic_mv "$temp" "$alias"
    elif [ ! -e "$alias" ] && [ ! -L "$alias" ] && [ ! -e "$system_alias" ] && [ ! -L "$system_alias" ] &&
        ! type -P sb >/dev/null 2>&1; then
        ln -s -- "$target" "$alias"
    else
        return 1
    fi
)

PANEL_PATH=/usr/local/bin/singbox-deploy-sb
publish_management_panel() (
    local SB_PATH="$PANEL_PATH" SB_TEMP
    mkdir -p "${SB_PATH%/*}" || return 1
    if { [ -e "$SB_PATH" ] || [ -L "$SB_PATH" ]; } && ! is_managed_panel "$SB_PATH"; then
        err "管理面板路径已被其他文件占用，未覆盖: $SB_PATH"
        return 1
    fi
    SB_TEMP=$(mktemp "$SB_PATH.new.XXXXXX") || return 1
    trap 'rm -f -- "$SB_TEMP"' EXIT
    write_panel_script > "$SB_TEMP" || return 1
    bash -n "$SB_TEMP" && chmod 755 "$SB_TEMP" && atomic_mv "$SB_TEMP" "$SB_PATH" || return 1
    if publish_panel_alias "$SB_PATH" /usr/local/bin/sb /usr/bin/sb; then
        info "管理面板：sb（或 ${SB_PATH}）"
    else
        warn "现有 sb 命令不受影响；请运行 $SB_PATH"
    fi
)

write_panel_script() {
    printf '%s\n' '#!/usr/bin/env bash' '# tuwt/singbox-deploy 管理面板' 'set +x' || return 1
    declare -f with_config_lock print_service_helpers install_official_package uri_encode ss_uri_userinfo is_managed_panel \
        rand_port rand_pass rand_uuid valid_domain_name require_direct_deployment generate_cert \
        supported_ss_exit_method valid_ss_exit_host ss_utf8_text valid_ss_exit_password decode_ss_percent decode_ss_base64 \
        parse_ss_exit_link prompt_ss_exit_details _gg_json gg_load_legacy gg_assert_managed gg_render gg_prompt_outbound \
        managed_state_path write_empty_state load_managed_state plan_port_free choose_plan_port prompt_inbound_auth append_plan plan_new_inbounds \
        realize_plan assign_binding binding_overview choose_exit choose_inbound add_named_exit \
        _multi_uri_err _multi_uri_encode _multi_uri_legacy_public_key _multi_uri_records _multi_uri_render multi_uri_lines multi_save_uris || return 1
    print_service_helpers || return 1
    cat <<'SB_SCRIPT'
set -euo pipefail

info() { echo -e "\033[1;34m[INFO]\033[0m $*"; }
warn() { echo -e "\033[1;33m[WARN]\033[0m $*"; }
err()  { echo -e "\033[1;31m[ERR]\033[0m $*" >&2; }

CONFIG_PATH="/etc/sing-box/config.json"
SERVICE_NAME="sing-box"

# 检测系统
detect_os() {
    if [ -f /etc/os-release ]; then
        . /etc/os-release
        ID="${ID:-}"
        ID_LIKE="${ID_LIKE:-}"
    else
        ID=""
        ID_LIKE=""
    fi

    if echo "$ID $ID_LIKE" | grep -qi "alpine"; then
        OS="alpine"
    elif echo "$ID $ID_LIKE" | grep -Ei "debian|ubuntu" >/dev/null; then
        OS="debian"
    elif echo "$ID $ID_LIKE" | grep -Ei "centos|rhel|fedora" >/dev/null; then
        OS="redhat"
    else
        OS="unknown"
    fi
}

detect_os

# 服务控制
service_start() { service_ctl start && wait_service_ready; }
service_stop() { service_ctl stop; }
service_restart() { service_ctl restart && wait_service_ready; }
service_status() {
    if [ "$OS" = alpine ]; then service_ctl status; else systemctl status "$SERVICE_NAME" --no-pager; fi
}

# 获取公网IP（优先 IPv4，兼容 IPv6-only，校验格式）
get_public_ip() {
    local ip="" url
    for url in "https://api.ipify.org" "https://api64.ipify.org" "https://ipinfo.io/ip" "https://ifconfig.me" "https://icanhazip.com"; do
        ip=$(curl -fsS --connect-timeout 3 --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]' || true)
        if [ -n "$ip" ] && valid_ip "$ip"; then
            echo "$ip"
            return 0
        fi
    done
    echo "YOUR_SERVER_IP"
}

# 查看URI
action_view_uri() {
    local relay_uri="${CONFIG_PATH%/*}/relay_uri.txt"
    if [ -f "$relay_uri" ] && jq -e 'any(.outbounds[]?; .tag == "relay-out" and .type == "shadowsocks")' "$CONFIG_PATH" >/dev/null; then
        command cat -- "$relay_uri"
        return $?
    fi
    info "正在生成并显示 URI..."
    generate_uris || { err "生成 URI 失败"; return 1; }
    echo ""
    command cat -- "$(dirname "$CONFIG_PATH")/uris.txt"
}

# 查看配置文件路径
action_view_config() {
    echo "$CONFIG_PATH"
}

# 配置、管理元数据和新证书在同一事务中发布（调用方持有配置锁）。
apply_panel_config() (
    umask 077
    local candidate="$1" state="${2:-}" need_cert="${3:-false}" snapshot file was_running=false service_changed=false committed=false
    local state_path
    local -a files=("$CONFIG_PATH")
    state_path=$(managed_state_path) || return 1
    if [ -n "$state" ]; then files+=("$state_path"); fi
    if $need_cert; then files+=("${CONFIG_PATH%/*}/certs/fullchain.pem" "${CONFIG_PATH%/*}/certs/privkey.pem"); fi
    snapshot=$(mktemp -d "${CONFIG_PATH%/*}/.rollback.XXXXXX") || return 1
    trap '
        if [ -f "$snapshot/.applying" ] && ! $committed; then
            warn "新配置未就绪，正在恢复旧配置"
            if ! restore_deployment "$snapshot" "$was_running" "$service_changed" "${files[@]}"; then
                err "回滚未完成；备份位于 $snapshot"
                exit 1
            fi
            info "旧配置和服务状态已恢复"
        fi
        rm -rf -- "$snapshot"
    ' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if service_is_active; then was_running=true; fi
    for file in "${files[@]}"; do
        if [ -d "$file" ] || { [ -e "$file" ] && [ ! -f "$file" ] && [ ! -L "$file" ]; }; then
            err "不能修改此路径: $file"; return 1
        fi
        if [ -e "$file" ] || [ -L "$file" ]; then cp -a -- "$file" "$snapshot/${file##*/}" || return 1; fi
    done
    if $need_cert; then ENABLE_HY2=true ENABLE_TUIC=false generate_cert "$snapshot/.applying" || return 1; fi
    if ! check_candidate "$candidate"; then err '候选配置校验失败，未启动新配置'; return 1; fi
    chmod 600 "$candidate" || return 1
    if [ -n "$state" ]; then chmod 600 "$state" || return 1; fi
    : > "$snapshot/.applying" || return 1
    atomic_mv "$candidate" "$CONFIG_PATH" || return 1
    if [ -n "$state" ]; then atomic_mv "$state" "$state_path" || return 1; fi
    service_changed=true
    service_restart || return 1
    committed=true
)

# 查看链接会重新生成仅管理员可读的文件；不读取出口 URI 或密码。
generate_uris() (
    umask 077
    local state
    state=$(mktemp "${CONFIG_PATH%/*}/.links-state.XXXXXX") || return 1
    trap 'rm -f -- "$state"' EXIT
    load_managed_state "$CONFIG_PATH" "$state" && multi_save_uris "$CONFIG_PATH" "$state"
)

# 修改在工作副本内完成，预览无凭据；整组配置和元数据一起应用。
action_manage_google() (
    require_direct_deployment || return 1
    umask 077
    local work config state choice tag mode outbound old_label new_label answer NEW_EXIT
    work=$(mktemp -d "${CONFIG_PATH%/*}/.manage.XXXXXX") || return 1
    trap 'rm -rf -- "$work"' EXIT
    config="$work/config.json"; state="$work/state.json"
    cp -- "$CONFIG_PATH" "$config" && load_managed_state "$CONFIG_PATH" "$state" || return 1
    binding_overview "$config" "$state" || return 1
    printf '\n'
    printf '%s\n' '1) 新增出口并绑定' '2) 仅新增出口' '3) 修改入站绑定（可连续选择）' \
        '4) 设置默认出口' '5) 删除未被引用的出口' '6) 更新出口连接信息' '0) 返回'
    read -r -p '选项 [0]：' choice || return 1
    case "$choice" in 1|2|3|4|5|6) ;; *) return 0 ;; esac
    gg_assert_managed "$config" "$state" || return 1
    case "$choice" in
        1|2)
            add_named_exit "$config" "$state" || return 1
            if [ "$choice" = 1 ]; then
                tag=$(choose_inbound "$config") || return 1
                old_label=$(jq -r --arg tag "$tag" '.google | (.bindings[$tag] // "off") as $id |
                    if $id == "off" then "不分流" elif $id == "default" then "继承默认（" + .labels[.default] + "）" else .labels[$id] end' "$state") || return 1
                new_label=$(jq -r --arg id "$NEW_EXIT" '.google.labels[$id]' "$state") || return 1
                assign_binding "$state" "$tag" "$NEW_EXIT" || return 1
                printf '新增出口：%s；%q 的分流：%s → %s\n' "$new_label" "$tag" "$old_label" "$new_label"
            fi ;;
        3)
            while tag=$(choose_inbound "$config"); do
                mode=$(choose_exit "$state" true) || continue
                assign_binding "$state" "$tag" "$mode" || return 1
                read -r -p '继续修改其他入站？[y/N] ' answer || return 1
                [[ "$answer" =~ ^[Yy]$ ]] || break
            done ;;
        4)
            outbound=$(choose_exit "$state") || return 1
            jq --arg id "$outbound" '.google.default=$id' "$state" > "$state.next" && atomic_mv "$state.next" "$state" || return 1 ;;
        5)
            outbound=$(choose_exit "$state") || return 1
            if ! jq -e --arg id "$outbound" '.google | all(.bindings[]; . != $id)' "$state" >/dev/null; then
                err '出口仍被入站直接引用，请先改绑或关闭分流'; return 1
            fi
            if jq -e --arg id "$outbound" '.google.default==$id and ((.google.labels | length)>1 or any(.google.bindings[]; .=="default"))' "$state" >/dev/null; then
                err '请先更换默认出口，或关闭所有继承该出口的入站'; return 1
            fi
            jq --arg id "$outbound" 'del(.google.labels[$id]) | if .google.default == $id then .google.default="" else . end' \
                "$state" > "$state.next" && atomic_mv "$state.next" "$state" || return 1
            jq --arg id "$outbound" 'del(.outbounds[]|select(.tag == $id))' "$config" > "$config.next" && atomic_mv "$config.next" "$config" || return 1 ;;
        6)
            outbound=$(choose_exit "$state") || return 1
            gg_prompt_outbound "$outbound" > "$work/exit.json" || return 1
            jq --arg id "$outbound" --slurpfile exit "$work/exit.json" '.outbounds |= map(if .tag==$id then $exit[0] else . end)' \
                "$config" > "$config.next" && atomic_mv "$config.next" "$config" || return 1 ;;
    esac
    gg_render "$config" "$state" > "$work/rendered.json" || return 1
    binding_overview "$work/rendered.json" "$state" || return 1
    info '入站端口、客户端凭据和链接不变'
    read -r -p '应用以上变更？[y/N] ' answer || return 1
    [[ "$answer" =~ ^[Yy]$ ]] || return 0
    apply_panel_config "$work/rendered.json" "$state" || return 1
    info '分流配置已更新，服务已就绪（未验证远端 SS 连通性）'
)

action_manage_inbounds() (
    require_direct_deployment || return 1
    umask 077
    local work config state plan mode choice tag answer type method sni port bound=false needs_cert=false
    mode="${1:-menu}"
    work=$(mktemp -d "${CONFIG_PATH%/*}/.inbounds.XXXXXX") || return 1
    trap 'rm -rf -- "$work"' EXIT
    config="$work/config.json"; state="$work/state.json"; plan="$work/plan.json"
    cp -- "$CONFIG_PATH" "$config" && load_managed_state "$CONFIG_PATH" "$state" && printf '[]\n' > "$plan" || return 1
    if [ "$mode" = menu ]; then
        binding_overview "$config" "$state" || return 1
        printf '\n'
        printf '%s\n' '1) 新增入站' '2) 复制入站（新端口和凭据）' '3) 修改端口' '4) 删除入站' '5) 导出单个入站链接' '0) 返回'
        read -r -p '选项 [0]：' choice || return 1
    else
        choice=1
    fi
    case "$choice" in
        1) plan_new_inbounds "$config" "$plan" || return 1 ;;
        2)
            tag=$(choose_inbound "$config") || return 1
            local params
            params=$(jq -er --arg tag "$tag" '.inbounds[] | select(.tag==$tag) | [.type, (.method // "2022-blake3-aes-128-gcm"), (.tls.server_name // "addons.mozilla.org")] | @tsv' "$config") || return 1
            IFS=$'\t' read -r type method sni <<< "$params" || return 1
            if ! jq -e --arg tag "$tag" '
                [.inbounds[] | select(.tag==$tag)] | length == 1 and (.[0] |
                  if .type=="shadowsocks" then ((.users // []) == [] and (.destinations // []) == [])
                  elif .type=="vless" or .type=="anytls" then .tls.reality.enabled==true and (.users|length)==1
                  elif .type=="hysteria2" or .type=="tuic" then .tls.enabled==true and (.users|length)==1
                  else false end)
            ' "$config" >/dev/null; then err '暂不支持复制此入站形态（需要单用户和受支持的协议配置）'; return 1; fi
            if [ "$type" = shadowsocks ] && ! supported_ss_exit_method "$method"; then err '暂不支持复制该 SS 加密方式'; return 1; fi
            append_plan "$config" "$plan" "$type" false "$method" "$sni" || return 1
            jq --arg tag "$tag" '.[0].copy_from=$tag' "$plan" > "$plan.next" && atomic_mv "$plan.next" "$plan" || return 1 ;;
        3)
            tag=$(choose_inbound "$config") || return 1
            local old_port
            old_port=$(jq -er --arg tag "$tag" 'first(.inbounds[]|select(.tag==$tag))|.listen_port' "$config") || return 1
            read -r -p "新端口（当前 ${old_port}）[回车取消]：" port || return 1
            if [ -z "$port" ] || [ "$port" = "$old_port" ]; then return 0; fi
            valid_port "$port" || { err '端口必须在 1–65535 之间'; return 1; }
            printf '入站 %q 的端口：%s → %s\n' "$tag" "$old_port" "$port"
            jq --arg tag "$tag" --argjson port "$port" '
                if ([.inbounds[] | select(.tag==$tag)]|length) != 1 then error("duplicate inbound tag")
                else (.inbounds[] | select(.tag==$tag)).listen_port=$port end
            ' "$config" > "$config.next" && atomic_mv "$config.next" "$config" || return 1 ;;
        4)
            tag=$(choose_inbound "$config") || return 1
            if jq -e --arg tag "$tag" 'any(.inbounds[] | select(.tag==$tag); .listen_port == null) or (.inbounds|length)<2' "$config" >/dev/null; then
                err '不可删除非监听入站或最后一个入站'; return 1
            fi
            if jq -e --arg tag "$tag" '.google.bindings | has($tag)' "$state" >/dev/null; then
                gg_assert_managed "$config" "$state" || return 1
                assign_binding "$state" "$tag" off || return 1
                bound=true
            elif jq -e --arg tag "$tag" 'del(.inbounds) | any(.. | strings; . == $tag)' "$config" >/dev/null; then
                err '入站被现有配置引用，请先处理相关规则'; return 1
            fi
            jq --arg tag "$tag" 'del(.nodes[$tag])' "$state" > "$state.next" && atomic_mv "$state.next" "$state" || return 1
            jq --arg tag "$tag" 'del(.inbounds[]|select(.tag==$tag))' "$config" > "$config.next" && atomic_mv "$config.next" "$config" || return 1
            printf '将删除入站：%q\n' "$tag" ;;
        5)
            tag=$(choose_inbound "$config") || return 1
            multi_uri_lines "$config" "$state" "$tag"
            return $? ;;
        *) return 0 ;;
    esac
    if [[ "$choice" = 1 || "$choice" = 2 ]]; then
        if jq -e '.google.default != ""' "$state" >/dev/null; then
            read -r -p '新增入站使用默认分流出口？[Y/n] ' answer || return 1
            if [[ ! "$answer" =~ ^[Nn]$ ]]; then
                gg_assert_managed "$config" "$state" || return 1
                jq --slurpfile p "$plan" '.google.bindings += ($p[0] | map({key:.tag,value:"default"}) | from_entries)' \
                    "$state" > "$state.next" && atomic_mv "$state.next" "$state" || return 1
                bound=true
            fi
        fi
        jq -r '.[] | "  新增 \(.tag) (\(.type)) 端口 \(.port)"' "$plan" || return 1
        if $bound; then info '新增入站继承默认分流出口'; else info '新增入站不添加 Google / Gemini 分流绑定'; fi
        if jq -e 'any(.[]; (.copy_from == null) and (.type == "hysteria2" or .type == "tuic"))' "$plan" >/dev/null; then needs_cert=true; fi
    fi
    read -r -p '应用以上变更？[y/N] ' answer || return 1
    [[ "$answer" =~ ^[Yy]$ ]] || return 0
    realize_plan "$config" "$state" "$plan" || return 1
    if $bound; then gg_render "$config" "$state" > "$config.next" && atomic_mv "$config.next" "$config" || return 1; fi
    apply_panel_config "$config" "$state" "$needs_cert" || return 1
    info '入站配置已更新，未修改其他入站的端口和凭据'
    generate_uris || warn '客户端链接文件未更新，请使用面板重新导出'
)

action_edit_config() (
    local candidate chosen_editor
    local -a editor
    if [ ! -f "$CONFIG_PATH" ]; then
        err "配置文件不存在: $CONFIG_PATH"
        return 1
    fi
    chosen_editor=${VISUAL:-${EDITOR:-}}
    if [ -z "$chosen_editor" ]; then
        if command -v nano >/dev/null 2>&1; then chosen_editor=nano; else chosen_editor=vi; fi
    fi
    read -r -a editor <<< "$chosen_editor" || return 1
    if [ "${#editor[@]}" -eq 0 ]; then err "未配置可用的编辑器"; return 1; fi
    candidate=$(mktemp "${CONFIG_PATH}.edit.XXXXXX") || return 1
    trap 'rm -f -- "$candidate"' EXIT
    cp -- "$CONFIG_PATH" "$candidate" || return 1
    if ! "${editor[@]}" "$candidate"; then err "编辑未完成，未修改配置"; return 1; fi
    if cmp -s -- "$candidate" "$CONFIG_PATH"; then info "配置未变更"; return 0; fi
    apply_panel_config "$candidate" || return 1
    info "配置已更新，入站已就绪"
    generate_uris || warn "生成 URI 失败"
)

# 比较正在运行的可执行文件，而不是再次读取 PATH，避免服务单元仍指向旧二进制。
service_uses_executable() {
    local executable="$1" proc="${2:-/proc}" pid entry parent
    pid=$(service_pid) && [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
    if [[ "$proc/$pid/exe" -ef "$executable" ]]; then return 0; fi
    if [ "$OS" != alpine ]; then return 1; fi
    # 只读取执行目标二进制的进程；某个进程已退出时跳过它，不中断其余检查。
    for entry in "$proc"/[0-9]*; do
        [[ "$entry/exe" -ef "$executable" ]] || continue
        parent=$(awk '/^PPid:/ {print $2; exit}' "$entry/status" 2>/dev/null) || continue
        if [ "$parent" = "$pid" ] && [[ "$entry/exe" -ef "$executable" ]]; then return 0; fi
    done
    return 1
}

update_package_identity() {
    local query='%{NAME} %{EPOCH} %{VERSION} %{RELEASE} %{ARCH}' status
    case "$OS" in
        alpine) alpine_installed_version ;;
        debian)
            if [ -n "${1:-}" ]; then
                dpkg-deb --showformat='${Package} ${Version} ${Architecture}' --show "$1"
            else
                status=$(dpkg-query -W -f='${Package} ${Version} ${Architecture} ${db:Status-Status}' sing-box) || return 1
                [[ "$status" == *' installed' ]] && printf '%s' "${status% installed}"
            fi ;;
        redhat)
            if [ -n "${1:-}" ]; then rpm -qp --qf "$query" "$1"; else rpm -q --qf "$query" sing-box; fi ;;
        *) return 1 ;;
    esac
}

prepare_update_package() {
    local snapshot="$1" version="$2" identity="$3" file archive
    if [ "$OS" = alpine ]; then
        archive="${CONFIG_PATH%/*}/.apk-archive/sing-box-$identity.apk"
        if [ -f "$archive" ]; then
            file="$snapshot/${archive##*/}"
            if cp -- "$archive" "$file" && apk verify "$file" >&2; then
                printf '%s\n' "$file"
                return 0
            fi
            rm -f -- "$file" || return 1
        fi
        fetch_alpine_package "$snapshot" "$identity"
    else
        file=$(fetch_official_package "$snapshot" "v$version") || return 1
        if [ "$(update_package_identity "$file")" != "$identity" ]; then
            err "下载的原版软件包与当前安装记录不符"
            return 1
        fi
        printf '%s\n' "$file"
    fi
}

restore_update_package() {
    local package="$1" restored
    case "$OS" in
        alpine) apk add --no-cache --repository=https://dl-cdn.alpinelinux.org/alpine/edge/community "$package" || return 1 ;;
        debian) DEBIAN_FRONTEND=noninteractive dpkg --force-confdef --force-confold -i "$package" || return 1 ;;
        redhat) rpm -U --oldpackage --replacepkgs --nosignature "$package" || return 1 ;;
        *) return 1 ;;
    esac
    restored=$(update_package_identity) && [ "$restored" = "$2" ] && verify_sing_box_version "$3"
}

# 更新前准备原版软件包；安装、校验或启动失败时恢复包、配置和原服务状态。
action_update() (
    local version expected executable old_version old_identity old_package
    local config_dir snapshot file unit_path was_running=false committed=false
    local -a files
    case "$OS" in
        alpine) unit_path=/etc/init.d/sing-box ;;
        debian|redhat) unit_path=/etc/systemd/system/sing-box.service ;;
        *) err "不支持在此系统更新 sing-box"; return 1 ;;
    esac
    if ! check_candidate "$CONFIG_PATH"; then err "当前配置校验失败，未执行更新"; return 1; fi
    old_version=$(sing-box version) || return 1
    old_version=${old_version%%$'\n'*}
    if ! [[ "$old_version" =~ ^sing-box[[:blank:]]version[[:blank:]]v?([0-9][A-Za-z0-9._+~-]*)$ ]]; then
        err "无法识别当前版本，未执行更新"
        return 1
    fi
    old_version=${BASH_REMATCH[1]}
    if ! old_identity=$(update_package_identity) || [ -z "$old_identity" ]; then
        err "未找到系统包管理记录，无法回退，未执行更新"
        return 1
    fi
    if [ "$OS" = alpine ] && [ "$old_version" != "${old_identity%-r*}" ]; then
        err "当前命令版本和已安装的 Alpine 包不符，未执行更新"
        return 1
    fi
    if service_is_active; then was_running=true; fi
    config_dir=$(dirname "$CONFIG_PATH") || return 1
    snapshot=$(mktemp -d "$config_dir/.upgrade.XXXXXX") || return 1
    files=("$CONFIG_PATH" "$unit_path")
    # apk add 安装本地备份会写入包哈希约束，回滚时恢复原 world 文件。
    if [ "$OS" = alpine ]; then files+=(/etc/apk/world); fi
    trap '
        if ! $committed && [ -f "$snapshot/.package-started" ]; then
            warn "更新失败，正在回退软件包、配置和服务"
            if restore_update_package "$old_package" "$old_identity" "$old_version" &&
               restore_deployment "$snapshot" "$was_running" true "${files[@]}"; then
                info "已恢复原版本和服务状态"
            else
                err "更新回滚未完成，备份已保留: $snapshot"
                exit 1
            fi
        fi
        rm -rf -- "$snapshot"
    ' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if ! old_package=$(prepare_update_package "$snapshot" "$old_version" "$old_identity"); then
        err "无法准备原版本的软件包，未执行更新"
        return 1
    fi
    for file in "${files[@]}"; do
        if [ -d "$file" ] || { [ -e "$file" ] && [ ! -f "$file" ] && [ ! -L "$file" ]; }; then
            err "无法备份此路径，未执行更新: $file"
            return 1
        fi
        if [ -e "$file" ] || [ -L "$file" ]; then
            cp -a -- "$file" "$snapshot/${file##*/}" || return 1
        fi
    done
    info "开始更新 sing-box..."
    case "$OS" in
        alpine)
            : > "$snapshot/.package-started" || return 1
            if ! apk fix --no-cache --upgrade --repository=https://dl-cdn.alpinelinux.org/alpine/edge/community sing-box; then
                err "更新 sing-box 失败"
                return 1
            fi
            expected=$(alpine_installed_version) || { err "无法确认 Alpine 软件包版本"; return 1; }
            verify_sing_box_version "${expected%-r*}" || return 1 ;;
        debian|redhat)
            install_official_package "$snapshot/.package-started" || { err "sing-box 更新未通过校验，请检查上方错误"; return 1; } ;;
    esac
    hash -r
    executable=$(type -P sing-box) || { err "更新后找不到 sing-box 可执行文件"; return 1; }
    version=$(sing-box version) || { err "更新后无法读取 sing-box 版本"; return 1; }
    if ! check_candidate "$CONFIG_PATH"; then err "新版本不接受现有配置"; return 1; fi
    if $was_running; then
        if ! service_restart; then err "更新后的服务未就绪，请查看日志"; return 1; fi
        if ! service_uses_executable "$executable"; then
            err "服务未使用更新后的 sing-box，请检查服务定义中的可执行文件路径"
            return 1
        fi
    elif service_is_active && ! service_stop; then
        err "更新后无法恢复服务原先的停止状态"
        return 1
    fi
    committed=true
    if [ "$OS" = alpine ]; then remember_alpine_package || warn "未能保存 Alpine 软件包供将来回退"; fi
    info "更新完成: ${version%%$'\n'*}"
    if $was_running; then info "服务已重启，入站已就绪"; fi
)

# 卸载
action_uninstall() {
    local confirm unit_path
    read -r -p "确认卸载 sing-box 并删除配置?(y/N): " confirm || return 1
    if ! [[ "$confirm" =~ ^[Yy]$ ]]; then info "已取消"; return 1; fi

    info "正在卸载..."
    if service_is_active && ! service_stop; then err "停止服务失败，未删除配置"; return 1; fi
    case "$OS" in
        alpine)
            unit_path=/etc/init.d/sing-box
            if rc-update show default | grep -Eq '^[[:space:]]*sing-box[[:space:]]'; then
                rc-update del "$SERVICE_NAME" default || return 1
            fi
            if apk info -e sing-box >/dev/null 2>&1; then
                apk del sing-box || { err "软件包卸载失败，保留配置"; return 1; }
            fi ;;
        debian|redhat)
            unit_path=/etc/systemd/system/sing-box.service
            if systemctl is-enabled --quiet "$SERVICE_NAME"; then service_ctl disable || return 1; fi
            if [ "$OS" = debian ]; then
                if dpkg-query -W sing-box >/dev/null 2>&1; then
                    DEBIAN_FRONTEND=noninteractive apt-get purge -y sing-box || { err "软件包卸载失败，保留配置"; return 1; }
                fi
            elif rpm -q sing-box >/dev/null 2>&1; then
                local manager=yum
                if command -v dnf >/dev/null 2>&1; then manager=dnf; fi
                "$manager" remove -y sing-box || { err "软件包卸载失败，保留配置"; return 1; }
            fi ;;
        *) err "不支持在此系统卸载 sing-box"; return 1 ;;
    esac
    rm -f -- "$unit_path" || return 1
    if [ "$OS" != alpine ]; then systemctl daemon-reload || return 1; fi
    if is_managed_panel /usr/local/bin/sb; then
        if [ "$(readlink /usr/bin/sb 2>/dev/null || true)" = /usr/local/bin/sb ]; then rm -f -- /usr/bin/sb || return 1; fi
        rm -f -- /usr/local/bin/sb || return 1
    fi
    if is_managed_panel /usr/local/bin/singbox-deploy-sb; then rm -f -- /usr/local/bin/singbox-deploy-sb || return 1; fi
    rm -rf -- /etc/sing-box || return 1
    rm -f -- /var/log/sing-box.log /var/log/sing-box.err /root/node_names.txt || return 1
    if command -v sing-box >/dev/null 2>&1; then warn "独立安装的 sing-box 二进制未删除：$(command -v sing-box)"; fi
    info "卸载完成"
}

# 补装落地机 SS：先校验候选配置，只有端口实际就绪才继续生成线路机脚本。
add_landing_ss() (
    local answer port password candidate
    read -r -p "未启用 SS，现在为线路机补装 SS 入站？[y/N] " answer || return 1
    if ! [[ "$answer" =~ ^[Yy]$ ]]; then info "已取消"; return 1; fi
    read -r -p "请输入 SS 端口(留空则随机 10000-60000): " port || return 1
    port=${port:-$(rand_port)}
    if ! valid_port "$port"; then err "端口必须是 1–65535 之间的整数"; return 1; fi
    password=$(rand_pass) || return 1
    candidate=$(mktemp "${CONFIG_PATH}.ss.XXXXXX") || return 1
    trap 'rm -f -- "$candidate"' EXIT
    jq --argjson port "$port" --rawfile password /dev/stdin '
        .inbounds += [{type:"shadowsocks", listen:"::", listen_port:$port, method:"2022-blake3-aes-128-gcm",
                       password:($password | rtrimstr("\n")), tag:"ss-in"}]
    ' "$CONFIG_PATH" > "$candidate" <<< "$password" || return 1
    apply_panel_config "$candidate" || return 1
    info "落地机 SS 入站已就绪，端口: $port"
)

# 生成带凭据的私有脚本，不在终端打印内容。
action_generate_relay() (
    local host relay_script complete=false tag SS_METHOD SS_PORT SS_PSK REALITY_SNI metadata
    require_direct_deployment || return 1
    if ! jq -e 'any(.inbounds[]?; .type == "shadowsocks")' "$CONFIG_PATH" >/dev/null; then add_landing_ss || return 1; fi
    tag=$(choose_inbound "$CONFIG_PATH" shadowsocks) || return 1
    metadata=$(jq -ec --arg tag "$tag" '
      first(.inbounds[]|select(.tag==$tag and .type=="shadowsocks")) |
      if ((.users // []) != [] or (.destinations // []) != []) then error("请选择独立密码的 Shadowsocks 入站")
      else [.listen_port,.method,.password] end' "$CONFIG_PATH") || return 1
    SS_PORT=$(jq -r '.[0]' <<< "$metadata") || return 1
    SS_METHOD=$(jq -r '.[1]' <<< "$metadata") || return 1
    SS_PSK=$(jq -r '.[2]' <<< "$metadata") || return 1
    REALITY_SNI=$(jq -r 'first(.inbounds[]|select(.tls.reality.enabled==true)|.tls.server_name) // "addons.mozilla.org"' "$CONFIG_PATH") || return 1
    local view_state
    view_state=$(mktemp "${CONFIG_PATH%/*}/.relay-state.XXXXXX") || return 1
    trap 'rm -f -- "$view_state"' EXIT
    load_managed_state "$CONFIG_PATH" "$view_state" || return 1
    host=$(jq -r '.host' "$view_state") || return 1
    rm -f -- "$view_state" || return 1
    trap - EXIT
    if [ -z "$host" ]; then host=$(get_public_ip) || return 1; fi
    case "$host" in \[*\]) host=${host:1:${#host}-2} ;; esac
    if [ "$host" = YOUR_SERVER_IP ] || ! [[ "$host" =~ ^[[:alnum:].:_%-]+$ ]] || ! valid_port "$SS_PORT" \
        || [ -z "$SS_PSK" ] || [ -z "$SS_METHOD" ]; then
        err "落地机的地址、端口、加密方式或密码缺失，请检查配置"
        return 1
    fi

    umask 077
    relay_script=$(mktemp "$(dirname "$CONFIG_PATH")/relay-install.XXXXXX") || return 1
    trap 'if ! $complete; then rm -f -- "$relay_script"; fi' EXIT
    {
        printf '%s\n' '#!/usr/bin/env bash'
        printf 'LANDING_HOST=%q\nLANDING_PORT=%q\nLANDING_METHOD=%q\nLANDING_PASSWORD=%q\nRELAY_SNI=%q\n' \
            "$host" "$SS_PORT" "$SS_METHOD" "$SS_PSK" "${REALITY_SNI:-addons.mozilla.org}"
        declare -f with_config_lock install_official_package
        print_service_helpers
        cat <<'RELAY_EOF'
set -euo pipefail

info() { echo -e "\033[1;34m[INFO]\033[0m $*"; }
warn() { echo -e "\033[1;33m[WARN]\033[0m $*"; }
err()  { echo -e "\033[1;31m[ERR]\033[0m $*" >&2; }

if [ "$(id -u)" != 0 ]; then err "必须以 root 运行"; exit 1; fi

. /etc/os-release 2>/dev/null || true
case " ${ID:-} ${ID_LIKE:-} " in
    *alpine*) OS=alpine ;;
    *debian*|*ubuntu*) OS=debian ;;
    *centos*|*rhel*|*fedora*) OS=redhat ;;
    *) err "不支持的系统"; exit 1 ;;
esac
CONFIG_PATH=/etc/sing-box/config.json
SERVICE_NAME=sing-box
if [ "$OS" = alpine ]; then SERVICE_PATH=/etc/init.d/sing-box; else SERVICE_PATH=/etc/systemd/system/sing-box.service; fi

# 先检查目标机角色：不覆盖任何非线路机配置。
check_relay_target() {
    if [ -e "$CONFIG_PATH" ] || [ -L "$CONFIG_PATH" ]; then
        if ! jq -e 'any(.outbounds[]?; .tag == "relay-out" and .type == "shadowsocks")' "$CONFIG_PATH" >/dev/null; then
            err "目标机已有非线路机配置，未覆盖"
            return 1
        fi
    fi
}

build_relay_config() {
    jq -n --arg host "$LANDING_HOST" --argjson landing_port "$LANDING_PORT" --arg method "$LANDING_METHOD" \
        --rawfile credentials /dev/stdin --argjson listen_port "$1" --arg sni "$RELAY_SNI" --arg short_id "$4" '
        ($credentials | rtrimstr("\n") | split("\n")) as $secret
        | {log:{level:"info",timestamp:true}, dns:{servers:[{type:"local",tag:"system-dns"}],final:"system-dns"},
           inbounds:[{type:"vless",tag:"vless-in",listen:"::",listen_port:$listen_port,
             users:[{uuid:$secret[0],flow:"xtls-rprx-vision"}],
             tls:{enabled:true,server_name:$sni,reality:{enabled:true,handshake:{server:$sni,server_port:443},
                   private_key:$secret[1],short_id:[$short_id]}}}],
           outbounds:[{type:"shadowsocks",tag:"relay-out",server:$host,server_port:$landing_port,
                       method:$method,password:($secret[2:] | join("\n"))}],
           route:{default_domain_resolver:"system-dns",final:"relay-out",
                  rules:[{inbound:"vless-in",action:"route",outbound:"relay-out"}]}}
    ' <<< "$2"$'\n'"$3"$'\n'"$LANDING_PASSWORD"
}

deploy_relay() (
    local port uuid keys private_key public_key short_id host file snapshot candidate temp_uri uri_file
    local was_running=false service_changed=false applying=false committed=false answer
    check_relay_target || return 1
    if [ -f "$CONFIG_PATH" ]; then
        read -r -p "检测到已有线路机配置，是否替换并重新生成客户端链接？[y/N] " answer || return 1
        if ! [[ "$answer" =~ ^[Yy]$ ]]; then info "已取消"; return 0; fi
    fi
    read -r -p "请输入线路机监听端口(留空随机 20000-65000): " port || return 1
    port=${port:-$(shuf -i 20000-65000 -n 1 2>/dev/null || echo 20443)}
    if ! valid_port "$port"; then err "端口必须是 1–65535 之间的整数"; return 1; fi

    mkdir -p "$(dirname "$CONFIG_PATH")" || return 1
    uri_file="$(dirname "$CONFIG_PATH")/relay_uri.txt"
    local -a files=("$CONFIG_PATH" "$SERVICE_PATH" "$uri_file")
    snapshot=$(mktemp -d "$(dirname "$CONFIG_PATH")/.relay-deploy.XXXXXX") || return 1
    trap '
        if [ -f "$snapshot/.package-started" ]; then
            applying=true
            service_changed=true
        fi
        if $applying && ! $committed; then
            warn "线路机部署失败，正在恢复原配置和服务"
            if ! restore_deployment "$snapshot" "$was_running" "$service_changed" "${files[@]}"; then
                err "回滚未完成，请检查备份目录: $snapshot"
                exit 1
            fi
            info "原部署状态已恢复"
        fi
        rm -rf -- "$snapshot"
    ' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if service_is_active; then was_running=true; fi
    for file in "${files[@]}"; do
        if [ -e "$file" ] || [ -L "$file" ]; then cp -a -- "$file" "$snapshot/${file##*/}" || return 1; fi
    done

    if ! command -v sing-box >/dev/null 2>&1; then
        if [ "$OS" = alpine ]; then
            : > "$snapshot/.package-started" || return 1
            apk add --no-cache --repository=https://dl-cdn.alpinelinux.org/alpine/edge/community sing-box || return 1
        else
            install_official_package "$snapshot/.package-started" || return 1
        fi
    fi
    uuid=$(sing-box generate uuid) || return 1
    keys=$(sing-box generate reality-keypair) || return 1
    private_key=$(awk '/PrivateKey/ {print $NF}' <<< "$keys") || return 1
    public_key=$(awk '/PublicKey/ {print $NF}' <<< "$keys") || return 1
    short_id=$(sing-box generate rand 8 --hex) || return 1
    if [ -z "$uuid" ] || [ -z "$private_key" ] || [ -z "$public_key" ] || [ -z "$short_id" ]; then
        err "线路机密钥生成失败"
        return 1
    fi

    candidate=$(mktemp "$snapshot/candidate.XXXXXX") || return 1
    temp_uri=$(mktemp "$snapshot/uri.XXXXXX") || return 1
    chmod 600 "$candidate" "$temp_uri" || return 1
    if ! build_relay_config "$port" "$uuid" "$private_key" "$short_id" > "$candidate" || ! check_candidate "$candidate"; then
        err "线路机配置校验失败"
        return 1
    fi
    host=''
    for url in "https://api.ipify.org" "https://api64.ipify.org" "https://ipinfo.io/ip" "https://ifconfig.me" "https://icanhazip.com"; do
        host=$(curl -fsS --connect-timeout 3 --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]' || true)
        if [ -n "$host" ] && valid_ip "$host"; then break; fi
        host=''
    done
    if [ -z "$host" ]; then
        host=YOUR_RELAY_IP
        warn "无法获取线路机公网地址，使用链接前请手动替换 $host"
    elif [[ "$host" == *:* ]]; then
        host="[$host]"
    fi
    printf 'vless://%s@%s:%s?encryption=none&flow=xtls-rprx-vision&security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s#relay\n' \
        "$uuid" "$host" "$port" "$RELAY_SNI" "$public_key" "$short_id" > "$temp_uri" || return 1

    applying=true
    atomic_mv "$candidate" "$CONFIG_PATH" || return 1
    atomic_mv "$temp_uri" "$uri_file" || return 1
    service_changed=true
    setup_service || return 1
    committed=true
    if [ "$OS" = alpine ]; then remember_alpine_package || warn "未能保存 Alpine 软件包供将来回退"; fi
    info "线路机入站已就绪，客户端链接保存在 ${uri_file}（仅所有者可读写）"
)

info "安装线路机依赖..."
case "$OS" in
    alpine) apk update && apk add --no-cache curl jq bash ca-certificates openrc flock iproute2-ss ;;
    debian) DEBIAN_FRONTEND=noninteractive apt-get update -y && DEBIAN_FRONTEND=noninteractive apt-get install -y curl jq bash ca-certificates util-linux iproute2 ;;
    redhat) yum install -y curl jq bash ca-certificates util-linux iproute ;;
esac || { err "安装线路机依赖失败"; exit 1; }
with_config_lock deploy_relay
RELAY_EOF
    } > "$relay_script" || return 1
    if ! chmod 600 "$relay_script" || ! bash -n "$relay_script"; then
        err "线路机脚本生成失败"
        return 1
    fi
    complete=true
    info "线路机脚本已生成: ${relay_script}（含凭据，请通过安全途径传输）"
    info "上传后在线路机用 root 执行: bash <上传后的脚本路径>"
)

# 固定菜单编号，避免同协议多实例时选项来回变化。
if [ "$(id -u)" != 0 ]; then err '请用 root 权限运行 sb'; exit 1; fi
if [ "${1:-}" = --add-inbounds ]; then
    require_direct_deployment || exit 1
    with_config_lock action_manage_inbounds add
    exit $?
fi
while :; do
    printf '\n'
    printf '%s\n' '=== Sing-box 管理面板 ===' '1) 查看客户端链接' '2) 入站管理' '3) Google / Gemini 分流' \
        '4) 启动服务' '5) 停止服务' '6) 重启服务' '7) 查看状态' '8) 更新 sing-box' \
        '9) 生成线路机脚本' '10) 查看配置路径' '11) 手工编辑配置' '12) 卸载' '0) 退出'
    read -r -p '选项 [0]：' opt || break
    case "$opt" in
        1) with_config_lock action_view_uri || true ;;
        2) if require_direct_deployment; then with_config_lock action_manage_inbounds || true; fi ;;
        3) with_config_lock action_manage_google || true ;;
        4) if with_config_lock service_start; then info '已启动'; fi ;;
        5) if with_config_lock service_stop; then info '已停止'; fi ;;
        6) if with_config_lock service_restart; then info '已重启'; fi ;;
        7) service_status || true ;;
        8) with_config_lock action_update || true ;;
        9) with_config_lock action_generate_relay || true ;;
        10) action_view_config ;;
        11) with_config_lock action_edit_config || true ;;
        12) if with_config_lock action_uninstall; then break; fi ;;
        0|'') break ;;
        *) warn '无效选项' ;;
    esac
done
SB_SCRIPT
}

run_installer "$@"
