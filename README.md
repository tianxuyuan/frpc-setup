# frpc-setup

frp 内网穿透客户端一键部署（macOS / Linux / Windows），复用已有 frps 服务端。
自包含、幂等、可脱离 Claude Code 单独运行。核心是 `setup_frpc.sh`（macOS/Linux）与 `setup_frpc.ps1`（Windows）两个单文件脚本，共用同一套端口分配/登记簿/迁移规则。

> 本仓库公开，只含通用工具与文档；部署环境参数（ECS 地址等）运行时经 `--host` 传入，不入库。

## 一键部署（任意新设备，一行命令，永久有效）

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/tianxuyuan/frpc-setup/main/setup_frpc.sh)
```

命令不含 IP——运行时交互输入**中继机地址**（本机有旧配置可回车保留）、**额外映射端口**（回车跳过；默认映射 SSH 22 + agent 5190 TCP/UDP），首次再输一次 ECS 密码（不回显、不进历史），之后全自动：端口自动分配（多设备避让）→ 安装 frpc → 开机自启 → 端到端验证 → 打印连接命令。**更换中继机后同一条命令照用**，输新 IP 即自动迁移（旧端口保留）。

预置参数跳过交互（自动化场景）：`bash setup_frpc.sh --host <IP> --forward 5900/tcp`

## 快速开始（已有本地脚本）

```bash
bash setup_frpc.sh --host <ECS公网IP> [--user root] [--forward <本机端口>[/tcp|/udp|/both]]...
# 例：映射本机 VNC(5900) → bash setup_frpc.sh --host <ECS_IP> --forward 5900/tcp
# 先预览（只读不改）：加 --dry-run
```

- 默认映射：**SSH 22/tcp 始终创建**；**5190(agent) TCP+UDP 默认创建**（`--no-agent` 跳过；显式 `--forward 5190/tcp` 等可覆盖协议）。其余端口经 `--forward` 显式指定
- 认证：优先 SSH 密钥；未授权时**交互提示输入 ECS 密码**（不回显、不进 shell 历史），自动推公钥后全程免密；自动化场景可用 `FRP_ECS_PASSWORD` 环境变量。推送工具 sshpass / expect / python3 任一即可
- 远程端口在 frps 的 allowPorts 内**自动分配并避让已占用端口**，多设备共用同一中继无需手动规划
- 开机自启：macOS LaunchAgent `com.frpc` / Linux systemd `frpc.service`
- 端到端验证自动完成；唯一可能的手动步骤是云安全组放行新端口（脚本会精确提示）

## Windows 设备（PowerShell 版）

```powershell
# 一键部署（交互输入中继地址+密码后全自动；RDP 3389 默认映射）
[Net.ServicePointManager]::SecurityProtocol = 'Tls12'
irm https://raw.githubusercontent.com/tianxuyuan/frpc-setup/main/setup_frpc.ps1 -OutFile "$env:TEMP\setup_frpc.ps1"
powershell -ExecutionPolicy Bypass -File "$env:TEMP\setup_frpc.ps1"
# 预置参数/预览：powershell -ExecutionPolicy Bypass -File setup_frpc.ps1 -EcsHost <IP> [-Forward 5190/tcp] [-DryRun]
```

- 默认映射 **RDP 3389/tcp**（管理员运行时会自动开启远程桌面；家庭版无 RDP 服务端，会警告）；检测到 sshd(22) 监听时额外映射 SSH
- 自启：管理员 → 计划任务 `frpc`（SYSTEM，开机即跑无需登录）；非管理员 → 当前用户登录时运行
- 认证：优先 SSH 密钥（Win10 1803+ 自带 OpenSSH 客户端，缺失时尝试自动安装）；未授权时由 ssh 交互提示输密码，自动化场景用 `$env:FRP_ECS_PASSWORD`（经 Posh-SSH 推公钥）
- `-LocalIP <局域网IP>`：把 frpc 装在常开机器上、转发另一台设备的端口（如另一台 Windows 的 3389）
- 部署完成后外网远程桌面：`mstsc /v:<ECS_IP>:<分配的远程端口>`（以脚本输出为准）
- 与 macOS/Linux 设备共用同一中继：端口自动避让 + ECS 登记簿保护离线设备端口，规则完全一致
- **安全提醒**：公网暴露 RDP 会被持续爆破，务必强密码；访问端 IP 固定时建议在云安全组限制来源 IP

## macOS 局域网跳板（转发另一台设备的端口）

在常开 Mac 上把同局域网其他设备的服务（如 VNC）经中继暴露：macOS"本地网络"隐私权限会拦截 launchd 拉起的 frpc 直连局域网，需改用 Apple 签名的 `/usr/bin/ssh` 做本地转发跳板（launchd 常驻 `ssh -N -L`），frpc 只连 127.0.0.1。架构、plist 模板、三级验证与踩坑记录（TCC 拦截、企业终端安全软件按目的 IP 本地拦截、二进制误删 exit 78）见 **[docs/macos-lan-hop.md](docs/macos-lan-hop.md)**。Windows 直接用 `-LocalIP`，无此问题。

## 作为 Claude Code skill 使用

```bash
git clone https://github.com/tianxuyuan/frpc-setup.git ~/.claude/skills/frpc-setup   # 安装
git -C ~/.claude/skills/frpc-setup pull                                               # 更新
```

对话中说"搭建 frpc / 接入 frp 隧道 / 复用 frp 方案"即可触发，流程见 SKILL.md。

## 多设备共用一台中继

- 每台设备唯一标签（主机名+随机后缀，持久化在 `~/frp/device_tag`），代理名不冲突
- 端口分配读取 frps allowPorts + ECS 实时监听 + 本机已保留端口 + **ECS 端登记簿**（`/etc/frp/allocations.tsv`），自动避让；离线设备的端口也受保护，不会被新设备抢占
- 登记簿在部署成功后自动创建/更新（flock 原子合并，保留其他设备记录、重写本机记录）
- 残余边界：两台设备同时跑脚本可能撞号（失败方重跑即可）；永久退役设备需手动清理登记簿

## 中继机更换（ECS 迁移）

中继无状态，旧机器释放不丢数据。新购 ECS 后放行安全组（22、7000、远程端口段），每台设备重跑一行命令换 `--host <新IP>` 即可：脚本自动在新 ECS 安装 frps、备份本地旧配置、**旧端口原样保留**（被占/越界才改）、重建隧道。客户端连接地址只变 IP、端口不变。详见 SKILL.md。

## 安全设计

- frps token 运行时从服务端拉取，仅写入受保护的 `~/frp/frpc.toml`（Unix 600 / Windows ACL 仅当前用户+SYSTEM），不回显、不进日志
- 密码只经环境变量或终端交互输入（不回显、不进历史）；配置文件 600 权限
- 对已有 frps 服务端只读复用，不修改服务端配置
- 公网暴露的服务（如 VNC）务必设置强密码；VNC 明文协议，高安全场景建议改走 SSH 本地转发