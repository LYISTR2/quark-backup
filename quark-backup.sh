#!/usr/bin/env bash
set -Eeuo pipefail

for _dir in /usr/local/sbin /usr/local/bin /usr/sbin /usr/bin /sbin /bin; do
  case ":$PATH:" in
    *":$_dir:"*) ;;
    *) PATH="${PATH:+$PATH:}$_dir" ;;
  esac
done
unset _dir
export PATH

APP_NAME="quark-backup"
REAL_HOME="${SUDO_USER:+$(getent passwd "$SUDO_USER" 2>/dev/null | cut -d: -f6)}"
REAL_HOME="${REAL_HOME:-$HOME}"
DEFAULT_DATA_DIR="${QUARK_BACKUP_HOME:-$REAL_HOME/.local/share/quark-backup}"
DEFAULT_SKILL_DIR="$DEFAULT_DATA_DIR/vendor/quarkclouddrive"
SKILL_DIR="${QUARK_SKILL_DIR:-$DEFAULT_SKILL_DIR}"
RUNTIME_DIR="${QUARK_RUNTIME_DIR:-$DEFAULT_DATA_DIR/runtime}"
CLI="$SKILL_DIR/scripts/quark-drive.cjs"
SKILL_CONFIG_URL="${QUARK_SKILL_CONFIG_URL:-https://open-api-drive.quark.cn/agent/v1/skill_config}"
AUTO_UPDATE="${QUARK_BACKUP_AUTO_UPDATE:-0}"
CONFIG_DIR="${XDG_CONFIG_HOME:-$REAL_HOME/.config}/$APP_NAME"
CONFIG_FILE="$CONFIG_DIR/config.json"
LOCK_FILE="${XDG_RUNTIME_DIR:-/tmp}/$APP_NAME.lock"
if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
  DEFAULT_LOG_FILE="/var/log/$APP_NAME.log"
else
  DEFAULT_LOG_FILE="$DEFAULT_DATA_DIR/$APP_NAME.log"
fi
LOG_FILE="${QUARK_BACKUP_LOG_FILE:-$DEFAULT_LOG_FILE}"
SESSION_INPUT="夸克网盘一键交互式备份"
SESSION_ID=""

if [[ -t 1 ]]; then
  C_RESET='\033[0m'; C_BOLD='\033[1m'; C_BLUE='\033[34m'; C_GREEN='\033[32m'; C_YELLOW='\033[33m'; C_RED='\033[31m'
else
  C_RESET=''; C_BOLD=''; C_BLUE=''; C_GREEN=''; C_YELLOW=''; C_RED=''
fi

info() { printf '%b[信息]%b %s\n' "$C_BLUE" "$C_RESET" "$*"; }
ok() { printf '%b[完成]%b %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%b[注意]%b %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
die() { printf '%b[错误]%b %s\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
夸克网盘一键交互式备份工具

用法：
  quark-backup                    打开交互菜单
  quark-backup setup              交互设置备份来源、网盘目录和定时计划
  quark-backup setup --source /path [--source /path2] --remote-dir 服务器备份 --mode direct
  quark-backup login [授权码]     登录/授权（无授权码时显示授权入口）
  quark-backup logout             撤销本机授权并清除本地登录态（切换账号前可用）
  quark-backup unauthorize        获取夸克 App 解除授权地址
  quark-backup status             查看账号、配置和定时任务状态
  quark-backup run                立即备份（默认原文件直传，不压缩）
  quark-backup schedule           安装/更新定时任务
  quark-backup disable            关闭定时任务
  quark-backup update [--force]   检查并安全更新夸克官方 CLI
  quark-backup help               显示帮助

环境变量：
  QUARK_SKILL_DIR                 自定义夸克 Skill 目录
  QUARK_BACKUP_KEEP_LOCAL         压缩模式下保留本地压缩包（1/0）
  QUARK_BACKUP_AUTO_UPDATE        设为 1 时每次运行前自动检查官方 CLI 更新（默认 0）
  QUARK_BACKUP_LOG_FILE           自定义定时任务日志路径
EOF
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || die "缺少命令：$1"
}

check_node_version() {
  local ver
  ver=$(node -v 2>/dev/null || true)
  if [[ "$ver" =~ ^v([0-9]+)\. ]] && ((BASH_REMATCH[1] < 16)); then
    die "Node.js 版本过低（需要 >= v16），当前：$ver"
  fi
}

get_installed_skill_version() {
  local md_ver="" cli_ver=""
  if [[ -f "$SKILL_DIR/SKILL.md" ]]; then
    md_ver=$(grep -oE 'version:[[:space:]]*[0-9]+\.[0-9]+\.[0-9]+' "$SKILL_DIR/SKILL.md" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1 || true)
  fi
  if [[ -f "$CLI" ]]; then
    cli_ver=$(node "$CLI" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1 || true)
  fi
  if [[ -n "$md_ver" && "$md_ver" == "$cli_ver" ]]; then
    printf '%s' "$cli_ver"
  elif [[ -n "$cli_ver" ]]; then
    printf '%s' "$cli_ver"
  else
    printf '%s' "$md_ver"
  fi
}

version_is_newer() {
  python3 - "$1" "$2" <<'PY'
import re, sys
def parse(v):
    nums = re.findall(r'\d+', v or '')
    return tuple(int(x) for x in nums) if nums else ()
remote, local = parse(sys.argv[1]), parse(sys.argv[2])
sys.exit(0 if (remote and (not local or remote > local)) else 1)
PY
}

fetch_skill_config() {
  local req_id response parsed
  req_id="$(date +%s)-$RANDOM"
  if response=$(curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 \
      --connect-timeout 20 --max-time 60 "${SKILL_CONFIG_URL}?req_id=${req_id}"); then
    parsed=$(python3 - "$response" <<'PY'
import json, sys
try:
    payload = json.loads(sys.argv[1])
    config = (payload.get('data') or {}).get('config') or payload.get('config') or {}
    version = str(config.get('qkPanVersion') or '').strip()
    url = str(config.get('qkPan') or '').strip()
except Exception:
    version = ''
    url = ''
if url.startswith('https://'):
    print(version)
    print(url)
PY
)
    if [[ -n "$parsed" ]]; then
      printf '%s\n' "$parsed"
      return 0
    fi
  fi
  return 1
}

install_skill_archive() {
  local url="$1"
  local tmp_dir
  tmp_dir=$(mktemp -d)
  if ! curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 \
      --connect-timeout 20 --max-time 120 -o "$tmp_dir/skill.zip" "$url"; then
    rm -rf "$tmp_dir"
    return 1
  fi
  if ! python3 - "$tmp_dir/skill.zip" "$SKILL_DIR" <<'PY'
import os, shutil, stat, sys, tempfile, zipfile

archive, dest = sys.argv[1:]
with zipfile.ZipFile(archive) as z:
    for item in z.infolist():
        name = item.filename
        norm = os.path.normpath(name)
        mode = (item.external_attr >> 16) & 0xFFFF
        if name.startswith(('/', '\\')) or norm == '..' or norm.startswith('../'):
            raise SystemExit(f'压缩包含不安全路径: {name}')
        if stat.S_ISLNK(mode):
            raise SystemExit(f'压缩包含符号链接: {name}')

    stage = tempfile.mkdtemp(prefix='quark-skill-stage-')
    try:
        z.extractall(stage)
        root = None
        for dirpath, dirnames, filenames in os.walk(stage):
            rel = os.path.relpath(dirpath, stage)
            depth = 0 if rel == '.' else len(rel.split(os.sep))
            if depth > 2:
                dirnames[:] = []
                continue
            if 'SKILL.md' in filenames and os.path.isfile(os.path.join(dirpath, 'scripts', 'quark-drive.cjs')):
                root = dirpath
                break
        if root is None:
            raise SystemExit('压缩包缺少 SKILL.md 或 scripts/quark-drive.cjs')

        os.makedirs(dest, mode=0o700, exist_ok=True)
        os.chmod(dest, 0o700)

        scripts_src = os.path.join(root, 'scripts')
        scripts_dst = os.path.join(dest, 'scripts')
        if os.path.exists(scripts_dst):
            shutil.rmtree(scripts_dst)
        shutil.copytree(scripts_src, scripts_dst)
        for name in os.listdir(scripts_dst):
            fpath = os.path.join(scripts_dst, name)
            if os.path.isfile(fpath) and (name.endswith('.sh') or name == 'quark-drive.cjs'):
                os.chmod(fpath, 0o755)

        shutil.copy2(os.path.join(root, 'SKILL.md'), os.path.join(dest, 'SKILL.md'))

        refs_src = os.path.join(root, 'references')
        refs_dst = os.path.join(dest, 'references')
        if os.path.isdir(refs_src):
            if os.path.exists(refs_dst):
                shutil.rmtree(refs_dst)
            shutil.copytree(refs_src, refs_dst)
    finally:
        shutil.rmtree(stage, ignore_errors=True)
PY
  then
    rm -rf "$tmp_dir"
    return 1
  fi
  rm -rf "$tmp_dir"
  return 0
}

update_skill() {
  local force=0 quiet=0
  while (($#)); do
    case "$1" in
      --force) force=1; shift ;;
      --quiet) quiet=1; shift ;;
      *) die "未知 update 选项：$1" ;;
    esac
  done
  require_command curl
  require_command python3
  require_command node
  check_node_version

  local config_out remote_ver remote_url local_ver
  if ! config_out=$(fetch_skill_config); then
    ((quiet)) || warn "无法连接夸克官方版本接口"
    return 1
  fi
  remote_ver=$(printf '%s\n' "$config_out" | sed -n '1p')
  remote_url=$(printf '%s\n' "$config_out" | sed -n '2p')
  [[ -n "$remote_url" ]] || { ((quiet)) || warn "夸克官方版本接口未返回有效下载地址"; return 1; }
  local_ver=$(get_installed_skill_version)

  if ((!force)) && [[ -f "$CLI" && -n "$remote_ver" ]] && ! version_is_newer "$remote_ver" "$local_ver"; then
    ((quiet)) || ok "夸克网盘官方 CLI 已是最新版本（${local_ver:-$remote_ver}）"
    return 0
  fi

  ((quiet)) || info "正在更新夸克官方 CLI：${local_ver:-未安装} -> ${remote_ver:-最新}……"
  if ! install_skill_archive "$remote_url"; then
    ((quiet)) || warn "夸克官方 CLI 更新失败"
    return 1
  fi
  if ! node "$CLI" --version >/dev/null 2>&1; then
    ((quiet)) || warn "更新后的夸克官方 CLI 自检失败"
    return 1
  fi
  local new_ver
  new_ver=$(get_installed_skill_version)
  ((quiet)) || ok "夸克网盘官方 CLI 已更新至 ${new_ver:-${remote_ver:-最新版本}}"
  return 0
}

ensure_environment() {
  require_command bash
  require_command node
  require_command python3
  require_command tar
  require_command flock
  check_node_version
  [[ -f "$CLI" ]] || die "未找到夸克网盘 Skill：$CLI"
  if [[ "$AUTO_UPDATE" == "1" ]]; then
    if ! update_skill --quiet; then
      warn "夸克网盘 Skill 更新检查失败，继续使用已安装的 CLI"
    fi
  fi
}

new_session_id() {
  SESSION_ID=$(python3 - <<'PY'
import secrets, string, time
alphabet = string.ascii_lowercase + string.digits
print(f"{int(time.time())}-{''.join(secrets.choice(alphabet) for _ in range(6))}")
PY
)
}

run_cli() {
  [[ -n "$SESSION_ID" ]] || new_session_id
  install -d -m 0700 "$RUNTIME_DIR"
  (
    umask 077
    cd "$RUNTIME_DIR"
    HERMES_SESSION_ID="${HERMES_SESSION_ID:-quark-backup-standalone}" \
      node "$CLI" "$@" --session-input "$SESSION_INPUT" --session-id "$SESSION_ID"
  )
}

tighten_auth_permissions() {
  local auth_config
  while IFS= read -r -d '' auth_config; do
    chmod 600 "$auth_config"
  done < <(find "$RUNTIME_DIR" "$SKILL_DIR" -maxdepth 3 -type f -name config.json -print0 2>/dev/null)
}

normalize_path() {
  python3 - "$1" <<'PY'
import os, sys
raw = sys.argv[1].strip()
print(os.path.abspath(os.path.expanduser(raw)) if raw else '', end='')
PY
}

load_config() {
  SOURCE_PATHS=()
  REMOTE_DIR="服务器备份"
  SCHEDULE="daily"
  SCHEDULE_TIME="03:30"
  WEEKDAY="0"
  BACKUP_MODE="direct"
  KEEP_LOCAL="0"
  LOCAL_DIR="/var/backups/quark-backup"
  ARCHIVE_PREFIX="server-backup"
  if [[ -f "$CONFIG_FILE" ]]; then
    local -a values=()
    mapfile -d '' -t values < <(python3 - "$CONFIG_FILE" <<'PY'
import json, sys
p=sys.argv[1]
try:
    d=json.load(open(p, encoding='utf-8'))
except Exception as e:
    raise SystemExit(f"配置读取失败: {e}")
version = int(d.get('version', 1) or 1)
mode_default = 'archive' if version < 2 else 'direct'
vals = [
    d.get('remote_dir', '服务器备份'),
    d.get('schedule', 'daily'),
    d.get('schedule_time', '03:30'),
    d.get('weekday', '0'),
    d.get('backup_mode', mode_default),
    d.get('keep_local', '0'),
    d.get('local_dir', '/var/backups/quark-backup'),
    d.get('archive_prefix', 'server-backup'),
]
for value in vals:
    sys.stdout.write(str(value) + '\0')
for path in d.get('source_paths', []):
    sys.stdout.write(str(path) + '\0')
PY
)
    ((${#values[@]} >= 8)) || die "配置内容不完整：$CONFIG_FILE"
    REMOTE_DIR=${values[0]}
    SCHEDULE=${values[1]}
    SCHEDULE_TIME=${values[2]}
    WEEKDAY=${values[3]}
    BACKUP_MODE=${values[4]}
    KEEP_LOCAL=${values[5]}
    LOCAL_DIR=${values[6]}
    ARCHIVE_PREFIX=${values[7]}
    SOURCE_PATHS=()
    ((${#values[@]} == 8)) || SOURCE_PATHS=("${values[@]:8}")
  fi
}

save_config() {
  mkdir -p "$CONFIG_DIR"
  python3 - "$CONFIG_FILE" "$REMOTE_DIR" "$SCHEDULE" "$SCHEDULE_TIME" "$WEEKDAY" "$BACKUP_MODE" "$KEEP_LOCAL" "$LOCAL_DIR" "$ARCHIVE_PREFIX" "${SOURCE_PATHS[@]}" <<'PY'
import json, os, sys, tempfile
out, remote, schedule, at, weekday, mode, keep, local_dir, prefix, *sources = sys.argv[1:]
data = {
    'version': 2,
    'source_paths': sources,
    'remote_dir': remote,
    'schedule': schedule,
    'schedule_time': at,
    'weekday': weekday,
    'backup_mode': mode,
    'keep_local': keep,
    'local_dir': local_dir,
    'archive_prefix': prefix,
}
os.makedirs(os.path.dirname(out), exist_ok=True)
fd, tmp = tempfile.mkstemp(prefix='.config.', dir=os.path.dirname(out), text=True)
try:
    with os.fdopen(fd, 'w', encoding='utf-8') as f:
        json.dump(data, f, ensure_ascii=False, indent=2)
        f.write('\n')
    os.chmod(tmp, 0o600)
    os.replace(tmp, out)
finally:
    if os.path.exists(tmp): os.unlink(tmp)
PY
  chmod 600 "$CONFIG_FILE"
}

json_result_code() {
  python3 -c 'import json,sys
last=None
for line in sys.stdin:
    try:
        obj=json.loads(line)
    except Exception:
        continue
    if obj.get("type")=="result": last=obj
print("" if last is None else last.get("code",""))'
}

json_result_message() {
  python3 -c 'import json,sys
last=None
for line in sys.stdin:
    try:
        obj=json.loads(line)
    except Exception:
        continue
    if obj.get("type")=="result": last=obj
print("未返回有效结果" if last is None else last.get("msg", ""))'
}

json_data_field() {
  local field="$1"
  python3 -c 'import json,sys
field=sys.argv[1]; last=None
for line in sys.stdin:
    try:
        obj=json.loads(line)
    except Exception:
        continue
    if obj.get("type")=="result": last=obj
data=(last or {}).get("data") or {}
v=data.get(field,"")
if isinstance(v,(dict,list)): print(json.dumps(v,ensure_ascii=False))
else: print(v)' "$field"
}

CLI_OUT=""
CLI_ERR=""
CLI_RC=0

capture_cli() {
  local err_file
  err_file=$(mktemp)
  set +e
  CLI_OUT=$(run_cli "$@" 2>"$err_file")
  CLI_RC=$?
  set -e
  CLI_ERR=$(cat "$err_file" 2>/dev/null || true)
  rm -f "$err_file"
}

cli_error_message() {
  local msg
  msg=$(printf '%s\n' "$CLI_OUT" | json_result_message)
  if [[ -n "$msg" && "$msg" != "未返回有效结果" ]]; then
    printf '%s\n' "$msg"
  elif [[ -n "$CLI_ERR" ]]; then
    printf '%s\n' "$CLI_ERR"
  elif [[ -n "$CLI_OUT" ]]; then
    printf '%s\n' "$CLI_OUT"
  else
    printf '未返回有效结果\n'
  fi
}

show_user_info() {
  local code
  capture_cli get-user-info
  code=$(printf '%s\n' "$CLI_OUT" | json_result_code)
  if [[ $CLI_RC -ne 0 || "$code" != "0" ]]; then
    cli_error_message
    return 1
  fi
  printf '%s\n' "$CLI_OUT" | python3 -c 'import json,sys
last={}
for line in sys.stdin:
    try:
        o=json.loads(line)
    except Exception:
        continue
    if o.get("type")=="result": last=o
data=last.get("data") or {}
u=data.get("userInfo") or {}
v=data.get("vipInfo") or {}
used=int(v.get("used") or 0); cap=int(v.get("capacity") or 0)
def fmt(n):
    units=["B","KB","MB","GB","TB","PB"]
    x=float(n)
    for unit in units:
        if x<1024 or unit==units[-1]: return f"{x:.2f} {unit}"
        x/=1024
nickname_key="nickname"
vip_type_key="vipType"
print("账号：{}".format(u.get(nickname_key, "未知")))
print("会员：{}".format(v.get(vip_type_key, "未知")))
if cap: print("空间：{} / {}".format(fmt(used), fmt(cap)))'
}

login() {
  ensure_environment
  local token="${1:-}"
  if [[ "$token" == "--token" ]]; then
    token="${2:-}"
    [[ -n "$token" ]] || die "--token 缺少授权码"
  fi
  if [[ -z "$token" ]]; then
    info "正在生成授权入口……"
    local code auth_url msg
    capture_cli login
    code=$(printf '%s\n' "$CLI_OUT" | json_result_code)
    if [[ $CLI_RC -eq 0 && "$code" == "0" ]]; then
      tighten_auth_permissions
      ok "夸克网盘授权成功"
      show_user_info || true
      return 0
    fi
    if [[ "$code" == "-118" ]]; then
      msg=$(cli_error_message)
      warn "$msg"
      info "如需切换账号或重新授权，请先运行：$0 logout（撤销本机授权）或 $0 unauthorize（获取夸克 App 解绑地址）"
      return 1
    fi
    auth_url=$(python3 - "$CLI_OUT" "$CLI_ERR" <<'PY'
import json, re, sys
out, err = sys.argv[1], sys.argv[2]
msg = ""
for line in out.splitlines():
    try:
        o = json.loads(line)
        if o.get("type") == "result":
            msg = o.get("msg", "")
    except Exception:
        pass
m = re.search(r"https://pan\.quark\.cn/[^\s\"'<>）)]+", msg or out or err)
if m:
    print(m.group(0))
PY
)
    if [[ -n "$auth_url" ]]; then
      printf '请打开下面的地址，在夸克中确认授权：\n%s\n完成后，把页面显示的授权码粘贴回本工具。\n' "$auth_url"
      if [[ -t 0 ]]; then
        printf '授权码（直接回车取消）：'
        IFS= read -r token
      else
        return "$CLI_RC"
      fi
    else
      cli_error_message >&2
      return 1
    fi
  fi
  [[ -n "$token" ]] || { warn "已取消登录"; return 1; }
  local code
  capture_cli login --token "$token"
  code=$(printf '%s\n' "$CLI_OUT" | json_result_code)
  if [[ $CLI_RC -eq 0 && "$code" == "0" ]]; then
    tighten_auth_permissions
    ok "夸克网盘授权成功"
    show_user_info || true
    return 0
  fi
  cli_error_message >&2
  return 1
}

unauthorize() {
  ensure_environment
  local code revoke_url data_msg
  capture_cli unauthorize
  code=$(printf '%s\n' "$CLI_OUT" | json_result_code)
  if [[ $CLI_RC -ne 0 || "$code" != "0" ]]; then
    cli_error_message >&2
    return 1
  fi
  revoke_url=$(printf '%s\n' "$CLI_OUT" | json_data_field revokeUrl)
  data_msg=$(printf '%s\n' "$CLI_OUT" | json_data_field msg)
  printf '%s\n' "${data_msg:-请使用「夸克网盘」独立端 App 打开以下地址完成解除授权：}"
  [[ -n "$revoke_url" ]] && printf '%s\n' "$revoke_url"
  printf '若无法扫码或直接打开，请在夸克网盘 App → 我的 → 登录授权管理 → 网盘 Skill 授权 中解除绑定。\n'
  return 0
}

logout() {
  ensure_environment
  local code data_msg
  capture_cli logout
  code=$(printf '%s\n' "$CLI_OUT" | json_result_code)
  if [[ $CLI_RC -ne 0 || "$code" != "0" ]]; then
    cli_error_message >&2
    return 1
  fi
  data_msg=$(printf '%s\n' "$CLI_OUT" | json_data_field msg)
  ok "${data_msg:-已撤销本机授权并清除本地登录态}"
  return 0
}

validate_sources() {
  ((${#SOURCE_PATHS[@]} > 0)) || die "尚未设置备份来源，请先运行 setup"
  local p
  for p in "${SOURCE_PATHS[@]}"; do
    [[ "$p" == /* ]] || die "备份来源必须为绝对路径，请重新运行 setup：$p"
    [[ -e "$p" ]] || die "备份来源不存在：$p"
    case "$p" in
      /proc|/proc/*|/sys|/sys/*|/dev|/dev/*|/run|/run/*) die "不支持备份虚拟系统目录：$p" ;;
    esac
    if [[ "$BACKUP_MODE" == "archive" && ( "$LOCAL_DIR" == "$p" || "$LOCAL_DIR" == "$p"/* ) ]]; then
      die "本地压缩包目录不能位于备份来源内部，否则会递归打包：$LOCAL_DIR"
    fi
  done
}

create_remote_folder() {
  local code fid msg
  capture_cli create-folder --dir-path "$REMOTE_DIR" --parent-fid 0
  code=$(printf '%s\n' "$CLI_OUT" | json_result_code)
  if [[ $CLI_RC -ne 0 || "$code" != "0" ]]; then
    msg=$(cli_error_message)
    die "创建/查找网盘备份目录失败：$msg"
  fi
  fid=$(printf '%s\n' "$CLI_OUT" | json_data_field fid)
  [[ -n "$fid" ]] || die "网盘未返回备份目录标识"
  printf '%s' "$fid"
}

create_remote_snapshot_folder() {
  local parent_fid="$1" stamp host name code fid msg
  stamp=$(date '+%Y%m%d-%H%M%S')
  host=$(hostname -s 2>/dev/null || printf 'host')
  name="${ARCHIVE_PREFIX}-${host}-${stamp}"
  capture_cli create-folder --dir-path "$name" --parent-fid "$parent_fid"
  code=$(printf '%s\n' "$CLI_OUT" | json_result_code)
  if [[ $CLI_RC -ne 0 || "$code" != "0" ]]; then
    msg=$(cli_error_message)
    die "创建本次备份目录失败：$msg"
  fi
  fid=$(printf '%s\n' "$CLI_OUT" | json_data_field fid)
  [[ -n "$fid" ]] || die "网盘未返回本次备份目录标识"
  printf '%s' "$fid"
}

make_archive() {
  mkdir -p "$LOCAL_DIR"
  chmod 700 "$LOCAL_DIR"
  local stamp host archive manifest
  stamp=$(date '+%Y%m%d-%H%M%S')
  host=$(hostname -s 2>/dev/null || printf 'host')
  archive="$LOCAL_DIR/${ARCHIVE_PREFIX}-${host}-${stamp}.tar.gz"
  manifest="$LOCAL_DIR/.${ARCHIVE_PREFIX}-${stamp}.files"
  printf '%s\0' "${SOURCE_PATHS[@]}" > "$manifest"
  info "正在创建备份压缩包……"
  set +e
  tar --absolute-names --warning=no-file-changed --ignore-failed-read -czf "$archive" --null --files-from "$manifest"
  local tar_rc=$?
  set -e
  rm -f "$manifest"
  if ((tar_rc > 1)); then
    rm -f "$archive"
    die "创建压缩包失败（tar 退出码：$tar_rc）"
  fi
  ((tar_rc == 1)) && warn "部分文件在备份过程中发生变化或无法读取，已上传其余可读取内容"
  chmod 600 "$archive"
  CREATED_ARCHIVE="$archive"
}

upload_paths() {
  local remote_fid="$1" failure_note="$2"
  shift 2
  local -a paths=("$@")
  local code msg path
  if ((${#paths[@]} == 1)); then
    info "正在上传 $(basename "${paths[0]}")……"
  else
    info "正在上传 ${#paths[@]} 个备份来源……"
  fi
  capture_cli upload "${paths[@]}" --parent-fid "$remote_fid"
  code=$(printf '%s\n' "$CLI_OUT" | json_result_code)
  if [[ $CLI_RC -ne 0 || "$code" != "0" ]]; then
    msg=$(cli_error_message)
    die "上传失败：$msg${failure_note:+（$failure_note）}"
  fi
  path=$(printf '%s\n' "$CLI_OUT" | json_data_field fullPath)
  if [[ -n "$path" ]]; then
    ok "备份已上传到 $path"
  else
    ok "备份已上传到夸克网盘"
  fi
}

run_backup() {
  ensure_environment
  load_config
  validate_sources
  exec 9>"$LOCK_FILE"
  flock -n 9 || die "已有备份任务正在运行"
  show_user_info >/dev/null || die "夸克账号未授权或授权已过期，请先运行 login"
  local remote_fid archive keep backup_fid
  remote_fid=$(create_remote_folder)
  case "$BACKUP_MODE" in
    direct)
      backup_fid=$(create_remote_snapshot_folder "$remote_fid")
      upload_paths "$backup_fid" "原文件保留在本机" "${SOURCE_PATHS[@]}"
      ok "原文件已直接上传，未创建压缩包"
      ;;
    archive)
      make_archive
      archive=$CREATED_ARCHIVE
      upload_paths "$remote_fid" "本地压缩包已保留：$archive" "$archive"
      keep="${QUARK_BACKUP_KEEP_LOCAL:-$KEEP_LOCAL}"
      if [[ "$keep" == "1" ]]; then
        ok "本地副本已保留：$archive"
      else
        rm -f "$archive"
        ok "本地临时压缩包已清理"
      fi
      ;;
    *) die "不支持的备份模式：$BACKUP_MODE" ;;
  esac
}

validate_time() {
  [[ "$1" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]
}

schedule_cron_line() {
  local minute hour
  minute=${SCHEDULE_TIME#*:}; hour=${SCHEDULE_TIME%:*}
  case "$SCHEDULE" in
    daily) printf '%s %s * * *' "$minute" "$hour" ;;
    weekly) [[ "$WEEKDAY" =~ ^[0-6]$ ]] || die "星期必须为 0-6（0=周日）"; printf '%s %s * * %s' "$minute" "$hour" "$WEEKDAY" ;;
    *) die "不支持的计划：$SCHEDULE" ;;
  esac
}

install_schedule() {
  ensure_environment
  load_config
  validate_sources
  validate_time "$SCHEDULE_TIME" || die "时间格式必须为 HH:MM"
  require_command crontab
  local cron_expr tmp current_file start end node_bin
  cron_expr=$(schedule_cron_line)
  node_bin=$(command -v node)
  start="# BEGIN QUARK-BACKUP"
  end="# END QUARK-BACKUP"
  tmp=$(mktemp)
  current_file=$(mktemp)
  crontab -l > "$current_file" 2>/dev/null || true
  python3 - "$start" "$end" "$cron_expr" "$0" "$current_file" "$node_bin" "$LOG_FILE" > "$tmp" <<'PY'
import os, shlex, shutil, sys
start, end, expr, script, path, node_bin, log_file = sys.argv[1:]
script_path = os.path.abspath(script) if os.path.exists(script) else (shutil.which(script) or script)
base_dirs = ['/usr/local/sbin', '/usr/local/bin', '/usr/sbin', '/usr/bin', '/sbin', '/bin']
node_dir = os.path.dirname(os.path.abspath(node_bin)) if node_bin else ''
cron_dirs = ([node_dir] if node_dir and node_dir not in base_dirs else []) + base_dirs
cron_path = ':'.join(cron_dirs)
text = open(path, encoding='utf-8').read().splitlines()
out = []
inside = False
for line in text:
    if line == start:
        inside = True
        continue
    if line == end:
        inside = False
        continue
    if not inside:
        out.append(line)
while out and not out[-1].strip():
    out.pop()
if out:
    out.append('')
cmd = f"{expr} PATH={shlex.quote(cron_path)} {shlex.quote(script_path)} run >>{shlex.quote(log_file)} 2>&1"
out += [start, cmd, end]
print('\n'.join(out))
PY
  crontab "$tmp"
  rm -f "$tmp" "$current_file"
  mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
  ok "定时任务已安装：$cron_expr"
}

disable_schedule() {
  require_command crontab
  local current_file tmp start end
  start="# BEGIN QUARK-BACKUP"; end="# END QUARK-BACKUP"
  tmp=$(mktemp)
  current_file=$(mktemp)
  crontab -l > "$current_file" 2>/dev/null || true
  python3 - "$start" "$end" "$current_file" > "$tmp" <<'PY'
import sys
start,end,path=sys.argv[1:]
inside=False
for line in open(path, encoding='utf-8'):
    line=line.rstrip('\n')
    if line==start: inside=True; continue
    if line==end: inside=False; continue
    if not inside: print(line)
PY
  crontab "$tmp"
  rm -f "$tmp" "$current_file"
  ok "夸克备份定时任务已关闭"
}

show_status() {
  ensure_environment
  load_config
  local cli_ver
  cli_ver=$(get_installed_skill_version)
  printf '%b夸克网盘账号%b\n' "$C_BOLD" "$C_RESET"
  [[ -n "$cli_ver" ]] && printf '官方 CLI：v%s\n' "$cli_ver"
  if ! show_user_info; then warn "当前未授权，可运行：$0 login"; fi
  printf '\n%b备份设置%b\n' "$C_BOLD" "$C_RESET"
  if ((${#SOURCE_PATHS[@]} == 0)); then
    printf '尚未配置\n'
  else
    printf '来源：\n'
    printf '  - %s\n' "${SOURCE_PATHS[@]}"
    printf '网盘目录：/%s\n' "$REMOTE_DIR"
    if [[ "$BACKUP_MODE" == "direct" ]]; then
      printf '上传方式：原文件直接上传（不压缩）\n'
    else
      printf '上传方式：压缩包上传\n'
      printf '本地目录：%s\n' "$LOCAL_DIR"
      printf '保留本地副本：%s\n' "$([[ "$KEEP_LOCAL" == "1" ]] && printf '是' || printf '否')"
    fi
    if [[ "$SCHEDULE" == "off" ]]; then
      printf '计划：关闭\n'
    else
      printf '计划：%s %s' "$SCHEDULE" "$SCHEDULE_TIME"
      [[ "$SCHEDULE" == "weekly" ]] && printf '（星期 %s）' "$WEEKDAY"
      printf '\n'
    fi
  fi
  printf '\n%b定时任务%b\n' "$C_BOLD" "$C_RESET"
  if command -v crontab >/dev/null 2>&1 && crontab -l 2>/dev/null | grep -q '^# BEGIN QUARK-BACKUP$'; then
    crontab -l 2>/dev/null | sed -n '/^# BEGIN QUARK-BACKUP$/,/^# END QUARK-BACKUP$/p'
  else
    printf '未启用\n'
  fi
}

prompt_default() {
  local prompt="$1" default="$2" answer
  printf '%s [%s]：' "$prompt" "$default" >&2
  IFS= read -r answer
  printf '%s' "${answer:-$default}"
}

setup_interactive() {
  ensure_environment
  load_config
  [[ -t 0 ]] || die "setup 需要交互式终端"
  printf '%b夸克网盘备份设置%b\n\n' "$C_BOLD" "$C_RESET"
  local default_sources raw p
  if ((${#SOURCE_PATHS[@]})); then
    default_sources=$(IFS=,; printf '%s' "${SOURCE_PATHS[*]}")
  else
    default_sources="$REAL_HOME"
  fi
  raw=$(prompt_default "备份来源（多个路径用英文逗号分隔）" "$default_sources")
  IFS=',' read -r -a SOURCE_PATHS <<< "$raw"
  local cleaned=()
  for p in "${SOURCE_PATHS[@]}"; do
    p=$(normalize_path "$p")
    [[ -n "$p" ]] && cleaned+=("$p")
  done
  SOURCE_PATHS=("${cleaned[@]}")
  REMOTE_DIR=$(prompt_default "夸克网盘备份文件夹（创建在网盘顶层）" "$REMOTE_DIR")
  [[ "$REMOTE_DIR" != */* ]] || die "备份文件夹请输入单层名称，不要包含 /"
  BACKUP_MODE=$(prompt_default "上传方式（direct=原文件直传，archive=压缩包）" "$BACKUP_MODE")
  case "$BACKUP_MODE" in
    direct) ;;
    archive)
      LOCAL_DIR=$(prompt_default "本地临时压缩包目录" "$LOCAL_DIR")
      LOCAL_DIR=$(normalize_path "$LOCAL_DIR")
      ARCHIVE_PREFIX=$(prompt_default "压缩包文件名前缀" "$ARCHIVE_PREFIX")
      local keep_answer
      keep_answer=$(prompt_default "上传后保留本地副本？(y/N)" "$([[ "$KEEP_LOCAL" == "1" ]] && printf 'y' || printf 'N')")
      [[ "$keep_answer" =~ ^[Yy]$ ]] && KEEP_LOCAL=1 || KEEP_LOCAL=0
      ;;
    *) die "上传方式只能是 direct 或 archive" ;;
  esac
  validate_sources
  local sched
  sched=$(prompt_default "定时频率（daily/weekly/off）" "$SCHEDULE")
  case "$sched" in
    daily|weekly) SCHEDULE="$sched" ;;
    off) SCHEDULE="off" ;;
    *) die "频率只能是 daily、weekly 或 off" ;;
  esac
  if [[ "$SCHEDULE" != "off" ]]; then
    SCHEDULE_TIME=$(prompt_default "执行时间（HH:MM）" "$SCHEDULE_TIME")
    validate_time "$SCHEDULE_TIME" || die "时间格式无效"
    if [[ "$SCHEDULE" == "weekly" ]]; then
      WEEKDAY=$(prompt_default "星期（0=周日，1=周一……6=周六）" "$WEEKDAY")
      [[ "$WEEKDAY" =~ ^[0-6]$ ]] || die "星期必须为 0-6"
    fi
  fi
  save_config
  ok "配置已保存"
  if [[ "$SCHEDULE" == "off" ]]; then
    disable_schedule
  else
    install_schedule
  fi
  show_status
}

set_config_noninteractive() {
  ensure_environment
  load_config
  local -a new_sources=()
  local install_cron=0
  while (($#)); do
    case "$1" in
      --source)
        (($# >= 2)) || die "--source 缺少路径"
        local norm_source
        norm_source=$(normalize_path "$2")
        [[ -n "$norm_source" ]] || die "--source 路径不能为空"
        new_sources+=("$norm_source"); shift 2 ;;
      --remote-dir)
        (($# >= 2)) || die "--remote-dir 缺少名称"
        REMOTE_DIR="$2"; shift 2 ;;
      --mode)
        (($# >= 2)) || die "--mode 缺少值"
        BACKUP_MODE="$2"; shift 2 ;;
      --local-dir)
        (($# >= 2)) || die "--local-dir 缺少路径"
        LOCAL_DIR="$(normalize_path "$2")"
        [[ -n "$LOCAL_DIR" ]] || die "--local-dir 路径不能为空"
        shift 2 ;;
      --prefix)
        (($# >= 2)) || die "--prefix 缺少值"
        ARCHIVE_PREFIX="$2"; shift 2 ;;
      --schedule)
        (($# >= 2)) || die "--schedule 缺少值"
        SCHEDULE="$2"; shift 2 ;;
      --time)
        (($# >= 2)) || die "--time 缺少值"
        SCHEDULE_TIME="$2"; shift 2 ;;
      --weekday)
        (($# >= 2)) || die "--weekday 缺少值"
        WEEKDAY="$2"; shift 2 ;;
      --keep-local)
        (($# >= 2)) || die "--keep-local 缺少值"
        KEEP_LOCAL="$2"; shift 2 ;;
      --install-cron) install_cron=1; shift ;;
      *) die "未知 setup 选项：$1" ;;
    esac
  done
  ((${#new_sources[@]} == 0)) || SOURCE_PATHS=("${new_sources[@]}")
  [[ "$REMOTE_DIR" != */* ]] || die "备份文件夹请输入单层名称，不要包含 /"
  [[ "$BACKUP_MODE" == "direct" || "$BACKUP_MODE" == "archive" ]] || die "--mode 只能是 direct 或 archive"
  [[ "$KEEP_LOCAL" == "0" || "$KEEP_LOCAL" == "1" ]] || die "--keep-local 只能是 0 或 1"
  validate_sources
  case "$SCHEDULE" in
    daily|weekly) validate_time "$SCHEDULE_TIME" || die "时间格式必须为 HH:MM" ;;
    off) ;;
    *) die "--schedule 只能是 daily、weekly 或 off" ;;
  esac
  [[ "$SCHEDULE" != "weekly" || "$WEEKDAY" =~ ^[0-6]$ ]] || die "--weekday 必须为 0-6"
  save_config
  ok "配置已保存"
  if ((install_cron)); then
    if [[ "$SCHEDULE" == "off" ]]; then disable_schedule; else install_schedule; fi
  fi
}

interactive_unbind_menu() {
  printf '\n1) 直接撤销本机授权并清除登录态（logout，推荐切换账号）\n2) 获取夸克 App 解除授权地址（unauthorize）\n0) 返回\n'
  printf '请选择：'
  local subchoice
  IFS= read -r subchoice
  case "$subchoice" in
    1) logout || true ;;
    2) unauthorize || true ;;
    0) ;;
    *) warn "无效选项" ;;
  esac
}

interactive_menu() {
  [[ -t 0 ]] || { usage; exit 1; }
  while true; do
    printf '\n%b夸克网盘一键备份%b\n' "$C_BOLD" "$C_RESET"
    printf '1) 登录 / 授权\n2) 设置备份与定时计划\n3) 立即备份\n4) 查看状态\n5) 关闭定时任务\n6) 更新夸克官方 CLI\n7) 退出登录 / 解除授权\n0) 退出\n'
    printf '请选择：'
    local choice
    IFS= read -r choice
    case "$choice" in
      1) login || true ;;
      2) setup_interactive ;;
      3) run_backup ;;
      4) show_status ;;
      5) disable_schedule ;;
      6) update_skill || true ;;
      7) interactive_unbind_menu ;;
      0) exit 0 ;;
      *) warn "无效选项" ;;
    esac
  done
}

main() {
  local cmd="${1:-menu}"
  case "$cmd" in
    menu) interactive_menu ;;
    setup)
      shift
      if (($#)); then set_config_noninteractive "$@"; else setup_interactive; fi
      ;;
    login) shift; login "$@" ;;
    logout) logout ;;
    unauthorize) unauthorize ;;
    update) shift; update_skill "$@" ;;
    status) show_status ;;
    run|backup) run_backup ;;
    schedule) install_schedule ;;
    disable) disable_schedule ;;
    help|-h|--help) usage ;;
    *) usage; die "未知命令：$cmd" ;;
  esac
}

main "$@"
