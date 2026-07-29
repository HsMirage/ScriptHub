#!/usr/bin/env bash
# Server Service Manager — AI 工具安装管理脚本
# 统一管理 Docker Compose 服务和少量独立应用（可移植，支持任意服务器）
#
#   交互式菜单:  bash ai-tools-manager.sh
#   命令行模式:  bash ai-tools-manager.sh --help
#
# 兼容 bash 3.2 及以上，避免使用关联数组等高版本特性。

set -euo pipefail

SCRIPT_VERSION="2.0.0"
SCRIPT_NAME="$(basename "${BASH_SOURCE[0]:-ai-tools-manager.sh}")"

if [ -z "${BASH_VERSION:-}" ]; then
  echo "请使用 bash 运行本脚本，例如: bash $0" >&2
  exit 1
fi

# ===== Colors =====
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-dumb}" != "dumb" ]; then
  RED=$'\033[0;31m'
  GREEN=$'\033[0;32m'
  YELLOW=$'\033[1;33m'
  BLUE=$'\033[0;34m'
  CYAN=$'\033[0;36m'
  DIM=$'\033[2m'
  BOLD=$'\033[1m'
  NC=$'\033[0m'
else
  RED=''; GREEN=''; YELLOW=''; BLUE=''; CYAN=''; DIM=''; BOLD=''; NC=''
fi

# 提示信息走 stdout，警告和错误走 stderr，便于在命令行模式下分离输出。
print_info()    { printf '%s[INFO]%s %s\n' "$BLUE" "$NC" "$1"; }
print_success() { printf '%s[ OK ]%s %s\n' "$GREEN" "$NC" "$1"; }
print_warning() { printf '%s[WARN]%s %s\n' "$YELLOW" "$NC" "$1" >&2; }
print_error()   { printf '%s[ERR ]%s %s\n' "$RED" "$NC" "$1" >&2; }
print_header()  { printf '\n%s%s%s%s\n' "$CYAN" "$BOLD" "$1" "$NC"; }

# ===== Interrupt Handling =====
# 说明: 这里不设置 ERR 陷阱。`if x=$(fn)` 这类写法中，fn 返回非 0 会在命令替换
# 子 shell 里触发 ERR，导致正常流程也打印"异常终止"，误导性比静默退出更强。
# 脚本各步骤都会主动 print_error，无需依赖陷阱兜底。
_on_interrupt() {
  printf '\n'
  print_info "已中断操作，退出。"
  exit 130
}

# 备份期间被中断时，先把为保证一致性而停掉的服务拉起来再退出。
_BACKUP_RESUME_DIR=""
_backup_interrupt() {
  printf '\n'
  if [ -n "$_BACKUP_RESUME_DIR" ]; then
    print_warning "备份被中断，正在恢复服务: $_BACKUP_RESUME_DIR"
    compose_in "$_BACKUP_RESUME_DIR" start >/dev/null 2>&1 || \
      print_error "自动恢复失败，请手动执行: (cd $_BACKUP_RESUME_DIR && ${COMPOSE_CMD:-docker compose} start)"
    _BACKUP_RESUME_DIR=""
  fi
  print_info "已中断操作，退出。"
  exit 130
}

trap '_on_interrupt' INT TERM

# ===== Runtime Flags =====
ASSUME_YES="false"   # --yes：所有普通确认按"是"处理
FORCE="false"        # --force：允许在非交互模式下执行删除数据等危险操作
TTY_AVAILABLE="false"
if { true >/dev/tty; } 2>/dev/null; then
  TTY_AVAILABLE="true"
fi

# ===== Interaction Helpers =====

# 普通确认。default 为 Y 时回车代表同意。
confirm() {
  local prompt="$1" default="${2:-Y}" reply="" hint="[y/N]"
  [ "$default" = "Y" ] && hint="[Y/n]"

  if [ "$ASSUME_YES" = "true" ]; then
    printf '  %s %s y（--yes 自动确认）\n' "$prompt" "$hint"
    return 0
  fi

  if [ "$TTY_AVAILABLE" != "true" ]; then
    printf '  %s %s %s（无交互终端，使用默认值）\n' "$prompt" "$hint" "$default"
    if [ "$default" = "Y" ]; then return 0; else return 1; fi
  fi

  read -r -p "  ${prompt} ${hint}: " reply < /dev/tty || reply=""
  reply="${reply:-$default}"
  case "$reply" in
    [Yy]|[Yy][Ee][Ss]) return 0 ;;
    *)                 return 1 ;;
  esac
}

# 危险确认（删除数据等）。非交互模式必须显式 --force，避免 --yes 误删数据。
confirm_danger() {
  local prompt="$1" reply=""

  if [ "$TTY_AVAILABLE" != "true" ]; then
    if [ "$FORCE" = "true" ]; then
      printf '  %s [y/N] y（--force 强制执行）\n' "$prompt"
      return 0
    fi
    print_warning "非交互模式下已跳过危险操作: ${prompt}（如确需执行请加 --force）"
    return 1
  fi

  read -r -p "  ${prompt} [y/N]: " reply < /dev/tty || reply=""
  case "$reply" in
    [Yy]|[Yy][Ee][Ss]) return 0 ;;
    *)                 return 1 ;;
  esac
}

# 读取一行输入；无交互终端时返回默认值。
# 读到 EOF（Ctrl-D）时返回非 0，调用方必须据此退出，否则"值为空就重试"的循环会空转。
prompt_line() {
  local prompt="$1" default="${2:-}" reply=""
  if [ "$TTY_AVAILABLE" != "true" ]; then
    printf '%s' "$default"
    return 0
  fi
  if ! read -r -p "  ${prompt}" reply < /dev/tty; then
    printf '%s' "$default"
    return 1
  fi
  printf '%s' "${reply:-$default}"
  return 0
}

# 读取一行密码；语义同 prompt_line。
prompt_secret() {
  local prompt="$1" default="${2:-}" reply=""
  if [ "$TTY_AVAILABLE" != "true" ]; then
    printf '%s' "$default"
    return 0
  fi
  if ! read -r -s -p "  ${prompt}" reply < /dev/tty; then
    printf '\n' >&2
    printf '%s' "$default"
    return 1
  fi
  printf '\n' >&2
  printf '%s' "${reply:-$default}"
  return 0
}

pause() {
  if [ "$TTY_AVAILABLE" != "true" ] || [ "$ASSUME_YES" = "true" ]; then
    return 0
  fi
  local _discard=""
  read -r -p "按 Enter 继续..." _discard < /dev/tty || true
  return 0
}

# ===== Environment Detection =====

check_root() {
  if [ "$(id -u)" -ne 0 ]; then
    print_error "请使用 root 权限运行（例如 sudo bash ${SCRIPT_NAME}）。"
    exit 1
  fi
  return 0
}

DOCKER_READY="false"
DOCKER_HINT=""
COMPOSE_CMD=""
_RUNTIME_PROBED="false"

detect_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    DOCKER_HINT="未检测到 docker 命令，所有容器操作都将不可用。"
    return 1
  fi
  if ! docker info >/dev/null 2>&1; then
    DOCKER_HINT="Docker 守护进程不可用（可执行 systemctl status docker 排查）。"
    return 1
  fi
  DOCKER_READY="true"
  return 0
}

detect_compose_cmd() {
  if docker compose version >/dev/null 2>&1; then
    echo "docker compose"
  elif command -v docker-compose >/dev/null 2>&1; then
    echo "docker-compose"
  else
    echo ""
  fi
}

require_docker() {
  if [ "$DOCKER_READY" != "true" ]; then
    print_error "${DOCKER_HINT:-Docker 不可用}"
    return 1
  fi
  return 0
}

require_compose() {
  require_docker || return 1
  if [ -z "$COMPOSE_CMD" ]; then
    print_error "未检测到 Docker Compose，无法执行该 Docker 服务操作。"
    return 1
  fi
  return 0
}

# docker info 有明显耗时，延迟到真正需要时再探测，--help / --version 无需付出这个成本。
probe_runtime() {
  [ "$_RUNTIME_PROBED" = "true" ] && return 0
  _RUNTIME_PROBED="true"
  detect_docker || return 0
  COMPOSE_CMD=$(detect_compose_cmd)
  [ -n "$COMPOSE_CMD" ] || DOCKER_HINT="未检测到 Docker Compose；Docker 服务管理不可用。"
  return 0
}

# ===== Service Definitions =====
# Format: name|dir|display_name|backup_items

CONF_FILE="${SERVER_MANAGER_CONF:-/opt/server-manager.conf}"

SERVICES=(
  "postgres|/opt/postgres|PostgreSQL|data,docker-compose.yml"
  "newapi|/opt/newapi|NewAPI|data,docker-compose.yml"
  "metapi|/root/metapi|MetaPI|data,docker-compose.yml,.env"
  "cliproxy|/opt/cliproxy|CLIProxyAPI|config.yaml,auths,logs,docker-compose.yml"
  "axonhub|/opt/axonhub|AxonHub|config.yml,docker-compose.yml"
  "sub2api|/opt/sub2api|Sub2API|data,postgres_data,redis_data,docker-compose.yml,.env,config.yaml"
  "9router|/opt/9router|9Router|data,usage,logs,docker-compose.yml,.env"
  "litellm|/opt/litellm|LiteLLM|config.yaml,docker-compose.yml,.env"
)

_trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

load_service_conf() {
  [ -f "$CONF_FILE" ] || return 0

  local parsed=() line entry field_count
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"
    line=$(_trim "$line")
    [ -n "$line" ] || continue
    # 分隔符数量：2 个即 name|dir|display，3 个才带备份项。
    field_count=$(printf '%s' "$line" | tr -cd '|' | wc -c | tr -d ' ')
    if [ "$field_count" -lt 2 ]; then
      print_warning "$CONF_FILE 中忽略格式错误的行（至少需要 name|dir|display）: $line"
      continue
    fi
    if [ "$field_count" -lt 3 ]; then
      print_warning "$CONF_FILE 中 $(svc_name "$line") 未定义备份项，该服务将无法使用备份功能。"
    fi
    parsed+=("$line")
  done < "$CONF_FILE"

  if [ ${#parsed[@]} -eq 0 ]; then
    print_warning "$CONF_FILE 中没有有效的服务定义，继续使用内置默认列表。"
    return 0
  fi

  SERVICES=("${parsed[@]}")
  print_info "已从 $CONF_FILE 加载 ${#SERVICES[@]} 个服务定义。"
  return 0
}
load_service_conf

BACKUP_BASE="${BACKUP_BASE:-/var/backups}"
BACKUP_KEEP="${BACKUP_KEEP:-5}"          # 每个服务保留的备份份数，0 表示不清理

# 纯 bash 解析服务定义，菜单每次刷新都会调用，避免为每个字段派生 cut 进程。
svc_field() {
  local entry="$1" idx="$2" parts=()
  local IFS='|'
  read -r -a parts <<< "$entry"
  printf '%s' "${parts[$((idx - 1))]:-}"
}
svc_name()    { svc_field "$1" 1; }
svc_dir()     { svc_field "$1" 2; }
svc_display() { svc_field "$1" 3; }
svc_items()   { svc_field "$1" 4; }

service_names_line() {
  local svc out=""
  for svc in "${SERVICES[@]}"; do
    out="${out}${out:+ }$(svc_name "$svc")"
  done
  printf '%s' "$out"
}

# 按名称或菜单序号查找服务定义，命中时输出完整定义行。
resolve_service() {
  local key="$1" i svc
  for i in "${!SERVICES[@]}"; do
    svc="${SERVICES[$i]}"
    if [ "$(svc_name "$svc")" = "$key" ]; then
      printf '%s' "$svc"
      return 0
    fi
  done
  if [[ "$key" =~ ^[0-9]+$ ]]; then
    local idx=$((key - 1))
    if [ "$idx" -ge 0 ] && [ "$idx" -lt "${#SERVICES[@]}" ]; then
      printf '%s' "${SERVICES[$idx]}"
      return 0
    fi
  fi
  return 1
}

# 内部打包 DSN 字段用的分隔符。用单元分隔符而非 |，
# 保证用户名、库名或密码里出现 | 时不会串位。
_FS=$'\x1f'

# ===== Shared PostgreSQL Settings =====
PG_CONTAINER="${PG_CONTAINER_NAME:-shared-postgres}"
PG_NETWORK="${PG_NETWORK:-postgres_default}"
PG_CONF_FILE="${PG_CONF_FILE:-/etc/server-manager-pg.conf}"
PG_USER="${PG_USER:-}"
PG_PASSWORD="${PG_PASSWORD:-}"
AXONHUB_RETENTION_DAYS="${AXONHUB_RETENTION_DAYS:-30}"

# ===== String / Escaping Helpers =====

# 对密码中的特殊字符做 URL 编码（用于 PostgreSQL URI）。
# LC_ALL=C 让切片按字节进行；printf "'X" 对高位字节返回负数，需掩码回 0-255。
url_encode() {
  local str="$1" encoded="" c ord
  local LC_ALL=C
  local i=0 len=${#str}
  while [ "$i" -lt "$len" ]; do
    c="${str:$i:1}"
    case "$c" in
      [a-zA-Z0-9_.~-])
        encoded+="$c"
        ;;
      *)
        printf -v ord '%d' "'$c"
        encoded+=$(printf '%%%02X' "$(( ord & 0xFF ))")
        ;;
    esac
    i=$((i + 1))
  done
  printf '%s' "$encoded"
}

# 转义 YAML 双引号字符串中的特殊字符（\ 和 "）。
# 与 pg_kv_dsn_value 同理逐字符处理：bash 5.2 起 ${var//pat/repl} 会解析替换串里的
# 反斜杠（用于转义 & ），密码含 \ 时不同版本结果不一致，这里不依赖该行为。
yaml_dquote() {
  local s="$1" out="" c
  local i=0 len=${#s}
  while [ "$i" -lt "$len" ]; do
    c="${s:$i:1}"
    case "$c" in
      '\'|'"') out+="\\$c" ;;
      *)       out+="$c" ;;
    esac
    i=$((i + 1))
  done
  printf '%s' "$out"
}

# Docker Compose 会对 compose 文件里的 $ 做变量插值：密码中的 $ 必须写成 $$，
# 否则 "pa$word" 会被替换成空值，容器拿到的密码与配置不一致。
# 仅用于写入 compose 文件的字面量；服务自身读取的配置文件不需要。
compose_escape() {
  local s="$1" out="" c
  local i=0 len=${#s}
  while [ "$i" -lt "$len" ]; do
    c="${s:$i:1}"
    if [ "$c" = '$' ]; then
      out+='$$'
    else
      out+="$c"
    fi
    i=$((i + 1))
  done
  printf '%s' "$out"
}

# yaml_dquote 的逆运算。备份和 AxonHub 保留策略需要从配置文件里读回真实密码，
# 只还原本脚本会写出的 \\ 和 \" 两种转义，其余序列原样保留。
yaml_dunquote() {
  local s="$1" out="" c nxt
  local i=0 len=${#s}
  while [ "$i" -lt "$len" ]; do
    c="${s:$i:1}"
    if [ "$c" = "\\" ] && [ $((i + 1)) -lt "$len" ]; then
      nxt="${s:$((i + 1)):1}"
      case "$nxt" in
        '\'|'"')
          out+="$nxt"
          i=$((i + 2))
          continue
          ;;
      esac
    fi
    out+="$c"
    i=$((i + 1))
  done
  printf '%s' "$out"
}

# compose_escape 的逆运算：$$ 还原为 $。
compose_unescape() {
  local s="$1" out="" c
  local i=0 len=${#s}
  while [ "$i" -lt "$len" ]; do
    c="${s:$i:1}"
    if [ "$c" = '$' ] && [ "${s:$((i + 1)):1}" = '$' ]; then
      out+='$'
      i=$((i + 2))
      continue
    fi
    out+="$c"
    i=$((i + 1))
  done
  printf '%s' "$out"
}

# 转义 PostgreSQL key=value DSN 中的值，避免密码包含空格、引号或反斜杠时解析失败。
# 逐字符处理：${var//\'/\\\'} 在双引号里会多出一个反斜杠，且各 bash 版本行为不一致。
pg_kv_dsn_value() {
  local s="$1" out="" c
  local i=0 len=${#s}
  while [ "$i" -lt "$len" ]; do
    c="${s:$i:1}"
    case "$c" in
      '\'|"'") out+="\\$c" ;;
      *)       out+="$c" ;;
    esac
    i=$((i + 1))
  done
  printf "'%s'" "$out"
}

pg_kv_dsn_unescape() {
  local s="$1" out="" c
  local i=0 len=${#s}
  while [ "$i" -lt "$len" ]; do
    c="${s:$i:1}"
    if [ "$c" = "\\" ] && [ $((i + 1)) -lt "$len" ]; then
      i=$((i + 1))
      out+="${s:$i:1}"
    else
      out+="$c"
    fi
    i=$((i + 1))
  done
  printf '%s' "$out"
}

pg_sql_literal() {
  local s="$1"
  s="${s//\'/''}"
  printf "'%s'" "$s"
}

pg_sql_identifier() {
  local s="$1"
  s="${s//\"/\"\"}"
  printf '"%s"' "$s"
}

# 计算字符串终端显示宽度（CJK 按 2 列计），用于菜单列对齐。
# 直接按 UTF-8 字节结构统计，不依赖当前 locale：LC_ALL=C 时 ${#s} 返回字节数，
# 若按字符数推断宽度会在 C 与 UTF-8 locale 下得到不同结果。
str_display_width() {
  local s="$1"
  local LC_ALL=C
  local i=0 len=${#s} width=0 ord
  while [ "$i" -lt "$len" ]; do
    printf -v ord '%d' "'${s:$i:1}"
    ord=$(( ord & 0xFF ))
    if   [ "$ord" -lt 128 ]; then width=$((width + 1))   # ASCII
    elif [ "$ord" -lt 192 ]; then :                      # 0x80-0xBF: 续字节，不占列
    elif [ "$ord" -lt 224 ]; then width=$((width + 1))   # 2 字节序列，半角
    else                          width=$((width + 2))   # 3/4 字节序列，按全角计
    fi
    i=$((i + 1))
  done
  echo "$width"
}

pad_right() {
  local s="$1" target="$2" width pad
  width=$(str_display_width "$s")
  pad=$(( target - width ))
  [ "$pad" -lt 0 ] && pad=0
  printf '%s%*s' "$s" "$pad" ""
}

# 读取 KEY=VALUE 风格配置文件中的取值（忽略注释和首尾引号）。
env_value() {
  local file="$1" key="$2" line value
  [ -f "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "${key}="*) value="${line#*=}" ;;
      *) continue ;;
    esac
    value=$(_trim "$value")
    case "$value" in
      \"*\") value="${value#\"}"; value="${value%\"}" ;;
      \'*\') value="${value#\'}"; value="${value%\'}" ;;
    esac
    printf '%s' "$value"
    return 0
  done < "$file"
  return 0
}

_random_secret() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 32
  else
    tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 64 || true
  fi
}

# 以 600 权限创建文件并写入 stdin 内容，避免"先创建后 chmod"的可读窗口。
write_secret_file() {
  local path="$1"
  ( umask 077; cat > "$path" )
  chmod 600 "$path" 2>/dev/null || true
  return 0
}

_free_mb() {
  local path="${1:-/}"
  df -Pm "$path" 2>/dev/null | awk 'NR==2 {print $4}' || echo 0
}

# ===== Port / Address Helpers =====

tcp_port_in_use() {
  local port="$1"

  if command -v ss >/dev/null 2>&1; then
    if ss -H -lnt 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]${port}$"; then
      return 0
    fi
  fi

  if [ "$DOCKER_READY" = "true" ]; then
    docker ps --format '{{.Ports}}' 2>/dev/null \
      | grep -Eq "(^|[ ,])([^ ,]*:)?${port}->" && return 0
  fi

  return 1
}

find_available_tcp_port() {
  local port="${1:-8080}" max_port="${2:-8999}"
  while [ "$port" -le "$max_port" ]; do
    if ! tcp_port_in_use "$port"; then
      echo "$port"
      return 0
    fi
    port=$((port + 1))
  done
  return 1
}

valid_ipv4() {
  local ip="$1" octet
  local parts=()
  IFS='.' read -r -a parts <<< "$ip"
  [ "${#parts[@]}" -eq 4 ] || return 1
  for octet in "${parts[@]}"; do
    [[ "$octet" =~ ^[0-9]+$ ]] || return 1
    [ "$octet" -ge 0 ] && [ "$octet" -le 255 ] || return 1
  done
  return 0
}

detect_lan_ip() {
  local ip=""
  if command -v hostname >/dev/null 2>&1; then
    ip=$(hostname -I 2>/dev/null | awk '{print $1}' || true)
  fi
  if [ -z "$ip" ] && command -v ip >/dev/null 2>&1; then
    ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<NF;i++) if ($i=="src") print $(i+1)}' | head -1 || true)
  fi
  valid_ipv4 "$ip" || ip=""
  printf '%s' "$ip"
  return 0
}

# 公网 IP 探测结果缓存，避免菜单反复联网。
_PUBLIC_IP_CACHE=""
_PUBLIC_IP_PROBED="false"
detect_public_ip() {
  if [ "$_PUBLIC_IP_PROBED" = "true" ]; then
    printf '%s' "$_PUBLIC_IP_CACHE"
    return 0
  fi
  _PUBLIC_IP_PROBED="true"

  local ip=""
  if command -v curl >/dev/null 2>&1; then
    ip=$(curl -fsS --max-time 3 https://api.ipify.org 2>/dev/null || true)
    [ -z "$ip" ] && ip=$(curl -fsS --max-time 3 https://ifconfig.me/ip 2>/dev/null || true)
  elif command -v wget >/dev/null 2>&1; then
    ip=$(wget -qO- --timeout=3 https://api.ipify.org 2>/dev/null || true)
  fi
  valid_ipv4 "$ip" || ip=""
  _PUBLIC_IP_CACHE="$ip"
  printf '%s' "$ip"
  return 0
}

print_access_info() {
  local port="$1" lan_ip="$2" public_ip="$3" service_name="${4:-}" network_name="${5:-}"
  [ -n "$lan_ip" ] && echo "  局域网访问: http://${lan_ip}:${port}"
  if [ -n "$public_ip" ]; then
    echo "  公网访问: http://${public_ip}:${port}"
  else
    echo "  公网访问: 未检测到公网 IP，请用服务器公网 IP + 端口访问"
  fi
  if [ -n "$service_name" ] && [ -n "$network_name" ]; then
    echo "  同 Docker 网络访问: http://${service_name}:${port}（调用方容器需连接 ${network_name}）"
  fi
  return 0
}

# 服务对外暴露的主端口，用于菜单展示和访问信息。
service_primary_port() {
  local name="$1" dir="$2" port=""

  case "$name" in
    sub2api) port=$(env_value "$dir/.env" "SERVER_PORT") ;;
    9router) port=$(env_value "$dir/.env" "PORT") ;;
  esac

  if [ -z "$port" ]; then
    case "$name" in
      postgres) port="5432" ;;
      newapi)   port="3000" ;;
      metapi)   port="8000" ;;
      cliproxy) port="8977" ;;
      axonhub)  port="8090" ;;
      sub2api)  port="8080" ;;
      9router)  port="20128" ;;
      litellm)  port="4000" ;;
    esac
  fi

  # 自定义服务：从 compose 的 ports 映射里取第一个纯数字宿主端口。
  if [ -z "$port" ] && [ -f "$dir/docker-compose.yml" ]; then
    port=$(grep -Eo '^[[:space:]]*-[[:space:]]*"?[0-9]+:[0-9]+' "$dir/docker-compose.yml" 2>/dev/null \
      | head -1 | grep -Eo '[0-9]+:' | tr -d ':' || true)
  fi

  printf '%s' "$port"
  return 0
}

# ===== Compose State Helpers =====

compose_in() {
  local dir="$1"; shift
  require_compose || return 1
  [ -d "$dir" ] || { print_error "目录不存在: $dir"; return 1; }
  # shellcheck disable=SC2086
  ( cd "$dir" && $COMPOSE_CMD "$@" )
}

is_installed() {
  [ -f "$1/docker-compose.yml" ]
}

# 列出 compose 项目下所有容器 ID（含已停止）。
# 不依赖 `compose ps --format` 的 Go 模板支持，兼容各版本 Compose。
compose_container_ids() {
  local dir="$1" ids=""
  [ -n "$COMPOSE_CMD" ] || return 0
  [ -d "$dir" ] || return 0
  # shellcheck disable=SC2086
  ids=$( ( cd "$dir" && { $COMPOSE_CMD ps -a -q 2>/dev/null || $COMPOSE_CMD ps -q 2>/dev/null; } ) || true )
  printf '%s' "$ids"
  return 0
}

container_field() {
  local cid="$1" tpl="$2"
  docker inspect "$cid" --format "$tpl" 2>/dev/null || true
}

# 服务综合状态: notinstalled | unavailable | stopped | restarting | partial | unhealthy | running
service_state() {
  local dir="$1"

  is_installed "$dir" || { echo "notinstalled"; return 0; }
  if [ "$DOCKER_READY" != "true" ] || [ -z "$COMPOSE_CMD" ]; then
    echo "unavailable"
    return 0
  fi

  local ids
  ids=$(compose_container_ids "$dir")
  if [ -z "$ids" ]; then
    echo "stopped"
    return 0
  fi

  local total=0 up=0 restarting=0 unhealthy=0 cid status health
  for cid in $ids; do
    total=$((total + 1))
    status=$(container_field "$cid" '{{.State.Status}}')
    health=$(container_field "$cid" '{{if .State.Health}}{{.State.Health.Status}}{{end}}')
    case "$status" in
      running)
        up=$((up + 1))
        [ "$health" = "unhealthy" ] && unhealthy=$((unhealthy + 1))
        ;;
      restarting)
        restarting=$((restarting + 1))
        ;;
    esac
  done

  if [ "$restarting" -gt 0 ]; then echo "restarting"; return 0; fi
  if [ "$up" -eq 0 ]; then echo "stopped"; return 0; fi
  if [ "$up" -lt "$total" ]; then echo "partial"; return 0; fi
  if [ "$unhealthy" -gt 0 ]; then echo "unhealthy"; return 0; fi
  echo "running"
  return 0
}

state_text() {
  case "$1" in
    running)      echo "运行中" ;;
    unhealthy)    echo "不健康" ;;
    partial)      echo "部分运行" ;;
    restarting)   echo "反复崩溃" ;;
    stopped)      echo "已停止" ;;
    notinstalled) echo "未安装" ;;
    *)            echo "未知" ;;
  esac
}

state_color() {
  case "$1" in
    running)             printf '%s' "$GREEN" ;;
    unhealthy|partial)   printf '%s' "$YELLOW" ;;
    restarting)          printf '%s' "$RED" ;;
    stopped)             printf '%s' "$YELLOW" ;;
    notinstalled)        printf '%s' "$RED" ;;
    *)                   printf '%s' "$DIM" ;;
  esac
}

state_symbol() {
  case "$1" in
    notinstalled) echo "○" ;;
    *)            echo "●" ;;
  esac
}

# 容器已全部拉起（可能存在 unhealthy），用于"是否已在运行"的判断。
is_running() {
  local state
  state=$(service_state "$1")
  case "$state" in
    running|unhealthy) return 0 ;;
    *)                 return 1 ;;
  esac
}

pg_available() {
  [ "$DOCKER_READY" = "true" ] || return 1
  docker inspect "$PG_CONTAINER" --format '{{.State.Running}}' 2>/dev/null | grep -q "true"
}

# ===== Start / Health Verification =====

start_and_verify() {
  local dir="$1" display="$2" timeout="${3:-60}"

  if ! compose_in "$dir" up -d; then
    print_error "${display} 容器启动命令执行失败。"
    return 1
  fi
  reconnect_networks "$dir"

  # 轮询直到状态连续稳定，既能快速返回，也能捕获"起来后立刻崩溃"。
  local waited=0 stable=0 state=""
  while [ "$waited" -lt "$timeout" ]; do
    state=$(service_state "$dir")
    case "$state" in
      running|unhealthy) stable=$((stable + 2)) ;;
      *)                 stable=0 ;;
    esac
    [ "$stable" -ge 6 ] && break
    sleep 2
    waited=$((waited + 2))
  done

  state=$(service_state "$dir")
  case "$state" in
    running)
      return 0
      ;;
    unhealthy)
      print_warning "${display} 已启动，但健康检查未通过，稍后会继续等待。"
      return 0
      ;;
  esac

  print_error "${display} 启动后未能正常运行（状态: $(state_text "$state")）"
  echo ""
  print_info "最近日志:"
  compose_in "$dir" logs --tail 30 2>/dev/null || true
  return 1
}

wait_for_container_health() {
  local container="$1" timeout_seconds="${2:-120}"
  local elapsed=0 status health

  while [ "$elapsed" -lt "$timeout_seconds" ]; do
    status=$(container_field "$container" '{{.State.Status}}')
    health=$(container_field "$container" '{{if .State.Health}}{{.State.Health.Status}}{{end}}')

    # 崩溃退出或反复重启时立即失败，不必等满超时。
    case "$status" in
      exited|dead|removing|restarting) return 1 ;;
    esac

    if [ -z "$health" ]; then
      [ "$status" = "running" ] && return 0
    else
      # start_period 内检查失败仍报 starting，只有真正判定失败才会变 unhealthy。
      case "$health" in
        healthy)   return 0 ;;
        unhealthy) return 1 ;;
      esac
    fi

    sleep 2
    elapsed=$((elapsed + 2))
  done

  return 1
}

# 等待 compose 项目内所有带健康检查的容器进入 healthy。
verify_service_ready() {
  local name="$1" dir="$2" display="$3"
  local timeout=90

  # Sub2API 首次启动需要执行数据库迁移，留更长时间。
  [ "$name" = "sub2api" ] && timeout=180

  local ids cid pending=()
  ids=$(compose_container_ids "$dir")
  [ -n "$ids" ] || return 0

  for cid in $ids; do
    if [ "$(container_field "$cid" '{{if .State.Health}}yes{{end}}')" = "yes" ]; then
      pending+=("$cid")
    fi
  done
  [ ${#pending[@]} -eq 0 ] && return 0

  print_info "等待 ${display} 健康检查通过（最长 ${timeout} 秒）..."
  for cid in "${pending[@]}"; do
    local cname
    cname=$(container_field "$cid" '{{.Name}}' | sed 's#^/##')
    if ! wait_for_container_health "$cid" "$timeout"; then
      print_error "${display} 容器 ${cname:-$cid} 未在 ${timeout} 秒内进入健康状态。"
      compose_in "$dir" logs --tail 50 2>/dev/null || true
      return 1
    fi
  done

  print_success "${display} 健康检查通过。"
  return 0
}

# 启动成功后的服务专属收尾动作。
run_post_start_hooks() {
  local name="$1" dir="$2"
  case "$name" in
    axonhub)
      configure_axonhub_retention "$dir" || true
      ;;
    postgres)
      # 共享 PostgreSQL 的网络此刻才存在，之前启动失败的依赖方需要重新接入。
      reconnect_networks
      ;;
  esac
  return 0
}

# ===== Network Auto-Detection & Reconnect =====

# 不传参数时全量巡检；传入目录时只处理该服务，避免每次启动都遍历所有服务。
reconnect_networks() {
  local only_dir="${1:-}"
  [ "$DOCKER_READY" = "true" ] || return 0
  [ -n "$COMPOSE_CMD" ] || return 0

  [ -z "$only_dir" ] && print_info "检查跨服务网络连接..."

  local svc dir compose_file
  for svc in "${SERVICES[@]}"; do
    dir=$(svc_dir "$svc")
    if [ -n "$only_dir" ] && [ "$dir" != "$only_dir" ]; then
      continue
    fi
    compose_file="$dir/docker-compose.yml"
    [ -f "$compose_file" ] || continue

    local ext_networks_str
    ext_networks_str=$(awk '
      function ltrim(s){ sub(/^[[:space:]]+/, "", s); return s }
      function rtrim(s){ sub(/[[:space:]]+$/, "", s); return s }
      function indent_of(s,    i){ i = match(s, /[^ ]/); return (i ? i-1 : 0) }
      function flush_net() {
        if (cur_name != "" && cur_external == 1) {
          print (cur_real != "" ? cur_real : cur_name)
        }
        cur_name=""; cur_real=""; cur_external=0
      }
      BEGIN { in_net=0; base=-1 }
      {
        line=$0
        stripped=ltrim(line); sub(/#.*$/, "", stripped); stripped=rtrim(stripped)
        if (stripped == "") next

        ind = indent_of(line)

        if (ind == 0 && stripped ~ /^networks:[[:space:]]*$/) {
          flush_net(); in_net=1; base=-1; next
        }

        if (!in_net) next

        if (ind == 0 && stripped !~ /^-/) {
          flush_net(); in_net=0; next
        }

        if (base < 0 || ind == base) {
          if (stripped ~ /:[[:space:]]*({})?[[:space:]]*$/) {
            flush_net()
            base = ind
            n = stripped
            sub(/:.*$/, "", n)
            cur_name = n
            next
          }
        }

        if (ind > base) {
          if (stripped ~ /^external:[[:space:]]*true[[:space:]]*$/) {
            cur_external = 1
          } else if (stripped ~ /^name:[[:space:]]*/) {
            v = stripped
            sub(/^name:[[:space:]]*/, "", v)
            gsub(/^["\x27]|["\x27]$/, "", v)
            cur_real = v
          }
        }
      }
      END { flush_net() }
    ' "$compose_file")

    [ -z "$ext_networks_str" ] && continue

    local ext_networks=()
    while IFS= read -r n; do
      [ -n "$n" ] && ext_networks+=("$n")
    done <<< "$ext_networks_str"

    [ ${#ext_networks[@]} -eq 0 ] && continue

    local containers
    containers=$(compose_container_ids "$dir")
    [ -z "$containers" ] && continue

    local cid cname current_nets net
    for cid in $containers; do
      cname=$(container_field "$cid" '{{.Name}}' | sed 's#^/##')
      [ -z "$cname" ] && continue
      [ "$(container_field "$cid" '{{.State.Running}}')" = "true" ] || continue

      current_nets=$(container_field "$cid" '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}')

      for net in "${ext_networks[@]}"; do
        if ! echo "$current_nets" | grep -qw "$net"; then
          if docker network inspect "$net" >/dev/null 2>&1; then
            docker network connect "$net" "$cname" 2>/dev/null && \
              print_info "  已连接 $cname -> $net" || true
          else
            print_warning "  网络 $net 不存在（依赖服务可能未启动），跳过 $cname"
          fi
        fi
      done
    done
  done
  return 0
}

# ===== PostgreSQL Credentials =====

# 检查任意 PostgreSQL 容器是否在运行（不限容器名，用作迁移兼容）
_any_pg_running() {
  [ "$DOCKER_READY" = "true" ] || return 1
  docker ps --format '{{.Image}} {{.Names}}' 2>/dev/null | grep -qiE 'postgres'
}

# pg_installed: 检查 PostgreSQL 是否存在（独立 compose、共享容器或旧版内嵌容器）
pg_installed() {
  [ -f "/opt/postgres/docker-compose.yml" ] && return 0
  pg_available && return 0
  _any_pg_running && return 0
  return 1
}

pg_compose_installed() {
  [ -f "/opt/postgres/docker-compose.yml" ]
}

# 从持久化文件加载凭据（优先级低于环境变量）
_load_pg_conf() {
  if [ -f "$PG_CONF_FILE" ] && [ -z "${PG_USER:-}" ] && [ -z "${PG_PASSWORD:-}" ]; then
    # shellcheck disable=SC1090
    . "$PG_CONF_FILE"
  fi
  return 0
}

_write_pg_conf() {
  local comment="$1"
  {
    printf '# Server Manager — PostgreSQL 凭据（%s，权限 600）\n' "$comment"
    printf 'PG_USER=%q\n' "$PG_USER"
    printf 'PG_PASSWORD=%q\n' "$PG_PASSWORD"
  } | write_secret_file "$PG_CONF_FILE"
  return 0
}

# 从任意运行中的 PG 容器探测用户名和密码
_probe_pg_from_running() {
  _any_pg_running || return 1

  local pg_cid
  pg_cid=$(docker ps --filter "ancestor=postgres" --format '{{.ID}}' 2>/dev/null | head -1)
  [ -z "$pg_cid" ] && pg_cid=$(docker ps --format '{{.ID}} {{.Image}}' 2>/dev/null | grep -i postgres | head -1 | awk '{print $1}')
  [ -z "$pg_cid" ] && return 1

  local env_str
  env_str=$(docker exec "$pg_cid" env 2>/dev/null || true)
  if [ -z "$env_str" ]; then
    env_str=$(container_field "$pg_cid" '{{range .Config.Env}}{{println .}}{{end}}')
  fi

  local probed_user probed_pass
  probed_user=$(echo "$env_str" | grep '^POSTGRES_USER=' | head -1 | cut -d'=' -f2-)
  probed_pass=$(echo "$env_str" | grep '^POSTGRES_PASSWORD=' | head -1 | cut -d'=' -f2-)

  if [ -n "$probed_user" ] && [ -n "$probed_pass" ]; then
    PG_USER="$probed_user"
    PG_PASSWORD="$probed_pass"
    return 0
  fi
  return 1
}

_prompt_pg_credentials() {
  echo ""
  echo "=============================================="
  echo "     配置共享 PostgreSQL 数据库凭据"
  echo "=============================================="
  echo ""
  echo "  该凭据用于创建和管理所有服务所需的 PostgreSQL 数据库。"
  echo "  所有需要数据库的服务将共用这一个 PostgreSQL 实例。"
  echo ""

  if _probe_pg_from_running; then
    echo "  已从运行中的 PostgreSQL 容器自动探测到凭据。"
    echo "  用户名: $PG_USER"
    echo ""
    if confirm "使用探测到的凭据？" "Y"; then
      _save_pg_credentials
      return 0
    fi
    PG_USER=""
    PG_PASSWORD=""
  fi

  if [ "$TTY_AVAILABLE" != "true" ]; then
    print_error "缺少 PostgreSQL 凭据，且当前没有交互终端。"
    print_info "请通过环境变量提供: PG_USER=... PG_PASSWORD=... 或预先写入 $PG_CONF_FILE"
    return 1
  fi

  # 每次重试都必须检查 prompt_* 的返回值：Ctrl-D 下 read 立即返回空值，
  # 只判断"是否为空"会让循环无限空转。
  local input_user="" input_pass=""
  while [ -z "$input_user" ]; do
    if ! input_user=$(prompt_line "数据库用户名: "); then
      print_error "输入已结束（EOF），取消配置。"
      return 1
    fi
    [ -n "$input_user" ] || echo "  用户名不能为空。"
  done

  while [ -z "$input_pass" ]; do
    if ! input_pass=$(prompt_secret "数据库密码: "); then
      print_error "输入已结束（EOF），取消配置。"
      return 1
    fi
    [ -n "$input_pass" ] || echo "  密码不能为空。"
  done

  PG_USER="$input_user"
  PG_PASSWORD="$input_pass"
  _save_pg_credentials
  return 0
}

_save_pg_credentials() {
  echo ""
  if confirm "是否保存到 $PG_CONF_FILE 以便下次自动加载？" "Y"; then
    _write_pg_conf "自动生成"
    print_success "凭据已保存到 $PG_CONF_FILE"
  fi
  return 0
}

check_pg_credentials() {
  _load_pg_conf

  if [ -n "$PG_USER" ] && [ -n "$PG_PASSWORD" ]; then
    return 0
  fi

  _prompt_pg_credentials || return 1

  if [ -z "$PG_USER" ] || [ -z "$PG_PASSWORD" ]; then
    return 1
  fi
  return 0
}

# ===== Legacy Migration =====
# 从旧版 docker-compose.yml（内嵌 postgres）迁移到共享 PostgreSQL 架构

# 检测 docker-compose.yml 是否为旧版（内嵌 postgres 服务，需要迁移）
_is_legacy_compose() {
  local compose_file="$1"
  [ -f "$compose_file" ] || return 1
  grep -qE '^[[:space:]]*postgres:' "$compose_file" 2>/dev/null
}

_newapi_image_needs_latest_patch() {
  local compose_file="$1"
  [ -f "$compose_file" ] || return 1
  grep -q 'calciumion/new-api:' "$compose_file" || return 1
  ! grep -qE '^[[:space:]]*image:[[:space:]]*"?calciumion/new-api:latest"?[[:space:]]*$' "$compose_file"
}

_patch_newapi_image_to_latest() {
  local dir="$1" compose_file="$dir/docker-compose.yml"
  [ -f "$compose_file" ] || return 1

  if ! _newapi_image_needs_latest_patch "$compose_file"; then
    return 0
  fi

  local bak="${compose_file}.bak.$(date +%Y%m%d-%H%M%S)"
  local tmp="${compose_file}.tmp.$$"
  cp "$compose_file" "$bak"

  awk '
    /^[[:space:]]*image:/ && /calciumion\/new-api:/ {
      match($0, /^[[:space:]]*/)
      print substr($0, 1, RLENGTH) "image: calciumion/new-api:latest"
      next
    }
    { print }
  ' "$bak" > "$tmp"
  mv "$tmp" "$compose_file"

  print_warning "检测到 NewAPI 使用非 latest 镜像，已按官方部署文档改为 calciumion/new-api:latest。"
  print_info "原配置已备份到 $bak"
  return 0
}

_abs_path() {
  local path="$1"
  case "$path" in
    /*) printf '%s' "$path" ;;
    *)  printf '%s' "$(pwd)/$path" ;;
  esac
}

_find_legacy_pg_data_mount() {
  local dir="$1" old_container="$2" data_mount=""

  if [ -n "$old_container" ] && docker inspect "$old_container" >/dev/null 2>&1; then
    data_mount=$(container_field "$old_container" \
      '{{range .Mounts}}{{if eq .Destination "/var/lib/postgresql/data"}}{{.Source}}{{end}}{{end}}')
  fi

  if [ -z "$data_mount" ] && [ -d "${dir}/postgres" ]; then
    data_mount=$(_abs_path "${dir}/postgres")
  fi

  if [ -z "$data_mount" ] && [ -d "/opt/postgres/data" ]; then
    data_mount="/opt/postgres/data"
  fi

  printf '%s' "$data_mount"
  return 0
}

_write_postgres_compose_with_mount() {
  local data_mount="$1"
  local pg_user_compose pg_pass_compose
  pg_user_compose=$(compose_escape "$(yaml_dquote "$PG_USER")")
  pg_pass_compose=$(compose_escape "$(yaml_dquote "$PG_PASSWORD")")
  if ! mkdir -p /opt/postgres 2>/dev/null; then
    print_error "无法创建 /opt/postgres 目录，迁移中止。"
    return 1
  fi

  # 这里是无条件覆盖（与 generate_default_configs 的"存在则跳过"不同），
  # 已有的端口映射、额外卷和网络配置都会丢失，覆盖前先留一份备份。
  if [ -f "/opt/postgres/docker-compose.yml" ]; then
    local pg_bak="/opt/postgres/docker-compose.yml.bak.$(date +%Y%m%d-%H%M%S)"
    cp "/opt/postgres/docker-compose.yml" "$pg_bak"
    print_warning "已存在的 /opt/postgres/docker-compose.yml 将被覆盖，原文件备份到 $pg_bak"
  fi

  write_secret_file "/opt/postgres/docker-compose.yml" <<AUTOGEN_EOF
# 共享 PostgreSQL 服务 (adopted by server-manager)
services:
  postgres:
    image: postgres:15-alpine
    container_name: ${PG_CONTAINER}
    restart: always
    environment:
      POSTGRES_USER: "${pg_user_compose}"
      POSTGRES_PASSWORD: "${pg_pass_compose}"
    volumes:
      - "${data_mount}:/var/lib/postgresql/data"
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U \"\$\$POSTGRES_USER\" -d postgres"]
      interval: 10s
      timeout: 5s
      retries: 10
    ports:
      - "5432:5432"
AUTOGEN_EOF
  return 0
}

migrate_legacy_newapi() {
  local dir="$1"

  if ! _is_legacy_compose "$dir/docker-compose.yml"; then
    return 0
  fi

  print_header "检测到旧版 NewAPI 配置（内嵌 PostgreSQL）"

  echo "  当前配置将 PostgreSQL 和 NewAPI 放在同一个 docker-compose.yml 中。"
  echo "  新版本会改为独立共享 PostgreSQL，但不会删除或移动原数据库文件。"
  echo "  迁移前会备份旧 docker-compose.yml，并尽量复用旧 PostgreSQL 数据目录。"
  echo ""

  if ! confirm "是否迁移到新架构？" "Y"; then
    print_info "跳过迁移，继续使用旧配置。"
    print_warning "注意：旧镜像 calciumion/new-api:fixed-quota 可能已不可用。"
    return 0
  fi

  local bak="${dir}/docker-compose.yml.bak.$(date +%Y%m%d-%H%M%S)"
  cp "$dir/docker-compose.yml" "$bak"
  print_info "旧配置已备份到 $bak"

  # 用 _strip_config_value 而不是 tr -d '"' | xargs：后者会删掉密码内部的引号、
  # 吃掉反斜杠并按 shell 规则分词，把错误的密码当成新的权威凭据写进 PG_CONF_FILE，
  # 且因为复用了已有数据目录，PostgreSQL 仍以原密码启动，故障要到之后才暴露。
  local old_user old_pass old_container data_mount raw
  raw=$(grep -E 'POSTGRES_USER' "$bak" | head -1 | sed -E 's/.*POSTGRES_USER[=:][[:space:]]*//' || true)
  old_user=$(_strip_config_value "$raw" compose)
  raw=$(grep -E 'POSTGRES_PASSWORD' "$bak" | head -1 | sed -E 's/.*POSTGRES_PASSWORD[=:][[:space:]]*//' || true)
  old_pass=$(_strip_config_value "$raw" compose)
  raw=$(grep -E 'container_name.*postgres' "$bak" | head -1 | sed -E 's/.*container_name:[[:space:]]*//' || true)
  old_container=$(_strip_config_value "$raw" compose)
  if [ -z "$old_container" ]; then
    # shellcheck disable=SC2086
    old_container=$( ( cd "$dir" && $COMPOSE_CMD ps -q postgres 2>/dev/null ) | head -1 | xargs -r docker inspect --format '{{.Name}}' 2>/dev/null | sed 's#^/##' || true)
  fi

  if [ -n "$old_user" ] && [ -n "$old_pass" ]; then
    PG_USER="$old_user"
    PG_PASSWORD="$old_pass"
    _write_pg_conf "迁移自旧版 NewAPI"
    print_info "已提取旧版 PostgreSQL 凭据并保存。"
  else
    print_warning "无法从旧配置提取 PostgreSQL 凭据，将使用交互式配置。"
    check_pg_credentials || return 1
  fi

  data_mount=$(_find_legacy_pg_data_mount "$dir" "$old_container")
  if [ -z "$data_mount" ]; then
    print_error "无法定位旧 PostgreSQL 数据目录，已中止迁移以避免创建空数据库。"
    print_info "旧配置备份: $bak"
    return 1
  fi
  print_info "将原地复用 PostgreSQL 数据目录: $data_mount"

  print_info "停止当前 NewAPI 旧版服务..."
  compose_in "$dir" down 2>/dev/null || true

  _write_postgres_compose_with_mount "$data_mount"

  print_info "生成新版 NewAPI docker-compose.yml ..."
  rm -f "$dir/docker-compose.yml"
  generate_default_configs "newapi" "$dir" || return 1

  print_info "启动共享 PostgreSQL..."
  if ! start_and_verify "/opt/postgres" "PostgreSQL"; then
    print_error "PostgreSQL 启动失败，已保留旧配置备份: $bak"
    return 1
  fi

  print_info "启动 NewAPI..."
  if start_and_verify "$dir" "NewAPI"; then
    print_success "迁移完成。原数据库文件未移动，旧配置备份: $bak"
    return 0
  fi

  print_error "NewAPI 启动失败。旧配置备份: ${bak}，可手动恢复。"
  return 1
}

# ===== Database Helpers =====

_service_config_content() {
  local dir="$1" file
  for file in "$dir/docker-compose.yml" "$dir/.env" "$dir/config.yml" "$dir/config.yaml"; do
    [ -f "$file" ] && cat "$file"
  done
  return 0
}

# kind: compose（YAML + Compose 插值）| yaml（仅 YAML）| env（原样）
_strip_config_value() {
  local v="$1" kind="${2:-env}" dquoted="false"
  v=$(_trim "$v")
  case "$v" in
    \"*\") v="${v#\"}"; v="${v%\"}"; dquoted="true" ;;
    \'*\') v="${v#\'}"; v="${v%\'}" ;;
  esac

  if [ "$dquoted" = "true" ]; then
    case "$kind" in
      compose|yaml) v=$(yaml_dunquote "$v") ;;
    esac
  fi
  # Compose 插值作用于所有字符串值，与是否加引号无关。
  [ "$kind" = "compose" ] && v=$(compose_unescape "$v")

  printf '%s\n' "$v"
}

_extract_db_dsn_values() {
  local dir="$1" file line value kind
  for file in "$dir/docker-compose.yml" "$dir/.env" "$dir/config.yml" "$dir/config.yaml"; do
    [ -f "$file" ] || continue
    case "$file" in
      */docker-compose.yml) kind="compose" ;;
      */.env)               kind="env" ;;
      *)                    kind="yaml" ;;
    esac
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        ''|[[:space:]]'#'*) continue ;;
      esac
      if [[ "$line" =~ ^[[:space:]]*([A-Z_]*DB_DSN|SQL_DSN|DATABASE_URL|dsn)[[:space:]]*[:=][[:space:]]*(.*)$ ]]; then
        value=$(_strip_config_value "${BASH_REMATCH[2]}" "$kind")
        [ -n "$value" ] && printf '%s\n' "$value"
      fi
    done < "$file"
  done
  return 0
}

detect_db_type() {
  local compose_file="$1"
  [ -f "$compose_file" ] || { echo "none"; return 0; }

  local dir content dsn_values
  dir=$(dirname "$compose_file")
  content=$(_service_config_content "$dir")
  dsn_values=$(_extract_db_dsn_values "$dir")

  if echo "$content" | grep -qiE 'DB_DIALECT.*postgres'; then
    local pg_dsn
    pg_dsn=$(printf '%s\n' "$dsn_values" | grep -vi sqlite | head -1 || true)
    if [ -n "$pg_dsn" ]; then
      echo "postgres|$pg_dsn"
      return 0
    fi
  fi

  if echo "$content" | grep -qiE 'DB_DIALECT.*sqlite'; then
    local sqlite_dsn
    sqlite_dsn=$(printf '%s\n' "$dsn_values" | grep -E '^(file:|sqlite:)' | head -1 || true)
    if [ -n "$sqlite_dsn" ]; then
      echo "sqlite|$sqlite_dsn"
      return 0
    fi
  fi

  local sql_dsn
  sql_dsn=$(printf '%s\n' "$dsn_values" | head -1 || true)

  if [ -n "$sql_dsn" ]; then
    case "$sql_dsn" in
      postgres://*|postgresql://*)
        echo "postgres|$sql_dsn"; return 0 ;;
      *host=*dbname=*)
        echo "postgres|$sql_dsn"; return 0 ;;
      file:*|sqlite:*)
        echo "sqlite|$sql_dsn"; return 0 ;;
    esac
  fi

  echo "none"
  return 0
}

parse_pg_kv_dsn_field() {
  local dsn="$1" field="$2"
  local i=0 len=${#dsn} key value c quote

  while [ "$i" -lt "$len" ]; do
    while [ "$i" -lt "$len" ] && [[ "${dsn:$i:1}" =~ [[:space:]] ]]; do
      i=$((i + 1))
    done

    key=""
    while [ "$i" -lt "$len" ]; do
      c="${dsn:$i:1}"
      [ "$c" = "=" ] && break
      [[ "$c" =~ [[:space:]] ]] && break
      key+="$c"
      i=$((i + 1))
    done

    while [ "$i" -lt "$len" ] && [[ "${dsn:$i:1}" =~ [[:space:]] ]]; do
      i=$((i + 1))
    done
    if [ "$i" -ge "$len" ] || [ "${dsn:$i:1}" != "=" ]; then
      while [ "$i" -lt "$len" ] && ! [[ "${dsn:$i:1}" =~ [[:space:]] ]]; do
        i=$((i + 1))
      done
      continue
    fi
    i=$((i + 1))
    while [ "$i" -lt "$len" ] && [[ "${dsn:$i:1}" =~ [[:space:]] ]]; do
      i=$((i + 1))
    done

    value=""
    quote=""
    if [ "$i" -lt "$len" ] && { [ "${dsn:$i:1}" = "'" ] || [ "${dsn:$i:1}" = '"' ]; }; then
      quote="${dsn:$i:1}"
      i=$((i + 1))
      while [ "$i" -lt "$len" ]; do
        c="${dsn:$i:1}"
        if [ "$c" = "\\" ] && [ $((i + 1)) -lt "$len" ]; then
          value+="$c${dsn:$((i + 1)):1}"
          i=$((i + 2))
          continue
        fi
        [ "$c" = "$quote" ] && { i=$((i + 1)); break; }
        value+="$c"
        i=$((i + 1))
      done
      value=$(pg_kv_dsn_unescape "$value")
    else
      while [ "$i" -lt "$len" ] && ! [[ "${dsn:$i:1}" =~ [[:space:]] ]]; do
        value+="${dsn:$i:1}"
        i=$((i + 1))
      done
    fi

    if [ "$key" = "$field" ]; then
      printf '%s\n' "$value"
      return 0
    fi
  done

  return 1
}

# URI 百分号解码。与 libpq 一致：只处理 %XX，不把 + 当空格
# （+ 代表空格是表单编码的约定，DSN 里的 + 是字面量；url_encode 也会把 + 编码成 %2B）。
_url_decode() {
  local data="$1" esc="" c
  local i=0 len=${#data}
  while [ "$i" -lt "$len" ]; do
    c="${data:$i:1}"
    case "$c" in
      '%')  esc+='\x' ;;
      '\')  esc+='\\' ;;   # 原文里的反斜杠不能被 %b 当作转义前缀
      *)    esc+="$c" ;;
    esac
    i=$((i + 1))
  done
  printf '%b' "$esc"
}

parse_pg_dsn_field() {
  local dsn="$1" field="$2"
  local kv
  if kv=$(parse_pg_kv_dsn_field "$dsn" "$field"); then
    echo "$kv"
    return 0
  fi

  case "$dsn" in
    postgres://*|postgresql://*) ;;
    *) return 0 ;;
  esac

  local rest="${dsn#*://}"
  local before_query="${rest%%\?*}"
  local auth="" hostpart="$before_query"
  if [[ "$before_query" == *"@"* ]]; then
    auth="${before_query%@*}"
    hostpart="${before_query##*@}"
  fi
  local userpart="${auth%%:*}"
  local passpart=""
  if [[ "$auth" == *":"* ]]; then
    passpart="${auth#*:}"
  fi
  local hostport="${hostpart%%/*}"
  local dbpart=""
  if [[ "$hostpart" == */* ]]; then
    dbpart="${hostpart#*/}"
  fi
  local h="${hostport%%:*}"
  local p=""
  if [[ "$hostport" == *":"* ]]; then
    p="${hostport##*:}"
  fi

  case "$field" in
    host)     echo "$h" ;;
    port)     echo "$p" ;;
    user)     _url_decode "$userpart" ;;
    password) _url_decode "$passpart" ;;
    dbname)   echo "$dbpart" ;;
    *)        echo "" ;;
  esac
  return 0
}

find_pg_container() {
  local pg_host="$1"
  [ "$DOCKER_READY" = "true" ] || return 1
  local cname aliases
  while IFS= read -r cname; do
    [ -z "$cname" ] && continue
    aliases=$(container_field "$cname" \
      '{{range $k,$v := .NetworkSettings.Networks}}{{range $v.Aliases}}{{.}} {{end}}{{end}}')
    if echo "$aliases $cname" | grep -qw "$pg_host"; then
      echo "$cname"
      return 0
    fi
  done < <(docker ps --format '{{.Names}}')
  return 1
}

# ===== Backup =====

# 备份前检查目标分区剩余空间，避免把磁盘写满导致服务异常。
_check_backup_space() {
  local required_mb="${1:-512}" avail_mb
  if ! mkdir -p "$BACKUP_BASE" 2>/dev/null; then
    print_error "无法创建备份目录 ${BACKUP_BASE}（权限不足？）。"
    return 1
  fi
  avail_mb=$(_free_mb "$BACKUP_BASE")
  [[ "$avail_mb" =~ ^[0-9]+$ ]] || return 0
  if [ "$avail_mb" -lt "$required_mb" ]; then
    print_warning "备份目录所在分区仅剩 ${avail_mb}MB（建议至少 ${required_mb}MB）。"
    if ! confirm "空间可能不足，仍要继续备份？" "N"; then
      return 1
    fi
  fi
  return 0
}

# 仅保留最近 BACKUP_KEEP 份备份，防止备份目录无限增长。
prune_backups() {
  local name="$1" keep="$BACKUP_KEEP"
  [[ "$keep" =~ ^[0-9]+$ ]] || return 0
  [ "$keep" -gt 0 ] || return 0

  local dir="${BACKUP_BASE}/${name}"
  [ -d "$dir" ] || return 0

  local old=() f
  while IFS= read -r f; do
    [ -n "$f" ] && old+=("$f")
  done < <(ls -1t "$dir"/"${name}"-backup-*.tar.gz 2>/dev/null | tail -n +$((keep + 1)) || true)

  [ ${#old[@]} -eq 0 ] && return 0

  print_info "清理旧备份（保留最近 ${keep} 份）..."
  for f in "${old[@]}"; do
    rm -f "$f" && print_info "  已删除 $(basename "$f")"
  done
  return 0
}

_report_backup_done() {
  local name="$1" file="$2"
  print_success "备份完成: $file ($(du -h "$file" | cut -f1))"
  prune_backups "$name"
  return 0
}

backup_postgres() {
  local name="$1" dir="$2" display="$3" items="$4" dsn="$5"

  local pg_host pg_port pg_user pg_pass pg_db
  pg_host=$(parse_pg_dsn_field "$dsn" "host")
  pg_port=$(parse_pg_dsn_field "$dsn" "port")
  pg_user=$(parse_pg_dsn_field "$dsn" "user")
  pg_db=$(parse_pg_dsn_field "$dsn" "dbname")
  pg_pass=$(parse_pg_dsn_field "$dsn" "password")
  pg_port="${pg_port:-5432}"

  if [ -z "$pg_host" ] || [ -z "$pg_user" ] || [ -z "$pg_db" ]; then
    print_error "无法从 DSN 解析 PostgreSQL 连接信息。"
    print_info "回退到文件备份..."
    backup_files "$name" "$dir" "$display" "$items"
    return $?
  fi

  local pg_container
  pg_container=$(find_pg_container "$pg_host" || true)
  if [ -z "$pg_container" ]; then
    print_error "找不到 PostgreSQL 容器 (host=$pg_host)。"
    print_info "回退到文件备份..."
    backup_files "$name" "$dir" "$display" "$items"
    return $?
  fi

  _check_backup_space 512 || return 1

  local timestamp backup_dir sql_file tar_file err_file
  timestamp=$(date +%Y%m%d-%H%M%S)
  backup_dir="${BACKUP_BASE}/${name}"
  sql_file="${backup_dir}/${name}-pgdump-${timestamp}.sql"
  tar_file="${backup_dir}/${name}-backup-${timestamp}.tar.gz"
  mkdir -p "$backup_dir"
  chmod 700 "$backup_dir" 2>/dev/null || true  # 目录可能是旧版本以 0755 建的
  err_file=$(mktemp)

  print_info "正在 pg_dump $pg_db (容器: $pg_container)..."
  if docker exec -e PGPASSWORD="$pg_pass" "$pg_container" \
      pg_dump -U "$pg_user" -d "$pg_db" --no-owner --no-privileges > "$sql_file" 2>"$err_file"; then
    print_success "数据库导出完成: $sql_file ($(du -h "$sql_file" | cut -f1))"
  else
    print_error "pg_dump 失败:"
    sed 's/^/    /' "$err_file" >&2 || true
    rm -f "$sql_file" "$err_file"
    return 1
  fi
  rm -f "$err_file"

  local archive_args=() item item_list=()
  # items 为空时数组也为空，而 bash 4.4 之前展开空数组会在 set -u 下报错。
  if [ -n "$items" ]; then
    IFS=',' read -ra item_list <<< "$items"
    for item in "${item_list[@]}"; do
      [ -e "${dir}/${item}" ] && archive_args+=("${dir#/}/${item}")
    done
  fi
  archive_args+=("${sql_file#/}")

  local rc=0
  print_info "正在打包配置 + 数据库 dump..."
  if tar --use-compress-program="gzip -1" -cpf "$tar_file" -C / "${archive_args[@]}"; then
    _report_backup_done "$name" "$tar_file"
  else
    print_error "打包失败。"
    rm -f "$tar_file"
    rc=1
  fi

  rm -f "$sql_file"
  return "$rc"
}

backup_sqlite() {
  local name="$1" dir="$2" display="$3" items="$4" dsn="$5"

  local db_path
  db_path=$(echo "$dsn" | sed 's/^file://' | sed 's/?.*//')

  local host_db=""
  if [ -f "$db_path" ]; then
    host_db="$db_path"
  elif [ -f "${dir}${db_path}" ]; then
    host_db="${dir}${db_path}"
  elif [ -f "${dir}/data/$(basename "$db_path")" ]; then
    host_db="${dir}/data/$(basename "$db_path")"
  fi

  if [ -z "$host_db" ] || [ ! -f "$host_db" ]; then
    print_warning "找不到 SQLite 数据库文件 ($db_path)，回退到文件备份..."
    backup_files "$name" "$dir" "$display" "$items"
    return $?
  fi

  if ! command -v sqlite3 >/dev/null 2>&1; then
    print_warning "sqlite3 未安装，回退到文件备份..."
    backup_files "$name" "$dir" "$display" "$items"
    return $?
  fi

  _check_backup_space 512 || return 1

  local timestamp backup_dir db_backup tar_file
  timestamp=$(date +%Y%m%d-%H%M%S)
  backup_dir="${BACKUP_BASE}/${name}"
  db_backup="${backup_dir}/${name}-sqlite-${timestamp}.db"
  tar_file="${backup_dir}/${name}-backup-${timestamp}.tar.gz"
  mkdir -p "$backup_dir"
  chmod 700 "$backup_dir" 2>/dev/null || true  # 目录可能是旧版本以 0755 建的

  print_info "正在热备 SQLite 数据库..."
  if sqlite3 "$host_db" ".backup '$db_backup'"; then
    print_success "数据库热备完成: $db_backup ($(du -h "$db_backup" | cut -f1))"
  else
    print_error "sqlite3 .backup 失败，回退到文件备份..."
    rm -f "$db_backup"
    backup_files "$name" "$dir" "$display" "$items"
    return $?
  fi

  local archive_args=() item item_list=()
  if [ -n "$items" ]; then
    IFS=',' read -ra item_list <<< "$items"
    for item in "${item_list[@]}"; do
      [ "$item" = "data" ] && continue
      [ -e "${dir}/${item}" ] && archive_args+=("${dir#/}/${item}")
    done
  fi
  archive_args+=("${db_backup#/}")

  local rc=0
  print_info "正在打包配置 + 数据库副本..."
  if tar --use-compress-program="gzip -1" -cpf "$tar_file" -C / "${archive_args[@]}"; then
    _report_backup_done "$name" "$tar_file"
  else
    print_error "打包失败。"
    rm -f "$tar_file"
    rc=1
  fi

  rm -f "$db_backup"
  return "$rc"
}

backup_files() {
  local name="$1" dir="$2" display="$3" items="$4"

  local timestamp backup_dir backup_file
  timestamp=$(date +%Y%m%d-%H%M%S)
  backup_dir="${BACKUP_BASE}/${name}"
  backup_file="${backup_dir}/${name}-backup-${timestamp}.tar.gz"

  local archive_args=() item item_list=()
  if [ -n "$items" ]; then
    IFS=',' read -ra item_list <<< "$items"
    for item in "${item_list[@]}"; do
      [ -e "${dir}/${item}" ] && archive_args+=("${dir#/}/${item}")
    done
  fi

  if [ ${#archive_args[@]} -eq 0 ]; then
    print_error "未找到可备份的文件（检查服务定义里的备份项是否正确）。"
    return 1
  fi

  _check_backup_space 512 || return 1
  mkdir -p "$backup_dir"
  chmod 700 "$backup_dir" 2>/dev/null || true  # 目录可能是旧版本以 0755 建的

  local had_stop="false"
  if is_installed "$dir" && is_running "$dir"; then
    print_info "短暂停止服务以确保数据一致性..."
    compose_in "$dir" stop
    had_stop="true"
    # 打包大目录可能持续数分钟，此时按 Ctrl-C 不能把服务丢在停止状态。
    _BACKUP_RESUME_DIR="$dir"
    trap '_backup_interrupt' INT TERM
  fi

  local rc=0
  print_info "正在备份文件..."
  if tar --use-compress-program="gzip -1" -cpf "$backup_file" -C / "${archive_args[@]}"; then
    _report_backup_done "$name" "$backup_file"
  else
    rm -f "$backup_file"
    print_error "备份失败。"
    rc=1
  fi

  # 无论备份成败都要把之前停掉的服务拉起来，避免留下停机状态。
  if [ "$had_stop" = "true" ]; then
    trap '_on_interrupt' INT TERM
    _BACKUP_RESUME_DIR=""
    if compose_in "$dir" start; then
      reconnect_networks "$dir"
      print_info "服务已恢复。"
    else
      print_error "服务自动恢复失败，请手动执行: (cd $dir && $COMPOSE_CMD start)"
      rc=1
    fi
  fi
  return "$rc"
}

# ===== PostgreSQL Database Provisioning =====

extract_pg_dsns() {
  local dir="$1"
  local compose_file="$dir/docker-compose.yml"
  [ -f "$compose_file" ] || return 0

  _extract_db_dsn_values "$dir" \
    | grep -E '(^|[[:space:]])host=' \
    | while IFS= read -r dsn; do
        local host port user pass db
        host=$(parse_pg_dsn_field "$dsn" "host")
        port=$(parse_pg_dsn_field "$dsn" "port")
        port="${port:-5432}"
        user=$(parse_pg_dsn_field "$dsn" "user")
        pass=$(parse_pg_dsn_field "$dsn" "password")
        db=$(parse_pg_dsn_field "$dsn" "dbname")
        [ -n "$host" ] && [ -n "$user" ] && [ -n "$db" ] && \
          printf '%s\n' "${host}${_FS}${port}${_FS}${user}${_FS}${db}${_FS}${pass}"
      done
  return 0
}

extract_pg_uri_dsns() {
  local dir="$1"
  local compose_file="$dir/docker-compose.yml"
  [ -f "$compose_file" ] || return 0

  _service_config_content "$dir" \
    | grep -oE 'postgres(ql)?://[^"[:space:]]+' \
    | while IFS= read -r uri; do
        local host port user pass db
        host=$(parse_pg_dsn_field "$uri" "host")
        port=$(parse_pg_dsn_field "$uri" "port")
        port="${port:-5432}"
        user=$(parse_pg_dsn_field "$uri" "user")
        pass=$(parse_pg_dsn_field "$uri" "password")
        db=$(parse_pg_dsn_field "$uri" "dbname")
        [ -n "$host" ] && [ -n "$user" ] && [ -n "$db" ] && \
          printf '%s\n' "${host}${_FS}${port}${_FS}${user}${_FS}${db}${_FS}${pass}"
      done
  return 0
}

ensure_pg_database() {
  local pg_host="$1" pg_port="$2" pg_user="$3" pg_pass="$4" pg_db="$5"

  local pg_container
  pg_container=$(find_pg_container "$pg_host" || true)
  if [ -z "$pg_container" ]; then
    print_warning "  找不到 PostgreSQL 容器 (host=$pg_host)，跳过数据库 $pg_db 创建检查。"
    print_info "  请确保 PostgreSQL 服务已安装并运行。"
    return 1
  fi

  local exists pg_db_literal pg_db_identifier
  pg_db_literal=$(pg_sql_literal "$pg_db")
  pg_db_identifier=$(pg_sql_identifier "$pg_db")

  exists=$(docker exec -e PGPASSWORD="$pg_pass" "$pg_container" \
    psql -U "$pg_user" -tAc "SELECT 1 FROM pg_database WHERE datname=${pg_db_literal}" 2>/dev/null || true)
  if [ "$exists" = "1" ]; then
    print_info "  数据库 $pg_db 已存在。"
    return 0
  fi

  print_info "  正在创建数据库 $pg_db ..."
  if docker exec -e PGPASSWORD="$pg_pass" "$pg_container" \
      psql -U "$pg_user" -c "CREATE DATABASE ${pg_db_identifier}" 2>/dev/null; then
    print_success "  数据库 $pg_db 已创建。"
    return 0
  fi

  print_error "  创建数据库 $pg_db 失败。"
  return 1
}

ensure_all_pg_databases() {
  local dir="$1"
  local compose_file="$dir/docker-compose.yml"
  [ -f "$compose_file" ] || return 0

  print_info "检查并创建所需 PostgreSQL 数据库..."

  local db_host db_port db_user db_pass db_name
  while IFS="$_FS" read -r db_host db_port db_user db_name db_pass; do
    [ -z "$db_host" ] && continue
    ensure_pg_database "$db_host" "$db_port" "$db_user" "$db_pass" "$db_name" || true
  done < <(extract_pg_dsns "$dir")

  while IFS="$_FS" read -r db_host db_port db_user db_name db_pass; do
    [ -z "$db_host" ] && continue
    ensure_pg_database "$db_host" "$db_port" "$db_user" "$db_pass" "$db_name" || true
  done < <(extract_pg_uri_dsns "$dir")
  return 0
}

# 启用 AxonHub 官方 GC：请求日志和用量日志按指定天数自动清理。
# 仅更新 cleanup_options，保留用户已有的正文、分块和预览设置。
configure_axonhub_retention() {
  local dir="$1" retention_days="$AXONHUB_RETENTION_DAYS"

  if ! [[ "$retention_days" =~ ^[1-9][0-9]*$ ]]; then
    print_warning "AxonHub 保留天数无效: ${retention_days}（需为正整数），跳过自动清理配置。"
    return 1
  fi

  local db_line pg_host pg_port pg_user pg_pass pg_db pg_container
  db_line=$({
    extract_pg_dsns "$dir" || true
    extract_pg_uri_dsns "$dir" || true
  } | awk -F"$_FS" 'NF >= 5 { print; exit }') || true

  if [ -z "$db_line" ]; then
    print_warning "无法读取 AxonHub PostgreSQL 连接信息，跳过自动清理配置。"
    return 1
  fi

  IFS="$_FS" read -r pg_host pg_port pg_user pg_db pg_pass <<< "$db_line"
  pg_container=$(find_pg_container "$pg_host" || true)
  if [ -z "$pg_container" ]; then
    print_warning "找不到 AxonHub 使用的 PostgreSQL 容器 (host=$pg_host)，跳过自动清理配置。"
    return 1
  fi

  print_info "配置 AxonHub 自动清理（保留 ${retention_days} 天）..."
  if docker exec -i -e PGPASSWORD="$pg_pass" "$pg_container" \
      psql -U "$pg_user" -d "$pg_db" -v ON_ERROR_STOP=1 -Atq >/dev/null 2>&1 <<SQL
INSERT INTO systems (key, value)
VALUES (
  'storage_policy',
  jsonb_build_object(
    'store_chunks', false,
    'live_preview', false,
    'store_request_body', true,
    'store_response_body', true,
    'cleanup_options', jsonb_build_array(
      jsonb_build_object('resource_type', 'requests', 'enabled', true, 'cleanup_days', ${retention_days}),
      jsonb_build_object('resource_type', 'usage_logs', 'enabled', true, 'cleanup_days', ${retention_days})
    )
  )::text
)
ON CONFLICT (key) DO UPDATE
SET value = (
      COALESCE(NULLIF(systems.value, '')::jsonb, '{}'::jsonb)
      || jsonb_build_object(
        'cleanup_options',
        COALESCE(
          (
            SELECT jsonb_agg(option)
            FROM jsonb_array_elements(
              COALESCE((NULLIF(systems.value, '')::jsonb)->'cleanup_options', '[]'::jsonb)
            ) AS option
            WHERE option->>'resource_type' NOT IN ('requests', 'usage_logs')
          ),
          '[]'::jsonb
        )
        || jsonb_build_array(
          jsonb_build_object('resource_type', 'requests', 'enabled', true, 'cleanup_days', ${retention_days}),
          jsonb_build_object('resource_type', 'usage_logs', 'enabled', true, 'cleanup_days', ${retention_days})
        )
      )
    )::text,
    updated_at = CURRENT_TIMESTAMP,
    deleted_at = 0;
SQL
  then
    print_success "AxonHub 自动清理已启用：请求日志和用量日志保留 ${retention_days} 天。"
    return 0
  fi

  print_warning "AxonHub 自动清理配置失败；服务保持运行，请稍后重试更新或重启操作。"
  return 1
}

# 确保 PostgreSQL 在需要时自动安装
ensure_pg_installed() {
  if pg_compose_installed && pg_available; then
    return 0
  fi

  print_warning "共享 PostgreSQL 服务 ($PG_CONTAINER) 不可用。"

  # PG 可能运行在另一个 compose 中（旧版 NewAPI 内嵌），尝试迁移
  if _any_pg_running; then
    echo ""
    print_info "检测到运行中的 PostgreSQL 容器（可能来自旧版 NewAPI 内嵌）。"
    if confirm "是否迁移到独立共享 PostgreSQL 架构？" "Y"; then
      migrate_legacy_newapi "/opt/newapi"
      return $?
    fi
    return 0
  fi

  if pg_compose_installed && ! pg_available; then
    print_info "PostgreSQL 已安装但未运行，正在启动..."
    do_start "postgres" "/opt/postgres" "PostgreSQL"
    return $?
  fi

  echo ""
  if ! confirm "是否自动安装共享 PostgreSQL？" "Y"; then
    print_warning "跳过 PostgreSQL 安装。依赖数据库的服务可能无法启动。"
    return 1
  fi

  do_install "postgres" "/opt/postgres" "PostgreSQL"
  return $?
}

# ===== Default Config Generators =====

generate_default_configs() {
  local name="$1" dir="$2"

  case "$name" in
    postgres|newapi|metapi|axonhub|litellm)
      check_pg_credentials || return 1
      ;;
  esac

  # 同一个凭据要写进三种上下文，转义层各不相同：
  #   *_url     -> URI 百分号编码（newapi / litellm 的 postgres:// 连接串）
  #   *_dsn     -> key=value DSN 的单引号转义（axonhub / metapi）
  #   *_compose -> YAML 双引号 + Compose 的 $ 插值转义（写入 compose 文件的字面量）
  local pg_pass_url="" pg_user_url="" pg_pass_dsn="" pg_user_dsn=""
  local pg_pass_compose="" pg_user_compose=""
  if [ -n "${PG_PASSWORD:-}" ]; then
    pg_pass_url=$(url_encode "$PG_PASSWORD")
    pg_pass_dsn=$(pg_kv_dsn_value "$PG_PASSWORD")
    pg_pass_compose=$(compose_escape "$(yaml_dquote "$PG_PASSWORD")")
  fi
  if [ -n "${PG_USER:-}" ]; then
    pg_user_url=$(url_encode "$PG_USER")
    pg_user_dsn=$(pg_kv_dsn_value "$PG_USER")
    pg_user_compose=$(compose_escape "$(yaml_dquote "$PG_USER")")
  fi

  case "$name" in
    postgres)
      if [ ! -f "$dir/docker-compose.yml" ]; then
        print_info "生成默认 docker-compose.yml ..."
        write_secret_file "$dir/docker-compose.yml" <<AUTOGEN_EOF
# 共享 PostgreSQL 服务 (auto-generated by server-manager)
services:
  postgres:
    image: postgres:15-alpine
    container_name: ${PG_CONTAINER}
    restart: always
    environment:
      POSTGRES_USER: "${pg_user_compose}"
      POSTGRES_PASSWORD: "${pg_pass_compose}"
    volumes:
      - ./data:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U \"\$\$POSTGRES_USER\" -d postgres"]
      interval: 10s
      timeout: 5s
      retries: 10
    ports:
      - "5432:5432"
AUTOGEN_EOF
      fi
      ;;

    newapi)
      if [ ! -f "$dir/docker-compose.yml" ]; then
        print_info "生成默认 docker-compose.yml ..."
        write_secret_file "$dir/docker-compose.yml" <<AUTOGEN_EOF
# NewAPI Docker Compose (auto-generated by server-manager)
# 仓库: https://github.com/QuantumNous/new-api
services:
  new-api:
    image: calciumion/new-api:latest
    container_name: new-api
    restart: always
    networks:
      - default
      - postgres-net
    ports:
      - "3000:3000"
    environment:
      TZ: Asia/Shanghai
      SQL_DSN: "postgres://${pg_user_url}:${pg_pass_url}@${PG_CONTAINER}:5432/newapi?sslmode=disable"
    volumes:
      - ./data:/data

networks:
  postgres-net:
    external: true
    name: ${PG_NETWORK}
AUTOGEN_EOF
      fi
      ;;

    metapi)
      if [ ! -f "$dir/docker-compose.yml" ]; then
        # MetaPI 没有公开镜像，必须由使用者提供，否则会生成一份永远起不来的配置。
        local metapi_image=""
        echo ""
        print_info "MetaPI 需要指定自建镜像（例如 registry.example.com/metapi:latest）。"
        metapi_image=$(_trim "$(prompt_line "MetaPI 镜像地址: " "${METAPI_IMAGE:-}")")
        if [ -z "$metapi_image" ]; then
          print_error "未提供 MetaPI 镜像地址，已中止生成配置。"
          print_info "可通过环境变量预设: METAPI_IMAGE=registry.example.com/metapi:latest"
          return 1
        fi
        print_info "生成默认 docker-compose.yml ..."
        cat > "$dir/docker-compose.yml" <<AUTOGEN_EOF
# MetaPI Docker Compose (auto-generated by server-manager)
services:
  metapi:
    image: ${metapi_image}
    container_name: metapi
    restart: unless-stopped
    networks:
      - default
      - postgres-net
    ports:
      - "8000:8000"
    environment:
      TZ: Asia/Shanghai
    env_file:
      - .env
    volumes:
      - ./data:/data

networks:
  postgres-net:
    external: true
    name: ${PG_NETWORK}
AUTOGEN_EOF
      fi
      if [ ! -f "$dir/.env" ]; then
        print_info "生成默认 .env ..."
        write_secret_file "$dir/.env" <<AUTOGEN_EOF
# MetaPI Environment (auto-generated by server-manager)
DB_DIALECT=postgres
DB_DSN=host=${PG_CONTAINER} port=5432 user=${pg_user_dsn} password=${pg_pass_dsn} dbname=metapi sslmode=disable
AUTOGEN_EOF
      fi
      ;;

    cliproxy)
      if [ ! -f "$dir/docker-compose.yml" ]; then
        print_info "生成默认 docker-compose.yml ..."
        cat > "$dir/docker-compose.yml" <<'AUTOGEN_EOF'
# CLIProxy Docker Compose (auto-generated by server-manager)
services:
  cliproxy:
    image: eceasy/cli-proxy-api:latest
    container_name: cliproxy
    restart: unless-stopped
    networks:
      - default
      - postgres-net
      - axonhub-net
    ports:
      - "8977:8977"
    volumes:
      - ./config.yaml:/CLIProxyAPI/config.yaml
      - ./auths:/root/.cli-proxy-api
      - ./logs:/CLIProxyAPI/logs
    environment:
      TZ: Asia/Shanghai

networks:
  postgres-net:
    external: true
    name: postgres_default
  axonhub-net:
    external: true
    name: axonhub_default
AUTOGEN_EOF
      fi
      if [ ! -f "$dir/config.yaml" ]; then
        print_info "生成默认 config.yaml (最小配置) ..."
        cat > "$dir/config.yaml" <<'AUTOGEN_EOF'
# CLIProxy Configuration (auto-generated by server-manager)
host: ''
port: 8977
tls:
  enable: false
  cert: ''
  key: ''

remote-management:
  allow-remote: true
  secret-key: ""
  disable-control-panel: false

auth-dir: '~/.cli-proxy-api'

api-keys: []

debug: false
incognito-browser: true

request-retry: 3
max-retry-credentials: 0
max-retry-interval: 30

routing:
  strategy: 'round-robin'

ws-auth: false
enable-gemini-cli-endpoint: false

usage-statistics-enabled: true
force-model-prefix: false

quota-exceeded:
  switch-project: true
  switch-preview-model: true
  antigravity-credits: true

logging-to-file: false
logs-max-total-size-mb: 0
error-logs-max-files: 10

channels: {}
AUTOGEN_EOF
      fi
      mkdir -p "$dir/auths" "$dir/logs"
      ;;

    axonhub)
      # DSN 会被嵌进 YAML 双引号字符串：密码里的 " 若不转义会直接截断标量，
      # 生成一份无法解析的 compose 文件。config.yml 由 AxonHub 自己读取，
      # 不经过 Compose 插值，因此只需要 YAML 转义。
      local axon_dsn axon_dsn_yaml axon_dsn_compose
      axon_dsn="host=${PG_CONTAINER} port=5432 user=${pg_user_dsn} password=${pg_pass_dsn} dbname=axonhub sslmode=disable"
      axon_dsn_yaml=$(yaml_dquote "$axon_dsn")
      axon_dsn_compose=$(compose_escape "$axon_dsn_yaml")

      if [ ! -f "$dir/docker-compose.yml" ]; then
        print_info "生成默认 docker-compose.yml ..."
        write_secret_file "$dir/docker-compose.yml" <<AUTOGEN_EOF
# AxonHub Docker Compose (auto-generated by server-manager)
services:
  axonhub:
    image: looplj/axonhub:latest
    container_name: axonhub
    restart: unless-stopped
    networks:
      - default
      - postgres-net
    environment:
      AXONHUB_DB_DIALECT: postgres
      AXONHUB_DB_DSN: "${axon_dsn_compose}"
      TZ: Asia/Shanghai
    ports:
      - "8090:8090"
    volumes:
      - ./config.yml:/app/config.yml:ro
      - ./data:/data
    healthcheck:
      test: ["CMD", "wget", "--no-verbose", "--tries=1", "--spider", "http://localhost:8090/health"]
      interval: 30s
      timeout: 10s
      retries: 3
      start_period: 40s

networks:
  postgres-net:
    external: true
    name: ${PG_NETWORK}
AUTOGEN_EOF
      fi
      if [ ! -f "$dir/config.yml" ]; then
        print_info "生成默认 config.yml ..."
        write_secret_file "$dir/config.yml" <<AUTOGEN_EOF
# AxonHub Configuration (auto-generated by server-manager)
server:
  host: "0.0.0.0"
  port: 8090
  name: "AxonHub"
  llm_request_timeout: "600s"
  cors:
    enabled: true
    allowed_origins:
      - "*"

db:
  dialect: "postgres"
  dsn: "${axon_dsn_yaml}"

cache:
  mode: "memory"

log:
  level: "info"
  encoding: "json"
  output: "stdio"

gc:
  cron: "0 2 * * *"
  vacuum_enabled: true
  vacuum_full: false
AUTOGEN_EOF
      fi
      ;;

    sub2api)
      if [ ! -f "$dir/docker-compose.yml" ]; then
        print_info "生成官方兼容的本地目录版 docker-compose.yml ..."
        cat > "$dir/docker-compose.yml" <<'AUTOGEN_EOF'
# Sub2API Docker Compose (auto-generated by server-manager)
# 仓库: https://github.com/Wei-Shaw/sub2api
# 数据使用本地目录，便于备份和迁移。
services:
  sub2api:
    image: ${SUB2API_IMAGE:-weishaw/sub2api:latest}
    container_name: sub2api
    restart: unless-stopped
    ulimits:
      nofile:
        soft: 100000
        hard: 100000
    ports:
      - "${BIND_HOST:-0.0.0.0}:${SERVER_PORT:-8080}:8080"
    volumes:
      - ./data:/app/data:Z
    environment:
      - AUTO_SETUP=true
      - SERVER_HOST=0.0.0.0
      - SERVER_PORT=8080
      - SERVER_MODE=${SERVER_MODE:-release}
      - ENABLE_SERVER_TIMING=${ENABLE_SERVER_TIMING:-false}
      - RUN_MODE=${RUN_MODE:-standard}
      - UPDATE_GITHUB_TOKEN=${UPDATE_GITHUB_TOKEN:-}
      - DATABASE_HOST=postgres
      - DATABASE_PORT=5432
      - DATABASE_USER=${POSTGRES_USER:-sub2api}
      - DATABASE_PASSWORD=${POSTGRES_PASSWORD:?POSTGRES_PASSWORD is required}
      - DATABASE_DBNAME=${POSTGRES_DB:-sub2api}
      - DATABASE_SSLMODE=disable
      - DATABASE_MAX_OPEN_CONNS=${DATABASE_MAX_OPEN_CONNS:-50}
      - DATABASE_MAX_IDLE_CONNS=${DATABASE_MAX_IDLE_CONNS:-10}
      - DATABASE_CONN_MAX_LIFETIME_MINUTES=${DATABASE_CONN_MAX_LIFETIME_MINUTES:-30}
      - DATABASE_CONN_MAX_IDLE_TIME_MINUTES=${DATABASE_CONN_MAX_IDLE_TIME_MINUTES:-5}
      - REDIS_HOST=redis
      - REDIS_PORT=6379
      - REDIS_USERNAME=${REDIS_USERNAME:-}
      - REDIS_PASSWORD=${REDIS_PASSWORD:-}
      - REDIS_DB=${REDIS_DB:-0}
      - REDIS_POOL_SIZE=${REDIS_POOL_SIZE:-1024}
      - REDIS_MIN_IDLE_CONNS=${REDIS_MIN_IDLE_CONNS:-10}
      - REDIS_ENABLE_TLS=${REDIS_ENABLE_TLS:-false}
      - ADMIN_EMAIL=${ADMIN_EMAIL:-admin@sub2api.local}
      - ADMIN_PASSWORD=${ADMIN_PASSWORD:-}
      - JWT_SECRET=${JWT_SECRET:-}
      - JWT_EXPIRE_HOUR=${JWT_EXPIRE_HOUR:-24}
      - SETUP_MIGRATION_TIMEOUT_SECONDS=${SETUP_MIGRATION_TIMEOUT_SECONDS:-0}
      - TOTP_ENCRYPTION_KEY=${TOTP_ENCRYPTION_KEY:-}
      - TZ=${TZ:-Asia/Shanghai}
      - GEMINI_OAUTH_CLIENT_ID=${GEMINI_OAUTH_CLIENT_ID:-}
      - GEMINI_OAUTH_CLIENT_SECRET=${GEMINI_OAUTH_CLIENT_SECRET:-}
      - GEMINI_OAUTH_SCOPES=${GEMINI_OAUTH_SCOPES:-}
      - GEMINI_QUOTA_POLICY=${GEMINI_QUOTA_POLICY:-}
      - SECURITY_URL_ALLOWLIST_ENABLED=${SECURITY_URL_ALLOWLIST_ENABLED:-false}
      - SECURITY_URL_ALLOWLIST_ALLOW_INSECURE_HTTP=${SECURITY_URL_ALLOWLIST_ALLOW_INSECURE_HTTP:-true}
      - SECURITY_URL_ALLOWLIST_ALLOW_PRIVATE_HOSTS=${SECURITY_URL_ALLOWLIST_ALLOW_PRIVATE_HOSTS:-true}
      - UPDATE_PROXY_URL=${UPDATE_PROXY_URL:-}
    depends_on:
      postgres:
        condition: service_healthy
      redis:
        condition: service_healthy
    networks:
      - sub2api-network
    healthcheck:
      test: ["CMD", "wget", "-q", "-T", "5", "-O", "/dev/null", "http://localhost:8080/health"]
      interval: 30s
      timeout: 10s
      retries: 3
      start_period: 30s

  postgres:
    image: postgres:18-alpine
    container_name: sub2api-postgres
    restart: unless-stopped
    ulimits:
      nofile:
        soft: 100000
        hard: 100000
    volumes:
      - ./postgres_data:/var/lib/postgresql/data:Z
    environment:
      - POSTGRES_USER=${POSTGRES_USER:-sub2api}
      - POSTGRES_PASSWORD=${POSTGRES_PASSWORD:?POSTGRES_PASSWORD is required}
      - POSTGRES_DB=${POSTGRES_DB:-sub2api}
      - PGDATA=/var/lib/postgresql/data
      - TZ=${TZ:-Asia/Shanghai}
    networks:
      - sub2api-network
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U ${POSTGRES_USER:-sub2api} -d ${POSTGRES_DB:-sub2api}"]
      interval: 10s
      timeout: 5s
      retries: 5
      start_period: 10s

  redis:
    image: redis:8-alpine
    container_name: sub2api-redis
    restart: unless-stopped
    ulimits:
      nofile:
        soft: 100000
        hard: 100000
    volumes:
      - ./redis_data:/data:Z
    command: >
      sh -c '
        redis-server \
        --save 60 1 \
        --appendonly yes \
        --appendfsync everysec \
        ${REDIS_PASSWORD:+--requirepass "$REDIS_PASSWORD"}'
    environment:
      - TZ=${TZ:-Asia/Shanghai}
      - REDISCLI_AUTH=${REDIS_PASSWORD:-}
    networks:
      - sub2api-network
    healthcheck:
      test: ["CMD", "redis-cli", "ping"]
      interval: 10s
      timeout: 5s
      retries: 5
      start_period: 5s

networks:
  sub2api-network:
    driver: bridge
AUTOGEN_EOF
      fi

      if [ ! -f "$dir/.env" ]; then
        print_info "生成 Sub2API 安全凭据和 .env ..."
        local server_port bind_host admin_email admin_password sub2api_image
        local postgres_password redis_password jwt_secret totp_encryption_key

        bind_host="${SUB2API_BIND_HOST:-0.0.0.0}"
        if ! valid_ipv4 "$bind_host"; then
          print_warning "SUB2API_BIND_HOST=$bind_host 不是有效 IPv4 地址，已改用 0.0.0.0。"
          bind_host="0.0.0.0"
        fi
        server_port="${SUB2API_PORT:-}"
        if [ -n "$server_port" ]; then
          if ! [[ "$server_port" =~ ^[0-9]+$ ]] || [ "$server_port" -lt 1 ] || [ "$server_port" -gt 65535 ]; then
            print_warning "SUB2API_PORT=$server_port 无效，将自动选择空闲端口。"
            server_port=""
          elif tcp_port_in_use "$server_port"; then
            print_warning "SUB2API_PORT=$server_port 已被占用，将自动选择空闲端口。"
            server_port=""
          fi
        fi
        if [ -z "$server_port" ]; then
          server_port=$(find_available_tcp_port 8080 8999) || {
            print_error "8080-8999 范围内没有可用端口。"
            return 1
          }
        fi

        admin_email="${SUB2API_ADMIN_EMAIL:-admin@sub2api.local}"
        if ! [[ "$admin_email" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+$ ]]; then
          print_warning "SUB2API_ADMIN_EMAIL 格式无效，已改用 admin@sub2api.local。"
          admin_email="admin@sub2api.local"
        fi
        admin_password="${SUB2API_ADMIN_PASSWORD:-$(_random_secret)}"
        if [ "${#admin_password}" -lt 8 ] || ! [[ "$admin_password" =~ ^[A-Za-z0-9._~!@%+=,:-]+$ ]]; then
          print_warning "SUB2API_ADMIN_PASSWORD 过短或含 .env 不安全字符，已改用随机密码。"
          admin_password=$(_random_secret)
        fi
        sub2api_image="${SUB2API_IMAGE:-weishaw/sub2api:latest}"
        if ! [[ "$sub2api_image" =~ ^[A-Za-z0-9._/@:-]+$ ]]; then
          print_warning "SUB2API_IMAGE 格式无效，已改用 weishaw/sub2api:latest。"
          sub2api_image="weishaw/sub2api:latest"
        fi

        postgres_password=$(_random_secret)
        redis_password=$(_random_secret)
        jwt_secret=$(_random_secret)
        totp_encryption_key=$(_random_secret)

        write_secret_file "$dir/.env" <<AUTOGEN_EOF
# Sub2API Environment (auto-generated by server-manager)
SUB2API_IMAGE=${sub2api_image}
BIND_HOST=${bind_host}
SERVER_PORT=${server_port}
SERVER_MODE=release
ENABLE_SERVER_TIMING=false
RUN_MODE=standard
UPDATE_GITHUB_TOKEN=

POSTGRES_USER=sub2api
POSTGRES_PASSWORD=${postgres_password}
POSTGRES_DB=sub2api
DATABASE_MAX_OPEN_CONNS=50
DATABASE_MAX_IDLE_CONNS=10
DATABASE_CONN_MAX_LIFETIME_MINUTES=30
DATABASE_CONN_MAX_IDLE_TIME_MINUTES=5

REDIS_USERNAME=
REDIS_PASSWORD=${redis_password}
REDIS_DB=0
REDIS_POOL_SIZE=1024
REDIS_MIN_IDLE_CONNS=10
REDIS_ENABLE_TLS=false

ADMIN_EMAIL=${admin_email}
ADMIN_PASSWORD=${admin_password}
JWT_SECRET=${jwt_secret}
JWT_EXPIRE_HOUR=24
SETUP_MIGRATION_TIMEOUT_SECONDS=0
TOTP_ENCRYPTION_KEY=${totp_encryption_key}

TZ=Asia/Shanghai
GEMINI_OAUTH_CLIENT_ID=
GEMINI_OAUTH_CLIENT_SECRET=
GEMINI_OAUTH_SCOPES=
GEMINI_QUOTA_POLICY=
SECURITY_URL_ALLOWLIST_ENABLED=false
SECURITY_URL_ALLOWLIST_ALLOW_INSECURE_HTTP=true
SECURITY_URL_ALLOWLIST_ALLOW_PRIVATE_HOSTS=true
UPDATE_PROXY_URL=
AUTOGEN_EOF
        print_success "已生成 .env，Web 端口为 ${server_port}。"
      fi

      mkdir -p "$dir/data" "$dir/postgres_data" "$dir/redis_data"
      ;;

    9router)
      if [ ! -f "$dir/docker-compose.yml" ]; then
        print_info "生成默认 docker-compose.yml ..."
        cat > "$dir/docker-compose.yml" <<'AUTOGEN_EOF'
# 9Router Docker Compose (auto-generated by server-manager)
# 仓库: https://github.com/decolua/9router
services:
  9router:
    image: decolua/9router:latest
    container_name: 9router
    restart: unless-stopped
    env_file:
      - .env
    ports:
      - "20128:20128"
    volumes:
      - ./data:/app/data
      - ./usage:/root/.9router
      - ./logs:/app/logs
AUTOGEN_EOF
      fi
      if [ ! -f "$dir/.env" ]; then
        print_info "生成默认 .env ..."
        local initial_password jwt_secret api_key_secret machine_id_salt
        initial_password=$(_random_secret)
        jwt_secret=$(_random_secret)
        api_key_secret=$(_random_secret)
        machine_id_salt=$(_random_secret)
        write_secret_file "$dir/.env" <<AUTOGEN_EOF
# 9Router Environment (auto-generated by server-manager)
PORT=20128
HOSTNAME=0.0.0.0
LOCAL_URL=http://127.0.0.1:20128
PUBLIC_BASE_URL=
APP_URL=
DATA_DIR=/app/data
NODE_ENV=production
INITIAL_PASSWORD=${initial_password}
JWT_SECRET=${jwt_secret}
API_KEY_SECRET=${api_key_secret}
MACHINE_ID_SALT=${machine_id_salt}
# 互联网暴露部署建议改为 true，并在客户端使用 Bearer API key 访问 /v1/*
REQUIRE_API_KEY=false
# HTTPS 反向代理后可改为 true
AUTH_COOKIE_SECURE=false
AUTOGEN_EOF
      fi
      mkdir -p "$dir/data" "$dir/usage" "$dir/logs"
      ;;

    litellm)
      if [ ! -f "$dir/docker-compose.yml" ]; then
        print_info "生成默认 docker-compose.yml ..."
        cat > "$dir/docker-compose.yml" <<AUTOGEN_EOF
# LiteLLM Docker Compose (auto-generated by server-manager)
# 仓库: https://github.com/BerriAI/litellm
services:
  litellm:
    image: docker.litellm.ai/berriai/litellm:main-stable
    container_name: litellm
    restart: unless-stopped
    networks:
      - default
      - postgres-net
    env_file:
      - .env
    ports:
      - "4000:4000"
    volumes:
      - ./config.yaml:/app/config.yaml
    command:
      - "--config=/app/config.yaml"
      - "--port=4000"
      - "--host=0.0.0.0"
    healthcheck:
      test: ["CMD-SHELL", "python3 -c \"import urllib.request; urllib.request.urlopen('http://localhost:4000/health/liveliness')\""]
      interval: 30s
      timeout: 10s
      retries: 3
      start_period: 40s

networks:
  postgres-net:
    external: true
    name: ${PG_NETWORK}
AUTOGEN_EOF
      fi
      if [ ! -f "$dir/.env" ]; then
        print_info "生成默认 .env ..."
        local master_key salt_key
        master_key="sk-$(_random_secret)"
        salt_key=$(_random_secret)
        write_secret_file "$dir/.env" <<AUTOGEN_EOF
# LiteLLM Environment (auto-generated by server-manager)
LITELLM_MASTER_KEY=${master_key}
LITELLM_SALT_KEY=${salt_key}
DATABASE_URL=postgresql://${pg_user_url}:${pg_pass_url}@${PG_CONTAINER}:5432/litellm
LOCAL_URL=http://127.0.0.1:4000
PUBLIC_BASE_URL=
APP_URL=
STORE_MODEL_IN_DB=True
UI_USERNAME=admin
UI_PASSWORD=${master_key}
TZ=Asia/Shanghai
AUTOGEN_EOF
      fi
      if [ ! -f "$dir/config.yaml" ]; then
        print_info "生成默认 config.yaml ..."
        cat > "$dir/config.yaml" <<'AUTOGEN_EOF'
# LiteLLM Configuration (auto-generated by server-manager)
model_list: []

general_settings:
  store_model_in_db: true
AUTOGEN_EOF
      fi
      ;;
  esac
  return 0
}

# ===== Access Info =====

print_service_access() {
  local name="$1" dir="$2" display="$3"

  if ! is_installed "$dir"; then
    print_error "$display 未安装。"
    return 1
  fi

  local lan_ip public_ip
  lan_ip=$(detect_lan_ip)
  public_ip=$(detect_public_ip)

  print_header "$display 访问信息"
  echo "  安装目录: $dir"
  echo "  管理命令: cd $dir && ${COMPOSE_CMD:-docker compose} ps"

  case "$name" in
    postgres)
      echo "  容器名称: $PG_CONTAINER"
      [ -n "$lan_ip" ] && echo "  数据库局域网地址: $lan_ip:5432"
      [ -n "$public_ip" ] && echo "  数据库公网地址: $public_ip:5432"
      echo "  凭据文件: $PG_CONF_FILE"
      ;;
    newapi)
      print_access_info "3000" "$lan_ip" "$public_ip"
      echo "  数据目录: $dir/data"
      ;;
    metapi)
      print_access_info "8000" "$lan_ip" "$public_ip"
      echo "  环境文件: $dir/.env"
      ;;
    cliproxy)
      print_access_info "8977" "$lan_ip" "$public_ip"
      echo "  配置文件: $dir/config.yaml"
      echo "  授权目录: $dir/auths"
      ;;
    axonhub)
      print_access_info "8090" "$lan_ip" "$public_ip"
      echo "  配置文件: $dir/config.yml"
      echo "  日志保留: ${AXONHUB_RETENTION_DAYS} 天（请求日志 / 用量日志）"
      ;;
    sub2api)
      local server_port admin_email admin_password
      server_port=$(env_value "$dir/.env" "SERVER_PORT")
      admin_email=$(env_value "$dir/.env" "ADMIN_EMAIL")
      admin_password=$(env_value "$dir/.env" "ADMIN_PASSWORD")
      print_access_info "${server_port:-8080}" "$lan_ip" "$public_ip"
      echo "  环境文件: $dir/.env"
      echo "  数据目录: $dir/data"
      echo "  管理员邮箱: ${admin_email:-admin@sub2api.local}"
      [ -n "$admin_password" ] && echo "  管理员密码: $admin_password"
      ;;
    9router)
      local initial_password port_9router
      port_9router=$(env_value "$dir/.env" "PORT")
      initial_password=$(env_value "$dir/.env" "INITIAL_PASSWORD")
      print_access_info "${port_9router:-20128}" "$lan_ip" "$public_ip" "9router" "9router_default"
      echo "  环境文件: $dir/.env"
      [ -n "$initial_password" ] && echo "  首次登录密码: $initial_password"
      ;;
    litellm)
      local master_key ui_username ui_password
      master_key=$(env_value "$dir/.env" "LITELLM_MASTER_KEY")
      ui_username=$(env_value "$dir/.env" "UI_USERNAME")
      ui_password=$(env_value "$dir/.env" "UI_PASSWORD")
      print_access_info "4000" "$lan_ip" "$public_ip" "litellm" "litellm_default"
      echo "  配置文件: $dir/config.yaml"
      echo "  环境文件: $dir/.env"
      echo "  管理员账号: ${ui_username:-admin}"
      if [ -n "$ui_password" ] && [ "$ui_password" = "$master_key" ]; then
        echo "  管理员密码 / Master Key: $ui_password"
      else
        [ -n "$ui_password" ] && echo "  管理员密码: $ui_password"
        [ -n "$master_key" ] && echo "  Master Key: $master_key"
      fi
      ;;
    *)
      local port
      port=$(service_primary_port "$name" "$dir")
      [ -n "$port" ] && print_access_info "$port" "$lan_ip" "$public_ip"
      ;;
  esac
  return 0
}

# ===== NewAPI Frontend Build =====
# 函数体使用子 shell，避免内部 cd 和临时目录删除污染主流程工作目录。
_update_newapi_frontend() (
  print_header "构建 NewAPI 前端"

  local src_dir="/root/newapi-frontend-src"
  local nginx_dir="/var/www/newapi-dist"

  if ! command -v git >/dev/null 2>&1; then
    print_error "未安装 git，无法拉取 NewAPI 源码。"
    exit 1
  fi

  if [ ! -d "$nginx_dir" ]; then
    print_error "Nginx 静态文件目录 $nginx_dir 不存在，跳过前端部署。"
    exit 1
  fi

  # 检查磁盘空间（bun install + 构建至少需要 1GB 临时空间）
  local avail_mb
  avail_mb=$(_free_mb /)
  [[ "$avail_mb" =~ ^[0-9]+$ ]] || avail_mb=0
  if [ "$avail_mb" -lt 1024 ]; then
    print_warning "磁盘剩余空间仅 ${avail_mb}MB，前端构建至少需要 1GB 空闲空间。"
    if confirm "是否执行 Docker 系统清理以释放空间？" "Y"; then
      print_info "清理 Docker 未使用的镜像、容器和构建缓存..."
      docker system prune -f || true
      avail_mb=$(_free_mb /)
      [[ "$avail_mb" =~ ^[0-9]+$ ]] || avail_mb=0
      if [ "$avail_mb" -lt 512 ]; then
        print_error "清理后磁盘空间仍不足 (${avail_mb}MB)，无法构建前端。"
        print_info "建议手动清理磁盘（如删除不需要的 Docker 镜像或旧日志）。"
        exit 1
      fi
      print_info "清理后可用空间: ${avail_mb}MB"
    elif [ "$avail_mb" -lt 512 ]; then
      print_error "磁盘空间严重不足 (${avail_mb}MB)，构建可能失败。"
      if ! confirm "仍然继续？" "N"; then
        exit 1
      fi
    fi
  fi

  # 确保 bun 可用
  if ! command -v bun >/dev/null 2>&1; then
    print_info "正在安装 bun..."
    if command -v npm >/dev/null 2>&1; then
      if ! npm install -g bun; then
        print_error "通过 npm 安装 bun 失败。"
        exit 1
      fi
    else
      print_info "npm 不可用，使用官方安装脚本..."
      if ! curl -fsSL https://bun.sh/install | bash; then
        print_error "bun 安装失败。"
        exit 1
      fi
      export PATH="$HOME/.bun/bin:$PATH"
      if ! command -v bun >/dev/null 2>&1; then
        print_error "bun 安装后仍不可用。"
        exit 1
      fi
    fi
  fi

  # 清理旧 node_modules 释放空间
  if [ -d "$src_dir/web/node_modules" ]; then
    print_info "清理旧依赖缓存..."
    rm -rf "$src_dir/web/node_modules" 2>/dev/null || true
  fi

  # 获取 NewAPI 源码
  if [ -d "$src_dir/.git" ]; then
    print_info "拉取最新 NewAPI 源码..."
    if ! ( cd "$src_dir" && git pull --ff-only ); then
      print_warning "拉取失败，重新克隆..."
      rm -rf "$src_dir"
      if ! git clone --depth=1 https://github.com/QuantumNous/new-api.git "$src_dir"; then
        print_error "克隆 NewAPI 源码失败。"
        exit 1
      fi
    fi
  else
    print_info "克隆 NewAPI 源码..."
    rm -rf "$src_dir"
    if ! git clone --depth=1 https://github.com/QuantumNous/new-api.git "$src_dir"; then
      print_error "克隆 NewAPI 源码失败。"
      exit 1
    fi
  fi

  if [ ! -d "$src_dir/web" ]; then
    print_error "源码中未找到 web 前端目录。"
    exit 1
  fi

  # 构建失败时统一清理依赖目录，避免残留占用磁盘。
  _cleanup_frontend_deps() {
    rm -rf "$src_dir/web/node_modules" "$src_dir/web/default/node_modules" \
           "$src_dir/web/classic/node_modules" 2>/dev/null || true
  }

  cd "$src_dir/web"
  print_info "安装前端依赖（跳过缓存以节省空间）..."
  if ! bun install --no-cache; then
    print_error "bun install 失败。"
    _cleanup_frontend_deps
    exit 1
  fi

  local classic_dir="$src_dir/web/classic"
  if [ ! -d "$classic_dir" ]; then
    print_error "源码中未找到 web/classic 构建目录。"
    _cleanup_frontend_deps
    exit 1
  fi

  # 应用自定义补丁（Mirage 幻境主页 + AIPlanHub 路由 + 导航）
  print_info "应用自定义补丁..."

  # 1. 替换 Home 页面为 Design1（Mirage 幻境赛博风格）
  #    Design1.jsx 从本地项目嵌入脚本中读取，若不存在则使用默认
  if [ ! -f "$classic_dir/src/pages/Home/Design1.jsx" ]; then
    print_warning "未找到 Design1.jsx 自定义主页，使用默认主页。"
  fi

  # 2. 创建 AIPlanHub 页面
  mkdir -p "$classic_dir/src/pages/AIPlanHub"
  cat > "$classic_dir/src/pages/AIPlanHub/index.jsx" << 'AIPEOF'
import React, { useEffect, useMemo, useState } from 'react';
const AIPlanHub = () => {
  const [isDark, setIsDark] = useState(false);
  useEffect(() => {
    const syncTheme = () => setIsDark(document.documentElement.classList.contains('dark'));
    syncTheme();
    const observer = new MutationObserver(syncTheme);
    observer.observe(document.documentElement, { attributes: true, attributeFilter: ['class'] });
    return () => observer.disconnect();
  }, []);
  const iframeSrc = useMemo(() => '/aiplanhub/?theme=' + (isDark ? 'dark' : 'light') + '&embed=1', [isDark]);
  return (
    <div style={{width:'100%',height:'100%',display:'flex',flexDirection:'column',overflow:'hidden',paddingTop:8,paddingBottom:12,boxSizing:'border-box',background:'var(--semi-color-bg-0)'}}>
      <iframe key={iframeSrc} src={iframeSrc} title='AI 订阅方案对比' style={{flex:1,border:'none',width:'100%',height:'100%',borderRadius:12,background:isDark?'#0A0E1A':'#F8FAFC'}} allow='clipboard-write' />
    </div>
  );
};
export default AIPlanHub;
AIPEOF

  # 3. 修改 App.jsx 添加路由
  if ! grep -q "AIPlanHub" "$classic_dir/src/App.jsx"; then
    sed -i "s|import SetupCheck from './components/layout/SetupCheck';|import SetupCheck from './components/layout/SetupCheck';\nimport AIPlanHub from './pages/AIPlanHub';|" "$classic_dir/src/App.jsx"
    sed -i "s|<Route path='/about' element={<|<Route path='/aiplanhub' element={<AIPlanHub />} />\n        <Route path='/about' element={<|" "$classic_dir/src/App.jsx"
    # 必须检查路由本身：只查 AIPlanHub 的话，import 那条 sed 成功就会掩盖 Route 失败。
    grep -q "'/aiplanhub'" "$classic_dir/src/App.jsx" \
      || print_warning "App.jsx 路由补丁未生效（上游结构可能已变更），AIPlanHub 页面将无法访问。"
  fi

  # 4. 修改 useNavigation.js 添加导航
  if ! grep -q "aiplanhub" "$classic_dir/src/hooks/common/useNavigation.js"; then
    sed -i "s|text: t('模型广场'),|text: t('模型广场'),\n      },\n      {\n        text: '⚡ AI 订阅方案对比',\n        itemKey: 'aiplanhub',\n        to: '/aiplanhub',|" "$classic_dir/src/hooks/common/useNavigation.js"
    sed -i "s|if (link.itemKey === 'docs') {|if (link.itemKey === 'aiplanhub' || link.itemKey === 'recharge') {\n        return true;\n      }\n      if (link.itemKey === 'docs') {|" "$classic_dir/src/hooks/common/useNavigation.js"
    grep -q "aiplanhub" "$classic_dir/src/hooks/common/useNavigation.js" \
      || print_warning "useNavigation.js 导航补丁未生效（上游结构可能已变更）。"
  fi

  # 5. 修改 PageLayout.jsx 隐藏页脚
  if ! grep -q "aiplanhub" "$classic_dir/src/components/layout/PageLayout.jsx"; then
    sed -i "s|cardProPages.includes(location.pathname);|cardProPages.includes(location.pathname) || location.pathname === '/aiplanhub';|" "$classic_dir/src/components/layout/PageLayout.jsx"
  fi

  cd "$classic_dir"
  print_info "构建前端（classic 工作区）..."
  if ! DISABLE_ESLINT_PLUGIN=true bun run build; then
    print_error "前端构建失败。"
    cd /
    _cleanup_frontend_deps
    exit 1
  fi

  if [ ! -d "dist" ]; then
    print_error "构建产物 dist 目录不存在。"
    cd /
    _cleanup_frontend_deps
    exit 1
  fi

  # 先把产物复制到同目录下的暂存区：磁盘满或权限不足会在这一步失败，
  # 此时线上目录尚未删除，站点保持可用。确认复制成功后再替换。
  print_info "部署前端到 $nginx_dir ..."
  local stage="${nginx_dir%/}.stage.$$"
  rm -rf "$stage"
  if ! mkdir -p "$stage" || ! cp -R dist/. "$stage/"; then
    print_error "前端产物暂存失败（磁盘空间或权限不足），线上文件未改动。"
    rm -rf "$stage"
    cd /
    _cleanup_frontend_deps
    exit 1
  fi

  rm -rf "$nginx_dir/assets" "$nginx_dir/static" "$nginx_dir/index.html" "$nginx_dir/vite.svg" 2>/dev/null || true
  if ! cp -R "$stage/." "$nginx_dir/"; then
    print_error "部署前端失败，产物保留在 $stage 可手动复制。"
    cd /
    _cleanup_frontend_deps
    exit 1
  fi
  rm -rf "$stage"

  # 构建完成后清理临时文件，释放磁盘空间。先退出源码目录再删除，避免工作目录失效。
  cd /
  print_info "清理构建临时文件..."
  rm -rf "$src_dir" 2>/dev/null || true
  rm -rf "$HOME/.bun/install/cache" 2>/dev/null || true

  print_success "NewAPI 前端已构建并部署到 $nginx_dir"
  print_info "浏览器可能需要强制刷新 (Cmd+Shift+R) 才能看到最新版本。"
  exit 0
)

# 前端构建是重量级副作用：克隆源码、bun install、必要时还会 docker system prune。
# 因此故意不走 confirm——否则 `-y update newapi`（例如 cron 里的 `-y update all`）
# 会把这一整套动作静默带上。只认交互式确认或显式的 NEWAPI_BUILD_FRONTEND=1。
_maybe_build_newapi_frontend() {
  if [ "${NEWAPI_BUILD_FRONTEND:-}" = "1" ]; then
    _update_newapi_frontend || true
    return 0
  fi

  if [ "$TTY_AVAILABLE" != "true" ]; then
    print_info "已跳过前端构建（非交互）。需要构建请设置 NEWAPI_BUILD_FRONTEND=1。"
    return 0
  fi

  echo ""
  local reply=""
  read -r -p "  是否同时构建并部署最新前端（到 /var/www/newapi-dist）？[y/N]: " reply < /dev/tty || reply=""
  case "$reply" in
    [Yy]|[Yy][Ee][Ss]) _update_newapi_frontend || true ;;
    *)                 print_info "已跳过前端构建。" ;;
  esac
  return 0
}

# ===== Install / Update / Start / Stop / Restart / Status / Logs / Backup / Uninstall =====

do_install() {
  local name="$1" dir="$2" display="$3"
  print_header "安装 $display ($name)"
  require_compose || return 1

  if is_installed "$dir"; then
    print_warning "$display 已安装。如需重新安装请先卸载。"
    return 0
  fi

  if [ ! -d "$dir" ]; then
    print_info "目录 $dir 不存在，正在创建..."
    if ! mkdir -p "$dir" 2>/dev/null; then
      print_error "无法创建目录 ${dir}（权限不足或路径无效），安装中止。"
      return 1
    fi
  fi

  # 对于依赖共享 PG 的服务，先确保 PG 可用
  case "$name" in
    newapi|metapi|axonhub|litellm)
      ensure_pg_installed || print_warning "PostgreSQL 未就绪，$display 可能无法正常启动。"
      ;;
  esac

  if ! generate_default_configs "$name" "$dir"; then
    print_error "无法生成默认配置，安装中止。"
    return 1
  fi

  if [ ! -f "$dir/docker-compose.yml" ]; then
    print_error "未找到 $dir/docker-compose.yml，请手动部署配置文件后再安装。"
    return 1
  fi

  # PG 可用时自动创建所需数据库
  local db_info db_type
  db_info=$(detect_db_type "$dir/docker-compose.yml" 2>/dev/null || echo "none")
  db_type=$(echo "$db_info" | cut -d'|' -f1)
  if [ "$db_type" = "postgres" ] && pg_available; then
    ensure_all_pg_databases "$dir"
  fi

  print_info "启动 $display..."
  if start_and_verify "$dir" "$display" && verify_service_ready "$name" "$dir" "$display"; then
    run_post_start_hooks "$name" "$dir"
    print_success "$display 安装完成。"
    print_service_access "$name" "$dir" "$display"
    return 0
  fi

  print_error "$display 安装失败，请检查上面的日志排查问题。"
  return 1
}

do_update() {
  local name="$1" dir="$2" display="$3"
  print_header "更新 $display ($name)"
  require_compose || return 1

  if ! is_installed "$dir"; then
    print_error "$display 未安装。"
    return 1
  fi

  # 检测旧版配置（内嵌 postgres）并提示迁移
  if [ "$name" = "newapi" ] && _is_legacy_compose "$dir/docker-compose.yml"; then
    print_warning "检测到旧版 NewAPI 配置（内嵌 PostgreSQL + 旧镜像标签）。"
    print_info "旧镜像 calciumion/new-api:fixed-quota 可能已不可用。"
    echo ""
    if confirm "是否迁移到新版共享 PostgreSQL 架构？" "Y"; then
      migrate_legacy_newapi "$dir"
      return $?
    fi
    print_info "继续使用旧配置，仅修正 NewAPI 镜像标签后尝试更新..."
  fi

  if [ "$name" = "newapi" ]; then
    _patch_newapi_image_to_latest "$dir" || true
  fi

  # 备份当前镜像以便启动失败时回退
  local bk_dir
  bk_dir=$(mktemp -d "/tmp/sm-rollback-${name}.XXXXXX")

  local compose_images
  compose_images=$(compose_in "$dir" config --images 2>/dev/null | sort -u || true)
  if [ -z "$compose_images" ]; then
    compose_images=$(grep 'image:' "$dir/docker-compose.yml" | sed 's/.*image:[[:space:]]*["'\'']\?//' | sed 's/["'\'']\?[[:space:]]*$//' || true)
  fi

  local has_backup=false img safe_name
  while IFS= read -r img; do
    [ -z "$img" ] && continue
    safe_name=$(echo "$img" | tr '/:' '__')
    if docker inspect "$img" --format '{{.Id}}' > "$bk_dir/$safe_name" 2>/dev/null; then
      docker tag "$img" "sm-rollback-${safe_name}" 2>/dev/null || true
      has_backup=true
    fi
  done <<< "$compose_images"

  print_info "拉取最新镜像..."
  if ! compose_in "$dir" pull; then
    print_error "拉取镜像失败。"
    echo ""
    if [ "$name" = "newapi" ]; then
      print_info "如果旧配置文件使用的是 calciumion/new-api:fixed-quota，该标签已不存在。"
      print_info "建议：回到主菜单选择 NewAPI -> 卸载（保留数据），然后重新安装。"
    fi
    rm -rf "$bk_dir" 2>/dev/null || true
    return 1
  fi

  print_info "重建容器..."
  if start_and_verify "$dir" "$display" && verify_service_ready "$name" "$dir" "$display"; then
    run_post_start_hooks "$name" "$dir"
    print_success "$display 已更新。"
    _clear_rollback_tags "$compose_images"
    rm -rf "$bk_dir" 2>/dev/null || true

    # NewAPI 额外步骤：构建前端
    if [ "$name" = "newapi" ]; then
      _maybe_build_newapi_frontend
    fi
    return 0
  fi

  print_error "$display 更新后启动失败，请检查上面的日志。"
  _rollback_after_failed_update "$name" "$dir" "$display" "$bk_dir" "$has_backup" "$compose_images"
  _clear_rollback_tags "$compose_images"
  rm -rf "$bk_dir" 2>/dev/null || true
  return 1
}

# 清理回退用的临时镜像标签。标签会一直引用旧镜像，不清理则每次更新都留下一份，
# 旧镜像无法被回收，磁盘占用持续增长。
_clear_rollback_tags() {
  local compose_images="$1" img safe_name
  while IFS= read -r img; do
    [ -z "$img" ] && continue
    safe_name=$(echo "$img" | tr '/:' '__')
    docker rmi "sm-rollback-${safe_name}" >/dev/null 2>&1 || true
  done <<< "$compose_images"
  return 0
}

_rollback_after_failed_update() {
  local name="$1" dir="$2" display="$3" bk_dir="$4" has_backup="$5" compose_images="$6"
  local img safe_name

  if [ "$has_backup" = "true" ]; then
    echo ""
    if ! confirm "是否回退到更新前的版本？" "Y"; then
      return 0
    fi
    print_info "正在回退镜像..."
    while IFS= read -r img; do
      [ -z "$img" ] && continue
      safe_name=$(echo "$img" | tr '/:' '__')
      if [ -f "$bk_dir/$safe_name" ]; then
        docker tag "sm-rollback-${safe_name}" "$img" 2>/dev/null || true
        docker rmi "sm-rollback-${safe_name}" 2>/dev/null || true
      fi
    done <<< "$compose_images"
    print_info "使用旧版本镜像重新启动..."
    if start_and_verify "$dir" "$display"; then
      print_success "已回退到旧版本。"
    else
      print_error "回退后启动仍然失败，可能需要手动排查。"
    fi
    return 0
  fi

  # 无备份（此前直接更新后故障），尝试从 Docker 缓存中同仓库的其他标签恢复
  [ -n "$compose_images" ] || return 0
  echo ""
  if ! confirm "是否尝试从 Docker 缓存恢复旧版本？" "Y"; then
    return 0
  fi

  print_info "正在从 Docker 缓存查找旧版本..."
  local restored_any=false repo current_id cached_ids cid
  while IFS= read -r img; do
    [ -z "$img" ] && continue
    repo="${img%:*}"
    current_id=$(docker inspect "$img" --format '{{.Id}}' 2>/dev/null || true)
    cached_ids=$(docker images "$repo" --format '{{.ID}}' 2>/dev/null || true)
    while IFS= read -r cid; do
      [ -z "$cid" ] && continue
      [ "$cid" = "$current_id" ] && continue
      if docker tag "$cid" "$img" 2>/dev/null; then
        print_info "已从 Docker 缓存恢复 $img"
        restored_any=true
        break
      fi
    done <<< "$cached_ids"
  done <<< "$compose_images"

  if [ "$restored_any" != "true" ]; then
    print_warning "Docker 缓存中未找到可用的旧版本镜像。"
    return 0
  fi

  print_info "使用缓存中的旧版本镜像重新启动..."
  if start_and_verify "$dir" "$display"; then
    print_success "已从缓存恢复旧版本。"
  else
    print_error "缓存恢复后启动仍然失败。"
  fi
  return 0
}

do_start() {
  local name="$1" dir="$2" display="$3"
  print_header "启动 $display ($name)"
  require_compose || return 1

  if ! is_installed "$dir"; then
    print_error "$display 未安装。"
    return 1
  fi

  if is_running "$dir"; then
    run_post_start_hooks "$name" "$dir"
    print_warning "$display 已在运行。"
    return 0
  fi

  if start_and_verify "$dir" "$display" && verify_service_ready "$name" "$dir" "$display"; then
    run_post_start_hooks "$name" "$dir"
    print_success "$display 已启动。"
    return 0
  fi

  print_error "$display 启动失败，请检查上面的日志排查问题。"
  return 1
}

do_restart() {
  local name="$1" dir="$2" display="$3"
  print_header "重启 $display ($name)"
  require_compose || return 1

  if ! is_installed "$dir"; then
    print_error "$display 未安装。"
    return 1
  fi

  compose_in "$dir" down 2>/dev/null || true
  sleep 1

  if start_and_verify "$dir" "$display" && verify_service_ready "$name" "$dir" "$display"; then
    run_post_start_hooks "$name" "$dir"
    print_success "$display 已重启。"
    return 0
  fi

  print_error "$display 重启失败，请检查上面的日志排查问题。"
  return 1
}

do_stop() {
  local name="$1" dir="$2" display="$3"
  print_header "停止 $display ($name)"
  require_compose || return 1

  if ! is_installed "$dir"; then
    print_error "$display 未安装。"
    return 1
  fi

  if ! compose_in "$dir" stop; then
    print_error "$display 停止失败。"
    return 1
  fi

  print_success "$display 已停止。"
  return 0
}

do_status() {
  local name="$1" dir="$2" display="$3"
  print_header "$display ($name) 状态"
  require_compose || return 1

  if ! is_installed "$dir"; then
    print_error "未安装 (找不到 $dir/docker-compose.yml)"
    return 1
  fi

  local state
  state=$(service_state "$dir")
  printf '  综合状态: %s%s%s\n\n' "$(state_color "$state")" "$(state_text "$state")" "$NC"

  compose_in "$dir" ps
  return 0
}

do_logs() {
  local name="$1" dir="$2" display="$3" tail_lines="${4:-100}"

  if ! [[ "$tail_lines" =~ ^[0-9]+$ ]]; then
    print_warning "日志行数 '$tail_lines' 无效，已改用默认值 100。"
    tail_lines=100
  fi

  print_header "$display ($name) 日志 (最近 ${tail_lines} 行)"
  require_compose || return 1

  if ! is_installed "$dir"; then
    print_error "$display 未安装。"
    return 1
  fi

  compose_in "$dir" logs --tail "$tail_lines"
  return 0
}

do_logs_follow() {
  local name="$1" dir="$2" display="$3"
  print_header "$display ($name) 实时日志（Ctrl-C 返回菜单）"
  require_compose || return 1

  if ! is_installed "$dir"; then
    print_error "$display 未安装。"
    return 1
  fi

  # 临时把 INT 交给子进程处理，Ctrl-C 只结束日志跟随而不退出脚本。
  trap ':' INT
  compose_in "$dir" logs -f --tail 50 || true
  trap '_on_interrupt' INT
  echo ""
  return 0
}

do_backup() {
  local name="$1" dir="$2" display="$3" items="$4"
  print_header "备份 $display ($name)"

  if [ ! -d "$dir" ]; then
    print_error "目录 $dir 不存在。"
    return 1
  fi

  local compose_file="$dir/docker-compose.yml"
  local db_info db_type db_dsn
  db_info=$(detect_db_type "$compose_file")
  db_type=$(echo "$db_info" | cut -d'|' -f1)
  db_dsn=$(echo "$db_info" | cut -d'|' -f2-)

  # 备份产物包含数据库全量导出和 .env 里的全部密钥，默认 umask 022 会生成
  # 0644 的归档，同机任何用户都能读走。整个备份过程强制 077。
  local old_umask rc=0
  old_umask=$(umask)
  umask 077

  case "$db_type" in
    postgres)
      print_info "检测到 PostgreSQL，使用 pg_dump 在线备份..."
      backup_postgres "$name" "$dir" "$display" "$items" "$db_dsn" || rc=$?
      ;;
    sqlite)
      print_info "检测到 SQLite，使用热备..."
      backup_sqlite "$name" "$dir" "$display" "$items" "$db_dsn" || rc=$?
      ;;
    *)
      backup_files "$name" "$dir" "$display" "$items" || rc=$?
      ;;
  esac

  umask "$old_umask"
  return "$rc"
}

# 列出配置里引用了共享 PostgreSQL 容器的已安装服务。
_pg_dependent_services() {
  local svc sname sdir out=""
  for svc in "${SERVICES[@]}"; do
    sname=$(svc_name "$svc")
    sdir=$(svc_dir "$svc")
    [ "$sname" = "postgres" ] && continue
    is_installed "$sdir" || continue
    if _service_config_content "$sdir" 2>/dev/null | grep -q "$PG_CONTAINER"; then
      out="${out}${out:+, }$(svc_display "$svc")"
    fi
  done
  printf '%s' "$out"
  return 0
}

do_uninstall() {
  local name="$1" dir="$2" display="$3"
  print_header "卸载 $display ($name)"
  require_compose || return 1

  if ! is_installed "$dir"; then
    print_error "$display 未安装。"
    return 1
  fi

  printf '%s警告: 即将停止并删除 %s 的所有容器和网络。%s\n' "$YELLOW" "$display" "$NC"
  if ! confirm "确认卸载容器？" "N"; then
    print_info "已取消卸载。"
    return 0
  fi

  # 共享 PostgreSQL 里装着其他服务的库，删数据目录等于连带销毁它们，必须点名提示。
  if [ "$name" = "postgres" ]; then
    local deps
    deps=$(_pg_dependent_services)
    if [ -n "$deps" ]; then
      print_warning "以下服务的数据库都在这个 PostgreSQL 实例中: ${deps}"
      print_warning "删除数据目录会同时销毁它们的全部数据，且无法恢复。"
    fi
  fi

  local remove_data="false"
  if confirm_danger "是否同时删除数据目录 ${dir}？（不可恢复）"; then
    remove_data="true"
  fi

  compose_in "$dir" down || print_warning "compose down 执行异常，继续后续清理。"

  local images
  images=$(compose_in "$dir" images -q 2>/dev/null | sort -u || true)
  if [ -n "$images" ]; then
    print_info "清理镜像（被其他容器使用的会被跳过）..."
    echo "$images" | xargs -r -n1 docker rmi 2>/dev/null || true
  fi

  if [ "$remove_data" = "true" ]; then
    # 服务定义损坏时 dir 可能是 "/" 或空值，这里只允许删除两级以上的绝对路径。
    local target="${dir%/}"
    case "$target" in
      /*/*) ;;
      *)
        print_error "拒绝删除高风险路径: '$dir'，请手动确认后删除。"
        return 1
        ;;
    esac
    rm -rf "${target:?}"
    print_success "$display 已完全卸载（含数据）。"
  else
    print_success "$display 容器已卸载，数据保留在 ${dir}。"
  fi
  return 0
}

# ===== Batch Operations =====

# 对所有已安装服务执行同一动作，并在结束时汇总结果。
run_for_all() {
  local action="$1"
  local svc n d dp it
  local ok=0 failed=0 skipped=0
  local failed_names=""

  for svc in "${SERVICES[@]}"; do
    n=$(svc_name "$svc"); d=$(svc_dir "$svc"); dp=$(svc_display "$svc"); it=$(svc_items "$svc")
    if ! is_installed "$d"; then
      skipped=$((skipped + 1))
      continue
    fi
    local rc=0
    case "$action" in
      start)   do_start   "$n" "$d" "$dp" || rc=$? ;;
      stop)    do_stop    "$n" "$d" "$dp" || rc=$? ;;
      restart) do_restart "$n" "$d" "$dp" || rc=$? ;;
      update)  do_update  "$n" "$d" "$dp" || rc=$? ;;
      backup)  do_backup  "$n" "$d" "$dp" "$it" || rc=$? ;;
    esac
    if [ "$rc" -eq 0 ]; then
      ok=$((ok + 1))
    else
      failed=$((failed + 1))
      failed_names="${failed_names}${failed_names:+, }${dp}"
    fi
  done

  case "$action" in
    start|restart) reconnect_networks ;;
  esac

  print_header "批量操作结果 ($action)"
  echo "  成功: $ok    失败: $failed    跳过（未安装）: $skipped"
  [ -n "$failed_names" ] && print_warning "失败的服务: $failed_names"
  return 0
}

show_all_status() {
  print_header "全部服务状态"
  echo ""
  local svc n d dp state
  for svc in "${SERVICES[@]}"; do
    n=$(svc_name "$svc"); d=$(svc_dir "$svc"); dp=$(svc_display "$svc")
    state=$(service_state "$d")
    printf '  %s %s%s%s\n' "$(pad_right "$dp" 14)" "$(state_color "$state")" "$(state_text "$state")" "$NC"
    if [ "$state" != "notinstalled" ] && [ -n "$COMPOSE_CMD" ]; then
      compose_in "$d" ps 2>/dev/null | sed 's/^/    /' || echo "    (无法获取状态)"
    fi
    echo ""
  done
  return 0
}

# ===== Menus =====

show_action_menu() {
  local name="$1" dir="$2" display="$3" items="$4"
  while true; do
    local state symbol
    state=$(service_state "$dir")
    symbol=$(state_symbol "$state")

    echo ""
    echo "=============================================="
    printf '    %s (%s)  %s%s %s%s\n' "$display" "$name" "$(state_color "$state")" "$symbol" "$(state_text "$state")" "$NC"
    echo "=============================================="
    echo "  1) 安装"
    echo "  2) 更新（拉取最新镜像并重建）"
    echo "  3) 启动"
    echo "  4) 重启"
    echo "  5) 停止"
    echo "  6) 查看状态"
    echo "  7) 查看日志（最近 100 行）"
    echo "  8) 备份"
    echo "  9) 卸载"
    echo "  f) 实时日志"
    echo "  i) 访问信息（地址 / 密钥）"
    echo "  0) 返回上级"
    echo ""

    local choice=""
    read -r -p "请选择操作: " choice < /dev/tty || choice="0"
    case "$choice" in
      1) do_install   "$name" "$dir" "$display" || true ;;
      2) do_update    "$name" "$dir" "$display" || true ;;
      3) do_start     "$name" "$dir" "$display" || true ;;
      4) do_restart   "$name" "$dir" "$display" || true ;;
      5) do_stop      "$name" "$dir" "$display" || true ;;
      6) do_status    "$name" "$dir" "$display" || true ;;
      7) do_logs      "$name" "$dir" "$display" || true ;;
      8) do_backup    "$name" "$dir" "$display" "$items" || true ;;
      9) do_uninstall "$name" "$dir" "$display" || true ;;
      f|F) do_logs_follow "$name" "$dir" "$display" || true; continue ;;
      i|I) print_service_access "$name" "$dir" "$display" || true ;;
      0|q|Q) return 0 ;;
      *) print_error "无效选择: $choice" ;;
    esac
    echo ""
    pause
  done
}

show_main_menu() {
  if [ "$TTY_AVAILABLE" != "true" ]; then
    print_error "当前环境没有可用的交互终端，无法进入菜单。"
    print_info "请改用命令行模式，例如: ${SCRIPT_NAME} list（完整用法见 --help）"
    exit 1
  fi

  while true; do
    echo ""
    echo "=============================================="
    echo "        服务器服务管理器  v${SCRIPT_VERSION}"
    echo "=============================================="
    if [ -n "$DOCKER_HINT" ]; then
      print_warning "$DOCKER_HINT"
    fi
    echo ""

    local i=1 svc sname sdir sdisplay sstate sport port_cell
    for svc in "${SERVICES[@]}"; do
      sname=$(svc_name "$svc")
      sdir=$(svc_dir "$svc")
      sdisplay=$(svc_display "$svc")
      sstate=$(service_state "$sdir")
      sport=$(service_primary_port "$sname" "$sdir")
      port_cell=""
      [ -n "$sport" ] && port_cell=":${sport}"
      printf '  %2d) %s %s%s %s%s %s %s\n' \
        "$i" \
        "$(pad_right "$sdisplay" 13)" \
        "$(state_color "$sstate")" "$(state_symbol "$sstate")" \
        "$(pad_right "$(state_text "$sstate")" 9)" "$NC" \
        "$(pad_right "$port_cell" 7)" \
        "${DIM}${sdir}${NC}"
      i=$((i + 1))
    done

    echo ""
    echo "  a) 全部启动      s) 全部停止      r) 全部重启"
    echo "  u) 全部更新      b) 全部备份      t) 查看全部状态"
    echo "  h) 命令行用法    0) 退出"
    echo ""

    local choice=""
    read -r -p "请选择服务或操作: " choice < /dev/tty || choice="0"

    case "$choice" in
      0|q|Q|quit|exit) print_info "已退出。"; exit 0 ;;
      a|A) run_for_all start ;;
      s|S) run_for_all stop ;;
      r|R) run_for_all restart ;;
      u|U) run_for_all update ;;
      b|B) run_for_all backup ;;
      t|T) show_all_status ;;
      h|H) usage ;;
      '') continue ;;
      *)
        if [[ "$choice" =~ ^[0-9]+$ ]]; then
          local svc_entry
          if svc_entry=$(resolve_service "$choice"); then
            show_action_menu \
              "$(svc_name "$svc_entry")" "$(svc_dir "$svc_entry")" \
              "$(svc_display "$svc_entry")" "$(svc_items "$svc_entry")"
            continue
          fi
        fi
        print_error "无效选择: $choice"
        ;;
    esac

    echo ""
    pause
  done
}

# ===== CLI =====

usage() {
  cat <<USAGE

服务器服务管理器 v${SCRIPT_VERSION}

用法:
  ${SCRIPT_NAME} [选项]                  进入交互式菜单
  ${SCRIPT_NAME} [选项] <命令> [服务]     直接执行单条命令

命令:
  list                      列出所有服务及状态
  status [服务]             查看状态（省略服务名则查看全部）
  info <服务>               查看访问地址、初始密码等信息
  install <服务>            安装服务
  update <服务|all>         拉取最新镜像并重建
  start|stop|restart <服务|all>
  logs <服务> [行数]        查看日志，默认 100 行
  backup <服务|all>         备份（自动识别 PostgreSQL / SQLite / 纯文件）
  uninstall <服务>          卸载容器（默认保留数据目录）

选项:
  -y, --yes                 自动确认所有普通提示（不含删除数据）
      --force               允许在非交互模式下执行删除数据等危险操作
  -h, --help                显示本帮助
  -v, --version             显示版本号

服务名: $(service_names_line)

环境变量:
  PG_USER / PG_PASSWORD     共享 PostgreSQL 凭据（优先于 ${PG_CONF_FILE}）
  PG_CONTAINER_NAME         共享 PostgreSQL 容器名，默认 shared-postgres
  PG_NETWORK                共享 PostgreSQL 网络名，默认 postgres_default
  AXONHUB_RETENTION_DAYS    AxonHub 日志保留天数，默认 30
  BACKUP_BASE               备份目录，默认 /var/backups
  BACKUP_KEEP               每个服务保留的备份份数，默认 5，0 表示不清理
  SUB2API_PORT              Sub2API 端口，默认自动挑选 8080-8999 空闲端口
  METAPI_IMAGE              MetaPI 自建镜像地址
  NO_COLOR                  设置任意值可禁用彩色输出

示例:
  ${SCRIPT_NAME} list
  ${SCRIPT_NAME} -y install axonhub
  ${SCRIPT_NAME} backup all
  ${SCRIPT_NAME} logs newapi 200

USAGE
  return 0
}

cli_list() {
  print_header "服务列表"
  local i=1 svc sname sdir sdisplay sstate sport
  for svc in "${SERVICES[@]}"; do
    sname=$(svc_name "$svc"); sdir=$(svc_dir "$svc"); sdisplay=$(svc_display "$svc")
    sstate=$(service_state "$sdir")
    sport=$(service_primary_port "$sname" "$sdir")
    printf '  %2d) %s %s %s%s%s %s\n' \
      "$i" "$(pad_right "$sname" 10)" "$(pad_right "$sdisplay" 13)" \
      "$(state_color "$sstate")" "$(pad_right "$(state_text "$sstate")" 9)" "$NC" \
      "${sport:+:$sport}"
    i=$((i + 1))
  done
  return 0
}

# 解析服务参数并执行对应动作；支持 all 展开为所有已安装服务。
cli_dispatch() {
  local action="$1" target="${2:-}" extra="${3:-}"

  if [ "$target" = "all" ]; then
    case "$action" in
      start|stop|restart|update|backup) run_for_all "$action"; return 0 ;;
      *) print_error "命令 $action 不支持 all。"; return 1 ;;
    esac
  fi

  if [ -z "$target" ]; then
    print_error "命令 $action 需要指定服务名，使用 '${SCRIPT_NAME} list' 查看可用服务。"
    return 1
  fi

  local svc
  if ! svc=$(resolve_service "$target"); then
    print_error "未知服务: ${target}（使用 '${SCRIPT_NAME} list' 查看可用服务）"
    return 1
  fi

  local n d dp it
  n=$(svc_name "$svc"); d=$(svc_dir "$svc"); dp=$(svc_display "$svc"); it=$(svc_items "$svc")

  case "$action" in
    install)   do_install   "$n" "$d" "$dp" ;;
    update)    do_update    "$n" "$d" "$dp" ;;
    start)     do_start     "$n" "$d" "$dp" ;;
    stop)      do_stop      "$n" "$d" "$dp" ;;
    restart)   do_restart   "$n" "$d" "$dp" ;;
    status)    do_status    "$n" "$d" "$dp" ;;
    logs)      do_logs      "$n" "$d" "$dp" "${extra:-100}" ;;
    backup)    do_backup    "$n" "$d" "$dp" "$it" ;;
    uninstall) do_uninstall "$n" "$d" "$dp" ;;
    info)      print_service_access "$n" "$d" "$dp" ;;
    *)         print_error "未知命令: $action"; usage; return 1 ;;
  esac
}

main() {
  local args=() arg
  while [ $# -gt 0 ]; do
    arg="$1"
    case "$arg" in
      -h|--help)    usage; exit 0 ;;
      -v|--version) echo "${SCRIPT_NAME} ${SCRIPT_VERSION}"; exit 0 ;;
      -y|--yes)     ASSUME_YES="true" ;;
      --force)      FORCE="true" ;;
      --)           shift; while [ $# -gt 0 ]; do args+=("$1"); shift; done; break ;;
      -*)           print_error "未知选项: $arg"; usage; exit 1 ;;
      *)            args+=("$arg") ;;
    esac
    shift
  done

  check_root
  probe_runtime

  if [ ${#args[@]} -eq 0 ]; then
    show_main_menu
    exit 0
  fi

  # 命令执行失败属于预期结果，用退出码上报即可，不应触发 ERR 陷阱的"意外终止"提示。
  local rc=0
  case "${args[0]}" in
    menu) show_main_menu || rc=$? ;;
    list) cli_list || rc=$? ;;
    status)
      if [ ${#args[@]} -lt 2 ]; then
        show_all_status || rc=$?
      else
        cli_dispatch status "${args[1]}" || rc=$?
      fi
      ;;
    install|update|start|stop|restart|logs|backup|uninstall|info)
      cli_dispatch "${args[0]}" "${args[1]:-}" "${args[2]:-}" || rc=$?
      ;;
    *)
      print_error "未知命令: ${args[0]}"
      usage
      exit 1
      ;;
  esac
  exit "$rc"
}

# ===== Entry Point =====
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
