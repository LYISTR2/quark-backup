#!/usr/bin/env bash
set -Eeuo pipefail

SOURCE_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
  SOURCE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi
APP_DIR="${QUARK_BACKUP_INSTALL_DIR:-/opt/quark-backup}"
SCRIPT="$APP_DIR/quark-backup.sh"
LINK="${QUARK_BACKUP_LINK:-/usr/local/bin/quark-backup}"
RAW_BASE="${QUARK_BACKUP_RAW_BASE:-https://raw.githubusercontent.com/LYISTR2/quark-backup/v1.2.0}"
SKILL_CONFIG_URL="${QUARK_SKILL_CONFIG_URL:-https://open-api-drive.quark.cn/agent/v1/skill_config}"
SKILL_FALLBACK_VERSION="1.0.26"
SKILL_FALLBACK_URL="${QUARK_SKILL_URL:-https://pdds.quark.cn/download/stfile/ttzzzutz9tuxtv8vn/quarkclouddrive-1.0.26.zip}"
REAL_HOME="${SUDO_USER:+$(getent passwd "$SUDO_USER" 2>/dev/null | cut -d: -f6)}"
REAL_HOME="${REAL_HOME:-$HOME}"
DATA_DIR="${QUARK_BACKUP_HOME:-$REAL_HOME/.local/share/quark-backup}"
SKILL_DIR="${QUARK_SKILL_DIR:-$DATA_DIR/vendor/quarkclouddrive}"

download_tmp=""
skill_tmp=""

cleanup() {
  [[ -z "$download_tmp" ]] || rm -rf "$download_tmp"
  [[ -z "$skill_tmp" ]] || rm -rf "$skill_tmp"
}
trap cleanup EXIT

info() { printf '[信息] %s\n' "$*"; }
warn() { printf '[注意] %s\n' "$*" >&2; }
die() { printf '[错误] %s\n' "$*" >&2; exit 1; }

node_major_version() {
  local ver
  ver=$(node -v 2>/dev/null || true)
  if [[ "$ver" =~ ^v([0-9]+)\. ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
  else
    printf '0'
  fi
}

install_missing_dependencies() {
  local -a missing=()
  local node_major=0
  if command -v node >/dev/null 2>&1; then
    node_major=$(node_major_version)
  fi
  if ((node_major < 16)); then
    missing+=(nodejs)
  fi
  command -v curl >/dev/null 2>&1 || missing+=(curl)
  command -v unzip >/dev/null 2>&1 || missing+=(unzip)
  command -v python3 >/dev/null 2>&1 || missing+=(python3)
  command -v tar >/dev/null 2>&1 || missing+=(tar)
  command -v crontab >/dev/null 2>&1 || missing+=(cron)
  command -v flock >/dev/null 2>&1 || missing+=(util-linux)

  if ((${#missing[@]} == 0)); then
    info "系统依赖已就绪，跳过 apt 安装"
    return 0
  fi

  command -v apt-get >/dev/null 2>&1 || die "缺少依赖（${missing[*]}），当前安装器仅支持 Debian/Ubuntu 自动安装"
  info "安装缺少的依赖：${missing[*]}……"
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y "${missing[@]}"

  if command -v node >/dev/null 2>&1; then
    local after_ver
    after_ver=$(node -v 2>/dev/null || true)
    if [[ "$after_ver" =~ ^v([0-9]+)\. ]] && ((BASH_REMATCH[1] < 16)); then
      die "Node.js 版本过低（需要 >= v16），当前：$after_ver。请升级 Node.js 后重试"
    fi
  fi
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

get_installed_skill_version() {
  local md_ver="" cli_ver=""
  if [[ -f "$SKILL_DIR/SKILL.md" ]]; then
    md_ver=$(grep -oE 'version:[[:space:]]*[0-9]+\.[0-9]+\.[0-9]+' "$SKILL_DIR/SKILL.md" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1 || true)
  fi
  if [[ -f "$SKILL_DIR/scripts/quark-drive.cjs" ]]; then
    cli_ver=$(node "$SKILL_DIR/scripts/quark-drive.cjs" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1 || true)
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

install_skill_from_url() {
  local url="$1"
  skill_tmp=$(mktemp -d)
  if ! curl --fail --location --proto '=https' --tlsv1.2 --connect-timeout 20 --max-time 120 \
      -o "$skill_tmp/skill.zip" "$url"; then
    rm -rf "$skill_tmp"
    skill_tmp=""
    return 1
  fi
  if ! python3 - "$skill_tmp/skill.zip" "$SKILL_DIR" <<'PY'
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
    rm -rf "$skill_tmp"
    skill_tmp=""
    return 1
  fi
  rm -rf "$skill_tmp"
  skill_tmp=""
}

[[ ${EUID:-$(id -u)} -eq 0 ]] || die "请使用 root 运行"

install_missing_dependencies

source_script=""
source_readme=""
if [[ -n "$SOURCE_DIR" ]]; then
  source_script="$SOURCE_DIR/quark-backup.sh"
  source_readme="$SOURCE_DIR/README.md"
fi
if [[ ! -f "$source_script" || ! -f "$source_readme" ]]; then
  info "下载备份工具……"
  download_tmp=$(mktemp -d)
  curl --fail --location --proto '=https' --tlsv1.2 --connect-timeout 20 --max-time 120 \
    -o "$download_tmp/quark-backup.sh" "$RAW_BASE/quark-backup.sh"
  curl --fail --location --proto '=https' --tlsv1.2 --connect-timeout 20 --max-time 120 \
    -o "$download_tmp/README.md" "$RAW_BASE/README.md"
  source_script="$download_tmp/quark-backup.sh"
  source_readme="$download_tmp/README.md"
fi

if [[ "$source_script" != "$SCRIPT" ]]; then
  info "安装备份工具到 $APP_DIR……"
  install -d -m 0755 "$APP_DIR"
  install -m 0755 "$source_script" "$SCRIPT"
  [[ -f "$source_readme" ]] && install -m 0644 "$source_readme" "$APP_DIR/README.md"
fi

install -d -m 0700 "$DATA_DIR"

if [[ ! -f "$SKILL_DIR/scripts/quark-drive.cjs" ]]; then
  info "安装夸克网盘官方 Skill……"
  skill_url=""
  skill_ver=""
  if config_out=$(fetch_skill_config); then
    skill_ver=$(printf '%s\n' "$config_out" | sed -n '1p')
    skill_url=$(printf '%s\n' "$config_out" | sed -n '2p')
  fi
  if [[ -z "$skill_url" ]]; then
    warn "无法获取夸克官方最新版地址，使用内置的 ${SKILL_FALLBACK_VERSION} 安装包"
    skill_url="$SKILL_FALLBACK_URL"
    skill_ver="$SKILL_FALLBACK_VERSION"
  fi
  info "下载夸克官方 Skill${skill_ver:+（v$skill_ver）}……"
  install_skill_from_url "$skill_url" || die "夸克网盘官方 CLI 安装失败"
else
  info "检查夸克网盘官方 Skill 更新……"
  if config_out=$(fetch_skill_config); then
    remote_ver=$(printf '%s\n' "$config_out" | sed -n '1p')
    remote_url=$(printf '%s\n' "$config_out" | sed -n '2p')
    local_ver=$(get_installed_skill_version)
    if [[ -n "$remote_url" ]] && version_is_newer "$remote_ver" "$local_ver"; then
      info "更新夸克官方 Skill：${local_ver:-未知} -> ${remote_ver}……"
      if ! install_skill_from_url "$remote_url"; then
        warn "官方 CLI 更新失败，继续使用已安装版本"
      fi
    else
      info "官方 CLI 已是最新版本${local_ver:+（v$local_ver）}"
    fi
  else
    info "官方 CLI 更新检查失败，继续使用已安装版本"
  fi
fi

[[ -f "$SKILL_DIR/scripts/quark-drive.cjs" ]] || die "夸克网盘官方 CLI 缺失：$SKILL_DIR/scripts/quark-drive.cjs"
node "$SKILL_DIR/scripts/quark-drive.cjs" --version >/dev/null 2>&1 || die "夸克网盘官方 CLI 自检失败"

[[ -x "$SCRIPT" ]] || chmod 0755 "$SCRIPT"
install -d -m 0755 "$(dirname "$LINK")"
ln -sfn "$SCRIPT" "$LINK"

printf '\n安装完成。运行：\n  quark-backup\n\n'
if [[ -t 0 ]]; then
  exec "$LINK"
fi
