---
name: frpc-setup
description: 在新设备上一键搭建 frp 内网穿透客户端（frpc）隧道，复用现有 ECS frps 服务端。当用户说"搭建frpc"、"接入frp隧道"、"新设备配置内网穿透"、"复用frp方案"、"把这台设备连到ECS隧道"、"Windows远程桌面走frp"时使用。只需 ECS 登录信息即可全自动：SSH认证→frps检查/安装→token拉取→端口自动分配→frpc安装→开机自启→端到端验证。支持 macOS、Linux（setup_frpc.sh）与 Windows（setup_frpc.ps1，默认映射 RDP 3389）。
---

# frpc 隧道一键搭建

本 skill 的核心是同目录下的 `setup_frpc.sh`（macOS/Linux）与 `setup_frpc.ps1`（Windows），均自包含、幂等、可脱离 Claude Code 单独运行，共用同一套端口分配/登记簿/迁移规则。
你的职责是：收集参数 → 执行脚本 → 解读结果 → 向用户汇报。**不要自己手写配置或重实现脚本逻辑。**
目标设备是 Windows 时走下方「Windows 设备」节，其余步骤（dry-run 先行、结果解读、安全红线）两版通用。

## 执行步骤

1. **收集信息**（缺什么问什么，已知则不问）：
   - ECS 公网地址（`--host` 可省略：脚本交互提示输入，本机有旧配置时回车保留默认；自动化场景必须传 `--host`。须向用户确认地址，不要默认。本机历史部署参数见 `ENVIRONMENT.local.md`，该文件不入库）
   - ECS 登录用户（默认 root）与 SSH 端口（默认 22）
   - 认证方式，按优先级：
     a. 本机已有可登录该 ECS 的 SSH 密钥 → 直接跑
     b. 交互输入（2026-11-26 起默认兜底）：密钥未授权时脚本在终端提示输入 ECS 密码（不回显、不进 shell 历史），推公钥后全程免密。注意 Claude Code 的 Bash 工具无 TTY，此路径需用户用 `!` 前缀自己跑
     c. 用户愿意手动授权 → 让用户在输入框执行 `! ssh-copy-id -i ~/.ssh/id_ed25519.pub <user>@<host>`（密码由用户交互输入，不进对话记录）
     d. 自动化场景 → 用环境变量方式传入（见下），并提醒用户密码若已出现在会话中、建议事后修改
   - 需要额外映射的本机端口（可选，如 macOS 屏幕共享/VNC → `--forward 5900/tcp`）。默认映射（2026-12-17 起）：SSH 22/tcp 始终创建 + 5190(agent) TCP+UDP 默认创建；`--no-agent` 跳过 5190，显式 `--forward 5190/tcp` 等可覆盖协议

2. **先 dry-run 预览**（只读，不修改任何东西）：
   ```bash
   bash <skill目录>/setup_frpc.sh --host <HOST> --user <USER> --dry-run [--forward <PORT>]...
   ```
   检查输出的端口分配计划是否合理：新映射的 remotePort 不得与已有映射或其他设备冲突（分配逻辑会自动避开；若发现冲突说明脚本有 bug，先修脚本再部署，不要手写配置绕过）。

3. **正式执行**：
   ```bash
   bash <skill目录>/setup_frpc.sh --host <HOST> --user <USER> [--forward <PORT>]...
   ```
   密码认证场景（仅此场景才用环境变量，避免密码进入命令行参数）：
   ```bash
   FRP_ECS_PASSWORD='<密码>' bash <skill目录>/setup_frpc.sh --host <HOST> ...
   ```
   脚本会自动推送公钥并立即改用密钥认证，密码不落盘、不回显。
   执行可能需要几分钟（下载 frp 包），Bash 超时建议设 300000ms 以上。

4. **解读结果并汇报**：
   - 成功标志：输出 `部署完成`，且每条 TCP 映射有 `PASS | 公网 ...` 行。
   - 若出现 `大概率是云安全组未放行 <port>` 警告：明确告诉用户去阿里云控制台 → ECS → 安全组 → 入方向放行对应端口（TCP/UDP），这是唯一无法自动化的步骤（需要云账号凭证）。放行后重跑脚本即可验证。
   - 若 SSH 认证失败：引导用户走步骤 1b 手动 ssh-copy-id。
   - 向用户复述最终映射表和外网 SSH 命令（脚本末尾已打印）。

## Windows 设备（setup_frpc.ps1）

在 Windows 设备的 PowerShell 中执行（参数用 PowerShell 风格）：

```powershell
# 先 dry-run 预览（只读）
powershell -ExecutionPolicy Bypass -File <skill目录>\setup_frpc.ps1 -EcsHost <HOST> -DryRun [-Forward <PORT>]...
# 正式执行
powershell -ExecutionPolicy Bypass -File <skill目录>\setup_frpc.ps1 -EcsHost <HOST> [-Forward <PORT>]...
```

与 bash 版的差异：
- **默认映射 RDP 3389/tcp**（代理名 `rdp-<设备标签>`）；检测到目标 22 监听才额外映射 SSH。管理员运行时自动开启远程桌面（家庭版除外，会警告）。
- **`-LocalIP <局域网IP>`**：frpc 装在常开机器上、转发另一台设备的端口（如局域网另一台 Windows 的 3389），此时不做本机 RDP 检查/开启。
- 认证：密钥优先；未授权时**由 ssh 自己提示输密码**（需要真实交互终端，Claude Code 内无 TTY 时让用户在自己的 PowerShell 窗口跑，或用 `!` 前缀）；自动化场景 `$env:FRP_ECS_PASSWORD`（经 Posh-SSH 模块推公钥，首次自动 Install-Module CurrentUser）。
- 自启：管理员 → 计划任务 `frpc`（SYSTEM，开机即跑）；非管理员 → 当前用户登录时运行（注销即停，脚本会警告）。重启：`Restart-ScheduledTask frpc`。
- 日志走 frpc 内置 `log.to`（`~\frp\frpc.log`，保留 7 天），验证逻辑与 bash 版相同。
- 配置文件 ACL 等效 600：仅当前用户 + SYSTEM（计划任务需读取）。
- 成功后外网 RDP：`mstsc /v:<HOST>:<远程端口>`（以脚本输出为准）。**提醒用户：公网 RDP 会被持续爆破，务必强密码，访问端 IP 固定时建议安全组限源。**
- 无 tar 的旧 Windows（Win10 1803 前）无法走"全新 ECS 自动装 frps"路径，脚本会明确报错；已有 frps 时不受影响。

## macOS 转发局域网其他设备的端口（ssh 跳板）

`setup_frpc.sh` 目前只映射**本机**端口（localIP 固定 127.0.0.1）。要在常开 Mac 上转发同局域网另一台设备的服务（如 VNC），**不能**把 frpc 的 localIP 直接写成局域网 IP——macOS"本地网络"隐私权限（TCC）会拦截 launchd 拉起的第三方二进制访问局域网（`no route to host`，且 frpc 不出现在授权列表），Apple 签名系统二进制（ssh/nc）豁免。

解法：launchd 常驻 `com.frp-ssh-hop`（`/usr/bin/ssh -N -L 127.0.0.1:<跳板端口>:127.0.0.1:<目标端口> <用户>@<局域网IP>`，免密），frpc 代理指向 127.0.0.1:<跳板端口>。完整步骤、plist 模板、三级验证与踩坑记录见 **`docs/macos-lan-hop.md`**。此为手动补充流程，脚本幂等重跑会保留手动追加的映射；部署后须把映射补进 ECS 登记簿。Windows 无此问题，直接用 `-LocalIP`。

## 安全红线（必须遵守）

- token 由脚本运行时从 ECS 拉取，**禁止**把 token 打印到对话、写入其他文件或提交到任何仓库。
- 密码只经 `FRP_ECS_PASSWORD` 环境变量传递；**禁止**写入脚本、配置文件、日志或命令行历史可见的位置。
- 配置文件权限必须是 600（脚本已保证，不要改动）。
- 不要修改 ECS 上已有的 `/etc/frp/frps.toml`（脚本对已有服务端只读复用）。

## 多设备说明

- 每台设备有唯一代理名（设备标签 = 主机名 + 随机后缀，持久化在 `~/frp/device_tag`）。
- 远程端口自动分配：占用集 = ECS 实际监听端口 ∪ 本机已有配置保留的远程端口，既避开其他设备，也避免撞本机已有映射。
  （2026-11-26 修复：旧逻辑把本机保留端口从占用集排除，新映射曾分到已被 SSH 占用的 20022，frps 会拒绝 remotePort 重复的代理。已有映射经幂等复用不走分配逻辑，故保留端口必须留在占用集中。）
  allowPorts 以 frps.toml 实际配置为准；脚本对全新服务端的默认方案为 20022(SSH)、5190、20000-20100，首台设备 SSH 优先 20022，后续设备自动落到空闲端口。
- 重复执行幂等：保留已有映射的名称与端口，只新增 `--forward` 请求的映射与默认的 5190（若尚无）。
- 删除映射：手动编辑 `~/frp/frpc.toml` 后重跑脚本（删除默认 5190 映射需加 `--no-agent`，否则重跑会重新创建）。
- **离线端口保护（2026-11-26 加固）**：ECS 端登记簿 `/etc/frp/allocations.tsv`（600 权限）记录各设备分配；占用集 = ECS 实时监听 ∪ 本机保留端口 ∪ 登记簿全部端口，离线设备端口不会被抢占。部署成功后在 flock 下原子更新：保留其他设备记录、重写本机记录（自动清理已删映射）。不修改 frps.toml。
- 残余边界：① 两台设备同时运行脚本仍可能撞号（frps 拒绝后注册失败，重跑即重新分配）；② 设备永久退役后其登记记录需手动清理（编辑 ECS 的 allocations.tsv）；③ 登记簿写入失败只警告，不影响已建成隧道。

## GitHub 分发（公开仓库，2026-11-26 建立）

仓库：`tianxuyuan/frpc-setup`（**公开**，只含通用工具与文档；ECS 地址/映射清单等部署环境参数剥离在各机 `ENVIRONMENT.local.md`，不入库——SPEC1）。

```bash
# 任意新设备一键部署（含下载；交互输入中继地址+端口+密码后全自动，命令不含 IP，换机仍可用）
bash <(curl -fsSL https://raw.githubusercontent.com/tianxuyuan/frpc-setup/main/setup_frpc.sh)
# 自动化/跳过交互：--host <ECS公网IP> [--forward <端口>[/tcp|/udp|/both]]...
# 有 Claude Code 的设备：克隆为 skill
git clone https://github.com/tianxuyuan/frpc-setup.git ~/.claude/skills/frpc-setup
# 更新到最新版
git -C ~/.claude/skills/frpc-setup pull
```

本机 skill 目录即仓库工作区，修改后 `git add/commit/push` 即可同步给所有设备。**提交前必须扫描环境信息（ECS IP/出口 IP/映射清单/token），git 历史亦不得含敏感内容。**

## 无 Claude Code 的设备

直接把脚本单文件拷到目标设备执行即可（scp / U盘均可）：macOS/Linux 用 `setup_frpc.sh`，Windows 用 `setup_frpc.ps1`，用法见 `--help` / `-Help`：
```bash
scp ~/.claude/skills/frpc-setup/setup_frpc.sh <device>:~/
ssh <device> 'bash ~/setup_frpc.sh --host <ECS_IP>'
```

## 中继机更换（ECS 迁移，2026-11-26 起支持）

中继无状态：token 重新生成、登记簿随设备重新部署自动重建，旧 ECS 释放不丢数据。

1. 新购 ECS（Linux + systemd，可 root 密码登录），记下新公网 IP。
2. 新 ECS 安全组放行：22、7000（frps bindPort）及远程端口段（默认方案 20022、5190、20000-20100）——唯一手动步骤。
3. 每台设备重跑一行命令（`--host <新IP>`，--forward 参数随意，旧映射会自动全部迁移）：
   脚本自动：新 ECS 无 frps 则全新安装 → 本地旧配置备份为 frpc.toml.bak.* → **迁移模式旧端口原样保留**（新服务器上被占/越界才改，TCP+UDP 成对同号保持）→ 重建隧道 → 更新登记簿。
4. 客户端连接地址**只变 IP、端口不变**（以脚本输出为准）。
5. 建议在旧 ECS 释放前完成迁移（重叠期零停机）；释放后未迁移设备的 frpc 自动重试，无副作用。

本地无冲突保证：旧配置自动备份、服务重新注册、frpc 仅出站连接不占本地端口；dry-run 不产生备份文件。

## 通用环境事实

- macOS 客户端服务名 `com.frpc`（LaunchAgent），Linux 为 `frpc.service`（systemd），Windows 为计划任务 `frpc`（管理员=SYSTEM 开机触发 / 非管理员=用户登录触发）。
- macOS 自带 nc 在 stdin EOF 后不等响应，验证 banner 必须用 python3（脚本已处理）。
- 客户端 `loginFailExit = false` + 服务 KeepAlive/Restart=always：服务端短暂失联会自动重连。
- macOS VNC/屏幕共享用 TCP 5900，由 launchd 按需监听（ps 里看不到常驻进程属正常）；同局域网设备直连内网 IP:5900 即可，无需走 frp。非 Apple VNC 客户端还需在 系统设置→共享→屏幕共享ⓘ 勾选"VNC 显示程序可以使用密码控制屏幕"并设强密码（公网暴露时尤其重要）。
- 本机部署环境参数（ECS 地址、allowPorts 实际值、映射清单、事件记录）见 `ENVIRONMENT.local.md`（已 gitignore，不入库）。

## 故障排查：新建连接被定向关闭（2026-11-26 真实案例泛化）

- 症状：ECS SSH 端口 TCP 可连但 `kex_exchange_identification: Connection closed by remote host`；frpc 新登录 `connect to server error: EOF`；隧道访客连接被空响应关闭；**但已建立的控制连接正常、到其他目的地的新连接也正常** → 源 IP 被 ECS 侧安全层定向封锁新建连接。
- 排查顺序：① 换源 IP 测试（手机蜂窝网连隧道端口）区分"源 IP 被封"与"ECS 故障"；② 本机出口若走共享代理/VPN（出口 IP 属云厂商段），可能被云安全中心防暴力破解连坐封禁——断开代理用宽带直连重试；③ 云控制台 Workbench/VNC 登录 ECS（走内部通道不受源 IP 封锁影响）查 sshd 状态、fail2ban、磁盘/内存、云安全中心拦截记录。
- frpc `loginFailExit=false` + KeepAlive：封锁解除后自动重连恢复，无需人工干预。
- 教训：ECS 暴露 root+密码登录会持续被公网爆破，既占满 sshd 未认证连接槽（MaxStartups 丢包），也易触发云安全中心封禁。建议强密码+fail2ban；若不需要一键部署，可收紧安全组 22 到可信 IP 并禁用密码登录。

## 故障排查：访问端本地终端安全软件拦截（2026-12-01 真实案例泛化）

- 症状：中继侧验证全通，但某台访问端连中继代理端口数据被丢弃。若该端装有企业零信任/SASE 类网络扩展，拦截可能**按目的 IP** 在本地生效（与走不走 VPN 接口无关）：TCP connect 毫秒级失败（如 `Bad file descriptor`，本地内容过滤器特征）、UDP sendto 成功但无响应、**ICMP 放行**（ping 正常，易误判网络通畅）。
- 排查顺序：本机 TCP/UDP 超时/异常先怀疑本地安全软件（换目的 IP 对照 + ping 对照），再查服务器侧；端到端验证改从中继机本地探测（见 docs/macos-lan-hop.md 三级验证）。
- 红线：不得绕过企业安全策略（SPEC1），需要访问走安全审批，或换不受管控的设备做访问端。