#!/usr/bin/env bats

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  export REPO_ROOT
  export APP="${QUARK_BACKUP_TEST_APP:-$REPO_ROOT/quark-backup.sh}"
  export INSTALL_SCRIPT="${QUARK_BACKUP_TEST_INSTALLER:-$REPO_ROOT/install.sh}"
  export TEST_ROOT="$BATS_TEST_TMPDIR/root"
  export HOME="$TEST_ROOT/home"
  export XDG_CONFIG_HOME="$TEST_ROOT/config"
  export XDG_RUNTIME_DIR="$TEST_ROOT/run"
  export QUARK_SKILL_DIR="$TEST_ROOT/vendor/quarkclouddrive"
  export QUARK_RUNTIME_DIR="$TEST_ROOT/runtime"
  mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_RUNTIME_DIR" "$QUARK_SKILL_DIR/scripts" "$TEST_ROOT/bin" "$TEST_ROOT/source"
  printf 'fixture\n' > "$TEST_ROOT/source/file.txt"
  printf '%s\n' '---' 'name: quarkclouddrive' 'version: 1.0.26' '---' > "$QUARK_SKILL_DIR/SKILL.md"
  : > "$QUARK_SKILL_DIR/scripts/quark-drive.cjs"
  export NODE_CALLS="$TEST_ROOT/node-calls.log"
  cat > "$TEST_ROOT/bin/node" <<'SH'
#!/usr/bin/env bash
if [[ "${1:-}" == "-v" || "${1:-}" == "--version" ]]; then
  printf '%s\n' "${MOCK_NODE_VERSION:-v20.19.2}"
  exit 0
fi
if [[ "${2:-}" == "--version" ]]; then
  printf '%s\n' "${MOCK_CLI_VERSION:-1.0.26-test}"
  exit 0
fi
cmd="${2:-}"
printf '%q ' "$@" >> "${NODE_CALLS:?}"
printf '\n' >> "$NODE_CALLS"
if [[ -n "${MOCK_WRITE_CONFIG:-}" ]]; then
  mkdir -p "$(dirname "$MOCK_WRITE_CONFIG")"
  printf '{"refreshed":true}\n' > "$MOCK_WRITE_CONFIG"
fi
case "$cmd" in
  get-user-info)
    if [[ "${MOCK_NULL_USER_DATA:-0}" == "1" ]]; then
      printf '%s\n' '{"code":0,"msg":"成功","data":{"vipInfo":null,"userInfo":null},"action":"get-user-info","type":"result"}'
    else
      printf '%s\n' '{"code":0,"msg":"成功","data":{"vipInfo":{"vipType":"SVIP","used":1024,"capacity":2048},"userInfo":{"nickname":"测试账号"}},"action":"get-user-info","type":"result"}'
    fi
    ;;
  create-folder)
    if printf '%s\n' "$@" | grep -Eq -- '(server-backup|nightly backup)-'; then
      printf '%s\n' '{"code":0,"msg":"成功","data":{"fid":"snapshot-folder","full_path":"夸克网盘/测试备份/snapshot"},"action":"create-folder","type":"result"}'
    else
      printf '%s\n' '{"code":0,"msg":"成功","data":{"fid":"remote-folder","full_path":"夸克网盘/测试备份"},"action":"create-folder","type":"result"}'
    fi
    ;;
  upload)
    printf '%s\n' '{"code":0,"msg":"成功","data":{"fullPath":"夸克网盘/测试备份"},"action":"upload","type":"result"}'
    ;;
  login)
    case "${MOCK_LOGIN_MODE:-success}" in
      already_authed)
        printf '%s\n' '{"code":-118,"msg":"你已授权夸克网盘账号（测试账号），若想切换账号，请先解除授权","action":"login","type":"result","data":{}}'
        exit 1
        ;;
      browser_url)
        printf '%s\n' '{"code":-101,"msg":"请打开链接授权 🔗 [前往授权]https://pan.quark.cn/open/v1/oauth/agent?page_code=demo#/agent-oauth","action":"login","type":"result","data":{}}'
        exit 1
        ;;
      network_error)
        printf '%s\n' '{"code":-100,"msg":"getaddrinfo EAI_AGAIN open-api-drive.quark.cn","action":"node_error","type":"result","data":{}}'
        exit 1
        ;;
      *)
        printf '%s\n' '{"code":0,"msg":"成功","data":{},"action":"login","type":"result"}'
        ;;
    esac
    ;;
  unauthorize)
    printf 'NOISY_STDERR_QR_BLOCK_WITHOUT_NEWLINE' >&2
    printf '%s\n' '{"code":0,"msg":"成功","data":{"revokeUrl":"https://pan.quark.cn/open/v1/oauth/agent?revoke_device_id=dev1#/agent-oauth","msg":"请使用「夸克网盘」独立端 App 打开以下地址完成解除授权"},"action":"unauthorize","type":"result"}'
    ;;
  logout)
    printf '%s\n' '{"code":0,"msg":"成功","data":{"revoked":true,"msg":"已撤销本机授权并清除本地登录态"},"action":"logout","type":"result"}'
    ;;
  *)
    printf '%s\n' '{"code":0,"msg":"成功","data":{},"action":"test","type":"result"}'
    ;;
esac
SH
  chmod +x "$TEST_ROOT/bin/node"
  export PATH="$TEST_ROOT/bin:$PATH"
}

make_skill_zip() {
  local version="$1" archive="$2" extra="${3:-}"
  local staging="$TEST_ROOT/zip-src-${version}-${RANDOM}"
  mkdir -p "$staging/scripts" "$staging/references"
  printf '%s\n' '---' 'name: quarkclouddrive' "version: $version" '---' > "$staging/SKILL.md"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$staging/scripts/install.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$staging/scripts/uninstall.sh"
  printf 'console.log("%s");\n' "$version" > "$staging/scripts/quark-drive.cjs"
  printf '# auth\n' > "$staging/references/auth.md"
  python3 - "$staging" "$archive" "$extra" <<'PY'
import os, stat, sys, zipfile
source, archive, extra = sys.argv[1:]
with zipfile.ZipFile(archive, 'w', zipfile.ZIP_DEFLATED) as out:
    for root, _, files in os.walk(source):
        for name in files:
            path = os.path.join(root, name)
            out.write(path, os.path.relpath(path, source))
    if extra == 'traversal':
        out.writestr('../escape.txt', 'bad')
    elif extra == 'symlink':
        info = zipfile.ZipInfo('scripts/badlink')
        info.external_attr = (stat.S_IFLNK | 0o777) << 16
        out.writestr(info, '/etc/passwd')
PY
}

@test "help works without touching config" {
  run "$APP" help
  [ "$status" -eq 0 ]
  [[ "$output" == *"一键交互式备份工具"* ]]
  [[ "$output" == *"logout"* ]]
  [[ "$output" == *"unauthorize"* ]]
  [[ "$output" == *"update"* ]]
}

@test "status renders account information and handles null fields cleanly" {
  if [[ -x /usr/bin/python3.11 ]]; then
    mkdir -p "$TEST_ROOT/python311-bin"
    ln -s /usr/bin/python3.11 "$TEST_ROOT/python311-bin/python3"
    run env PATH="$TEST_ROOT/python311-bin:$PATH" "$APP" status
  else
    run "$APP" status
  fi
  [ "$status" -eq 0 ]
  [[ "$output" == *"官方 CLI：v1.0.26"* ]]
  [[ "$output" == *"账号：测试账号"* ]]
  [[ "$output" == *"会员：SVIP"* ]]
  [[ "$output" != *"SyntaxError"* ]]

  run env MOCK_NULL_USER_DATA=1 "$APP" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"账号：未知"* ]]
  [[ "$output" == *"会员：未知"* ]]
}

@test "commands work offline by default and optional auto-update tolerates offline failure" {
  cat > "$TEST_ROOT/bin/curl" <<'SH'
#!/usr/bin/env bash
exit 7
SH
  chmod +x "$TEST_ROOT/bin/curl"

  run "$APP" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"账号：测试账号"* ]]
  [[ "$output" != *"更新检查失败"* ]]

  run env QUARK_BACKUP_AUTO_UPDATE=1 "$APP" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"账号：测试账号"* ]]
  [[ "$output" == *"更新检查失败"* ]]
}

@test "update fetches latest skill safely while preserving auth config" {
  make_skill_zip "1.0.27" "$TEST_ROOT/skill-1.0.27.zip"
  mkdir -p "$QUARK_SKILL_DIR/hermes"
  printf '{"deviceId":"keep-me"}\n' > "$QUARK_SKILL_DIR/hermes/config.json"
  chmod 600 "$QUARK_SKILL_DIR/hermes/config.json"

  cat > "$TEST_ROOT/bin/curl" <<SH
#!/usr/bin/env bash
set -e
out=""
url=""
while ((\$#)); do
  case "\$1" in
    -o) out="\$2"; shift 2 ;;
    http*) url="\$1"; shift ;;
    *) shift ;;
  esac
done
case "\$url" in
  *skill_config*) printf '%s\n' '{"data":{"config":{"qkPanVersion":"1.0.27","qkPan":"https://vendor.example/1.0.27.zip"}}}' ;;
  https://vendor.example/1.0.27.zip) cp "$TEST_ROOT/skill-1.0.27.zip" "\$out" ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$TEST_ROOT/bin/curl"

  run "$APP" update
  [ "$status" -eq 0 ]
  [[ "$output" == *"已更新至"* ]]
  grep -q 'version: 1.0.27' "$QUARK_SKILL_DIR/SKILL.md"
  grep -q '"keep-me"' "$QUARK_SKILL_DIR/hermes/config.json"

  run env MOCK_CLI_VERSION="1.0.27-test" "$APP" update
  [ "$status" -eq 0 ]
  [[ "$output" == *"已是最新版本"* ]]
}

@test "update rejects unsafe zip archives with path traversal or symlinks" {
  make_skill_zip "1.0.28" "$TEST_ROOT/bad-traversal.zip" traversal
  make_skill_zip "1.0.29" "$TEST_ROOT/bad-symlink.zip" symlink

  cat > "$TEST_ROOT/bin/curl" <<SH
#!/usr/bin/env bash
set -e
out=""
url=""
while ((\$#)); do
  case "\$1" in
    -o) out="\$2"; shift 2 ;;
    http*) url="\$1"; shift ;;
    *) shift ;;
  esac
done
case "\$url" in
  *skill_config*) printf '{"data":{"config":{"qkPanVersion":"1.0.29","qkPan":"%s"}}}\n' "\${BAD_ZIP_URL}" ;;
  https://vendor.example/traversal.zip) cp "$TEST_ROOT/bad-traversal.zip" "\$out" ;;
  https://vendor.example/symlink.zip) cp "$TEST_ROOT/bad-symlink.zip" "\$out" ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$TEST_ROOT/bin/curl"

  run env BAD_ZIP_URL="https://vendor.example/traversal.zip" "$APP" update
  [ "$status" -ne 0 ]
  [[ "$output" == *"不安全路径"* ]]

  run env BAD_ZIP_URL="https://vendor.example/symlink.zip" "$APP" update
  [ "$status" -ne 0 ]
  [[ "$output" == *"符号链接"* ]]
}

@test "installer supports curl pipe execution, skips apt when deps exist, and tolerates offline upgrade" {
  mkdir -p "$TEST_ROOT/installer-bin" "$TEST_ROOT/installer-skill/scripts"
  printf '%s\n' '---' 'name: quarkclouddrive' 'version: 1.0.26' '---' > "$TEST_ROOT/installer-skill/SKILL.md"
  : > "$TEST_ROOT/installer-skill/scripts/quark-drive.cjs"

  export APT_CALLED="$TEST_ROOT/apt-called"
  cat > "$TEST_ROOT/installer-bin/apt-get" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${APT_CALLED:?}"
exit 0
SH
  cat > "$TEST_ROOT/installer-bin/curl" <<SH
#!/usr/bin/env bash
set -e
out=""
url=""
while ((\$#)); do
  case "\$1" in
    -o) out="\$2"; shift 2 ;;
    http*) url="\$1"; shift ;;
    *) shift ;;
  esac
done
case "\$url" in
  */quark-backup.sh) cp "$APP" "\$out" ;;
  */README.md) printf '# test\n' > "\$out" ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$TEST_ROOT/installer-bin/apt-get" "$TEST_ROOT/installer-bin/curl"

  run env \
    PATH="$TEST_ROOT/installer-bin:$PATH" \
    QUARK_BACKUP_INSTALL_DIR="$TEST_ROOT/installed" \
    QUARK_BACKUP_HOME="$TEST_ROOT/installer-data" \
    QUARK_SKILL_DIR="$TEST_ROOT/installer-skill" \
    QUARK_BACKUP_LINK="$TEST_ROOT/installer-bin/quark-backup" \
    bash < "$INSTALL_SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" != *"BASH_SOURCE"* ]]
  [[ "$output" == *"跳过 apt 安装"* ]]
  [ ! -f "$APT_CALLED" ]
  [ -x "$TEST_ROOT/installed/quark-backup.sh" ]
  [ -L "$TEST_ROOT/installer-bin/quark-backup" ]
}

@test "installer resolves the current vendor skill URL before downloading" {
  make_skill_zip "9.9.9" "$TEST_ROOT/current-skill.zip"
  mkdir -p "$TEST_ROOT/installer-bin"

  cat > "$TEST_ROOT/installer-bin/apt-get" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$TEST_ROOT/installer-bin/curl" <<SH
#!/usr/bin/env bash
set -e
out=""
url=""
while ((\$#)); do
  case "\$1" in
    -o) out="\$2"; shift 2 ;;
    http*) url="\$1"; shift ;;
    *) shift ;;
  esac
done
case "\$url" in
  */quark-backup.sh) cp "$APP" "\$out" ;;
  */README.md) printf '# test\n' > "\$out" ;;
  *skill_config*) printf '%s\n' '{"data":{"config":{"qkPanVersion":"9.9.9","qkPan":"https://vendor.example/current.zip"}}}' ;;
  https://vendor.example/current.zip) cp "$TEST_ROOT/current-skill.zip" "\$out" ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$TEST_ROOT/installer-bin/apt-get" "$TEST_ROOT/installer-bin/curl"

  run env \
    PATH="$TEST_ROOT/installer-bin:$PATH" \
    QUARK_BACKUP_INSTALL_DIR="$TEST_ROOT/installed-current" \
    QUARK_BACKUP_HOME="$TEST_ROOT/installer-current-data" \
    QUARK_SKILL_DIR="$TEST_ROOT/installer-current-skill" \
    QUARK_BACKUP_LINK="$TEST_ROOT/installer-bin/quark-backup-current" \
    bash < "$INSTALL_SCRIPT"
  [ "$status" -eq 0 ]
  [ -f "$TEST_ROOT/installer-current-skill/SKILL.md" ]
  [ -x "$TEST_ROOT/installer-current-skill/scripts/quark-drive.cjs" ]
  [ "$(stat -c %a "$TEST_ROOT/installer-current-skill")" = "700" ]
}

@test "installer calls apt-get only for missing dependencies" {
  make_skill_zip "1.0.26" "$TEST_ROOT/dep-skill.zip"
  mkdir -p "$TEST_ROOT/installer-bin"

  export APT_CALLED="$TEST_ROOT/apt-missing.log"
  cat > "$TEST_ROOT/installer-bin/apt-get" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${APT_CALLED:?}"
exit 0
SH
  cat > "$TEST_ROOT/installer-bin/curl" <<SH
#!/usr/bin/env bash
set -e
out=""
url=""
while ((\$#)); do
  case "\$1" in
    -o) out="\$2"; shift 2 ;;
    http*) url="\$1"; shift ;;
    *) shift ;;
  esac
done
case "\$url" in
  */quark-backup.sh) cp "$APP" "\$out" ;;
  */README.md) printf '# test\n' > "\$out" ;;
  *skill_config*) printf '%s\n' '{"data":{"config":{"qkPanVersion":"1.0.26","qkPan":"https://vendor.example/dep.zip"}}}' ;;
  https://vendor.example/dep.zip) cp "$TEST_ROOT/dep-skill.zip" "\$out" ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$TEST_ROOT/installer-bin/apt-get" "$TEST_ROOT/installer-bin/curl"

  run env \
    MOCK_NODE_VERSION="v14.0.0" \
    PATH="$TEST_ROOT/installer-bin:$PATH" \
    QUARK_BACKUP_INSTALL_DIR="$TEST_ROOT/installed-dep" \
    QUARK_BACKUP_HOME="$TEST_ROOT/installer-dep-data" \
    QUARK_SKILL_DIR="$TEST_ROOT/installer-dep-skill" \
    QUARK_BACKUP_LINK="$TEST_ROOT/installer-bin/quark-backup-dep" \
    bash < "$INSTALL_SCRIPT"
  [ "$status" -ne 0 ]
  grep -q 'install -y nodejs$' "$APT_CALLED"
  [[ "$output" == *"Node.js 版本过低"* ]]
}

@test "installer fails cleanly without traceback when fresh download fails" {
  mkdir -p "$TEST_ROOT/installer-bin"
  cat > "$TEST_ROOT/installer-bin/curl" <<'SH'
#!/usr/bin/env bash
exit 22
SH
  chmod +x "$TEST_ROOT/installer-bin/curl"

  run env \
    PATH="$TEST_ROOT/installer-bin:$PATH" \
    QUARK_BACKUP_INSTALL_DIR="$TEST_ROOT/installed-fail" \
    QUARK_BACKUP_HOME="$TEST_ROOT/installer-fail-data" \
    QUARK_SKILL_DIR="$TEST_ROOT/installer-fail-skill" \
    QUARK_BACKUP_LINK="$TEST_ROOT/installer-fail-bin/quark-backup" \
    bash "$INSTALL_SCRIPT" < /dev/null
  [ "$status" -ne 0 ]
  [[ "$output" == *"官方 CLI 安装失败"* ]]
  [[ "$output" != *"Traceback"* ]]
}

@test "login handles auto-completion, -118 already authorized, URL extraction, and network error" {
  run env MOCK_LOGIN_MODE=success "$APP" login
  [ "$status" -eq 0 ]
  [[ "$output" == *"夸克网盘授权成功"* ]]
  [[ "$output" == *"账号：测试账号"* ]]

  run env MOCK_LOGIN_MODE=already_authed "$APP" login
  [ "$status" -ne 0 ]
  [[ "$output" == *"你已授权夸克网盘账号"* ]]
  [[ "$output" == *"logout"* ]]
  [[ "$output" == *"unauthorize"* ]]

  run env MOCK_LOGIN_MODE=browser_url "$APP" login
  [ "$status" -ne 0 ]
  [[ "$output" == *"请打开下面的地址，在夸克中确认授权"* ]]
  [[ "$output" == *"https://pan.quark.cn/open/v1/oauth/agent?page_code=demo#/agent-oauth"* ]]
  [[ "$output" != *"[前往授权]"* ]]

  run env MOCK_LOGIN_MODE=network_error "$APP" login
  [ "$status" -ne 0 ]
  [[ "$output" == *"EAI_AGAIN"* ]]
}

@test "login tightens auth config permissions and run_cli enforces umask 077" {
  mkdir -p "$QUARK_SKILL_DIR/hermes" "$QUARK_RUNTIME_DIR/hermes"
  : > "$QUARK_SKILL_DIR/hermes/config.json"
  : > "$QUARK_RUNTIME_DIR/hermes/config.json"
  chmod 644 "$QUARK_SKILL_DIR/hermes/config.json" "$QUARK_RUNTIME_DIR/hermes/config.json"
  run "$APP" login --token test-authorization-code
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$QUARK_SKILL_DIR/hermes/config.json")" = "600" ]
  [ "$(stat -c %a "$QUARK_RUNTIME_DIR/hermes/config.json")" = "600" ]

  run env MOCK_WRITE_CONFIG="$QUARK_SKILL_DIR/hermes/rotated-config.json" "$APP" status
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$QUARK_SKILL_DIR/hermes/rotated-config.json")" = "600" ]
}

@test "unauthorize and logout invoke official CLI and format results" {
  run "$APP" unauthorize
  [ "$status" -eq 0 ]
  [[ "$output" == *"https://pan.quark.cn/open/v1/oauth/agent?revoke_device_id=dev1#/agent-oauth"* ]]
  [[ "$output" == *"登录授权管理"* ]]

  run "$APP" logout
  [ "$status" -eq 0 ]
  [[ "$output" == *"已撤销本机授权并清除本地登录态"* ]]
}

@test "noninteractive setup writes private JSON, normalizes relative paths, and round-trips spaces" {
  mkdir -p "$TEST_ROOT/source with spaces"
  printf x > "$TEST_ROOT/source with spaces/a"
  (
    cd "$TEST_ROOT"
    "$APP" setup --source "./source with spaces" --remote-dir "测试 备份" --local-dir "./local store" --prefix "nightly backup" --schedule weekly --time 02:15 --weekday 3 --keep-local 1
  )
  [ "$(stat -c %a "$XDG_CONFIG_HOME/quark-backup/config.json")" = "600" ]
  run "$APP" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"$TEST_ROOT/source with spaces"* ]]
  [[ "$output" == *"测试 备份"* ]]
  [[ "$output" == *"上传方式：原文件直接上传（不压缩）"* ]]
  [[ "$output" == *"weekly 02:15（星期 3）"* ]]
  run "$APP" run
  [ "$status" -eq 0 ]
  upload_line=$(grep 'quark-drive.cjs upload' "$NODE_CALLS")
  [[ "$upload_line" == *"$TEST_ROOT/source\\ with\\ spaces"* || "$upload_line" == *"$TEST_ROOT/source with spaces"* ]]
  [[ "$upload_line" == *"--parent-fid snapshot-folder"* ]]
}

@test "legacy version-one config keeps archive mode" {
  mkdir -p "$XDG_CONFIG_HOME/quark-backup"
  cat > "$XDG_CONFIG_HOME/quark-backup/config.json" <<JSON
{
  "version": 1,
  "source_paths": ["$TEST_ROOT/source"],
  "remote_dir": "测试备份",
  "schedule": "off",
  "schedule_time": "03:30",
  "weekday": "0",
  "keep_local": "1",
  "local_dir": "$TEST_ROOT/local",
  "archive_prefix": "legacy"
}
JSON
  run "$APP" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"上传方式：压缩包上传"* ]]
}

@test "direct mode uploads source paths without creating an archive" {
  run "$APP" setup --source "$TEST_ROOT/source" --remote-dir 测试备份 --mode direct --schedule off
  [ "$status" -eq 0 ]
  run "$APP" run
  [ "$status" -eq 0 ]
  [[ "$output" == *"原文件已直接上传"* ]]
  create_calls=$(grep -c 'quark-drive.cjs create-folder' "$NODE_CALLS")
  [ "$create_calls" -eq 2 ]
  upload_line=$(grep 'quark-drive.cjs upload' "$NODE_CALLS")
  [[ "$upload_line" == *"$TEST_ROOT/source"* ]]
  [[ "$upload_line" == *"--parent-fid snapshot-folder"* ]]
  [[ "$upload_line" != *".tar.gz"* ]]
  [ ! -d /var/backups/quark-backup ] || ! compgen -G '/var/backups/quark-backup/*.tar.gz' >/dev/null
}

@test "direct mode accepts multiple source paths" {
  mkdir -p "$TEST_ROOT/second"
  printf second > "$TEST_ROOT/second/file.txt"
  run "$APP" setup --source "$TEST_ROOT/source" --source "$TEST_ROOT/second" --remote-dir 测试备份 --mode direct --schedule off
  [ "$status" -eq 0 ]
  run "$APP" run
  [ "$status" -eq 0 ]
  upload_line=$(grep 'quark-drive.cjs upload' "$NODE_CALLS")
  [[ "$upload_line" == *"$TEST_ROOT/source"* ]]
  [[ "$upload_line" == *"$TEST_ROOT/second"* ]]
}

@test "backup creates archive, uploads it, and keeps local copy" {
  run "$APP" setup --source "$TEST_ROOT/source" --remote-dir 测试备份 --mode archive --local-dir "$TEST_ROOT/local" --prefix smoke --schedule off --keep-local 1
  [ "$status" -eq 0 ]
  run "$APP" run
  [ "$status" -eq 0 ]
  [[ "$output" == *"备份已上传到 夸克网盘/测试备份"* ]]
  archive=$(printf '%s\n' "$TEST_ROOT"/local/smoke-*.tar.gz)
  [ -f "$archive" ]
  [ "$(stat -c %a "$archive")" = "600" ]
  run tar -tzf "$archive"
  [ "$status" -eq 0 ]
  [[ "$output" == *"source/file.txt"* ]]
}

@test "backup removes local copy when keep-local is zero" {
  run "$APP" setup --source "$TEST_ROOT/source" --remote-dir 测试备份 --mode archive --local-dir "$TEST_ROOT/local" --prefix cleanup --schedule off --keep-local 0
  [ "$status" -eq 0 ]
  run "$APP" run
  [ "$status" -eq 0 ]
  [[ "$output" == *"本地临时压缩包已清理"* ]]
  run bash -c 'compgen -G "$1/cleanup-*.tar.gz" >/dev/null' _ "$TEST_ROOT/local"
  [ "$status" -ne 0 ]
}

@test "setup rejects virtual filesystem sources" {
  run "$APP" setup --source /proc --remote-dir bad --schedule off --keep-local 0
  [ "$status" -ne 0 ]
  [[ "$output" == *"不支持备份虚拟系统目录"* ]]
}

@test "setup rejects local archive directory inside source" {
  run "$APP" setup --source "$TEST_ROOT/source" --remote-dir bad --mode archive --local-dir "$TEST_ROOT/source/backups" --schedule off --keep-local 0
  [ "$status" -ne 0 ]
  [[ "$output" == *"递归打包"* ]]
}

@test "schedule writes absolute script path and PATH, is idempotent, and disable preserves unrelated lines" {
  cat > "$TEST_ROOT/bin/crontab" <<'SH'
#!/usr/bin/env bash
store="${TEST_CRONTAB:?}"
case "${1:-}" in
  -l) [[ -f "$store" ]] && cat "$store" || exit 1 ;;
  -r) rm -f "$store" ;;
  *) cp "$1" "$store" ;;
esac
SH
  chmod +x "$TEST_ROOT/bin/crontab"
  export TEST_CRONTAB="$TEST_ROOT/crontab"
  printf '5 5 * * * unrelated-command\n' > "$TEST_CRONTAB"
  run "$APP" setup --source "$TEST_ROOT/source" --remote-dir 测试备份 --schedule daily --time 04:17 --keep-local 0
  [ "$status" -eq 0 ]
  (
    cd "$REPO_ROOT"
    ./quark-backup.sh schedule
    ./quark-backup.sh schedule
  )
  [ "$(grep -c '^# BEGIN QUARK-BACKUP$' "$TEST_CRONTAB")" -eq 1 ]
  grep -q '^5 5 \* \* \* unrelated-command$' "$TEST_CRONTAB"
  grep -q "PATH=.*$TEST_ROOT/bin" "$TEST_CRONTAB"
  grep -q "$REPO_ROOT/quark-backup.sh run" "$TEST_CRONTAB"
  run "$APP" disable
  [ "$status" -eq 0 ]
  ! grep -q 'QUARK-BACKUP' "$TEST_CRONTAB"
  grep -q '^5 5 \* \* \* unrelated-command$' "$TEST_CRONTAB"
}
