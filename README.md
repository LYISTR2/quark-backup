# 夸克网盘一键交互式备份

基于夸克官方 `quarkclouddrive` CLI 的 Linux 服务器备份封装。它不重新实现夸克协议，只调用官方 CLI 完成账号授权、目录创建和断点续传上传。

安装器会先查询夸克官方 `skill_config` 获取当前最新版 Skill；只有官方版本接口临时不可用时，才回退到内置的 `1.0.26` 安装包。所有下载的压缩包都会先做 ZIP 路径穿越与符号链接校验后再安装。安装完成后日常备份默认不主动联网自更新（避免弱网阻塞或上游变动打断定时任务），可随时运行 `quark-backup update` 安全升级官方 CLI，或通过 `QUARK_BACKUP_AUTO_UPDATE=1` 开启每次运行前自动检查更新。

> **目标机器不需要安装 Hermes、OpenClaw 或任何 AI 智能体。** 安装器会把官方 CLI 作为私有运行依赖安装到当前用户目录；脚本只设置官方 CLI 所需的 Hermes 兼容渠道标识，不会安装、启动或调用 Hermes Agent。

## 支持环境

- Debian / Ubuntu
- root 权限（安装系统依赖与写入 `/opt/quark-backup`、`/usr/local/bin/quark-backup`）
- 可访问夸克网盘和 GitHub
- 安装器会按需检测并仅安装缺失的依赖（Node.js >= 16、curl、unzip、Python 3、tar、cron、util-linux）；若本机已安装满足条件的 Node.js 等工具会直接复用

## 功能

- 终端交互式授权夸克账号（兼容无头服务器授权码登录及桌面环境浏览器 OAuth 登录）
- 支持通过 `logout` / `unauthorize` 解除授权与切换账号
- 选择一个或多个本地文件/目录（自动规范化为绝对路径）
- 默认按原文件/原目录结构直接上传，不生成压缩包
- 需要单文件归档时仍可切换为 `archive` 压缩模式
- 每日或每周定时备份（crontab 自动写入绝对脚本路径与包含 Node.js 的 `PATH`）
- 压缩模式下，上传成功后自动清理本地临时包，或按需保留
- 并发锁，避免多个备份任务重叠
- 配置及授权文件权限收紧为 `600`（CLI 调用在 `umask 077` 下运行，Token 轮换后权限不回退）
- 支持 `quark-backup update` 安全更新官方 CLI，并保留已有登录态
- 无智能体、无 API Key、无常驻服务

## 一键安装

在 Debian/Ubuntu 服务器上以 root 执行：

```bash
curl -fsSL https://raw.githubusercontent.com/LYISTR2/quark-backup/v1.2.0/install.sh | bash
```

如果希望先审查再执行：

```bash
git clone https://github.com/LYISTR2/quark-backup.git
cd quark-backup
bash install.sh
```

安装完成后运行：

```bash
quark-backup
```

第一次选择 **“登录 / 授权”**：

1. 脚本输出夸克授权地址（桌面环境若成功唤起浏览器并完成确认则会自动结束）。
2. 在任意手机或电脑浏览器打开并确认授权。
3. 把页面显示的授权码粘贴回服务器终端。
4. 授权成功后即可设置备份路径和定时计划。

授权是按机器保存的，**不要把本机授权配置复制到另一台机器**；每台机器分别授权一次。如需切换夸克账号，先运行 `quark-backup logout`（直接撤销本机授权并清除本地登录态）或 `quark-backup unauthorize`（获取夸克 App 解绑链接），再重新运行 `quark-backup login`。

## 常用命令

```bash
# 打开菜单
quark-backup

# 登录授权（也可直接传入授权码）
quark-backup login
quark-backup login <授权码>

# 撤销本机授权并清除本地登录态（切换账号前使用）
quark-backup logout

# 获取夸克 App 解除授权地址
quark-backup unauthorize

# 查看账号、官方 CLI 版本、配置和定时状态
quark-backup status

# 交互设置备份
quark-backup setup

# 非交互设置示例
quark-backup setup \
  --source /etc \
  --source /opt/my-app/data \
  --remote-dir 服务器备份 \
  --mode direct \
  --schedule daily \
  --time 03:30 \
  --install-cron

# 立即备份
quark-backup run

# 关闭定时任务
quark-backup disable

# 手动检查并安全更新夸克官方 CLI（加 --force 强制重装最新版）
quark-backup update
```

### 上传模式

- `direct`：默认模式。每次运行会在目标目录下创建带主机名和时间的子目录，文件按原格式递归上传并保留目录结构，不占用额外本地压缩空间。
- `archive`：先生成一个 `tar.gz` 再上传，适合希望每次备份只有一个文件的情况。

已有旧配置会继续保持压缩模式；重新运行 `quark-backup setup`，把上传方式选为 `direct` 即可切换为不压缩上传。

### 环境变量

- `QUARK_SKILL_DIR`：自定义夸克官方 Skill 目录
- `QUARK_BACKUP_KEEP_LOCAL`：压缩模式下保留本地压缩包（`1` / `0`）
- `QUARK_BACKUP_AUTO_UPDATE`：设为 `1` 时每次命令执行前自动联网检查官方 CLI 更新（默认 `0`）
- `QUARK_BACKUP_LOG_FILE`：自定义定时任务日志文件路径（root 默认 `/var/log/quark-backup.log`，非 root 默认 `~/.local/share/quark-backup/quark-backup.log`）

## 文件位置

- 主程序：`/opt/quark-backup/quark-backup.sh`
- 命令入口：`/usr/local/bin/quark-backup`
- 官方 CLI 私有依赖：`~/.local/share/quark-backup/vendor/quarkclouddrive/`
- 官方 CLI 运行及授权目录：`~/.local/share/quark-backup/runtime/`
- 设置：`~/.config/quark-backup/config.json`
- 压缩模式默认本地临时包：`/var/backups/quark-backup/`
- 定时日志：`/var/log/quark-backup.log`（非 root 用户默认在 `~/.local/share/quark-backup/quark-backup.log`）

## 安全说明

- 仓库不包含夸克账号授权信息、Cookie、Token 或备份内容。
- 安装与 `quark-backup update` 均先校验 ZIP 路径穿越和符号链接，再更新 `scripts/`、`SKILL.md` 与 `references/`，不依赖上游安装脚本的无校验解压。
- 初次安装优先从夸克官方版本接口解析最新 Skill 下载地址，内置 `1.0.26` 仅作为离线回退入口。
- 上传内容不是端到端加密文件，其访问安全依赖夸克账号和官方传输通道。
- 不要直接打包正在写入的 MySQL/PostgreSQL 数据目录作为一致性备份；应先使用数据库原生工具导出快照，再备份快照文件。

## 测试

```bash
bash -n install.sh quark-backup.sh
shellcheck -x install.sh quark-backup.sh
bats tests/quark-backup.bats
```
