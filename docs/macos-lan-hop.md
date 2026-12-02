# macOS 局域网跳板：用本机 frpc 转发同局域网其他设备的端口

> 2026-11-28 真实部署泛化。适用：frpc 装在一台常开 Mac 上，把**另一台局域网设备**的服务（如 VNC 5900）经中继暴露到公网。
> Windows 无此问题，直接用 `setup_frpc.ps1 -LocalIP <局域网IP>`；macOS 必须走本文的 ssh 跳板方案。

## 为什么不能直接写 localIP = 局域网IP

macOS 的"本地网络"隐私权限（TCC）会拦截 **launchd 拉起的第三方二进制**访问局域网：

- frpc 直连局域网设备报 `no route to host`（ping 可能正常，极具迷惑性）；
- frpc **不会出现在** 系统设置 → 隐私与安全性 → 本地网络 的授权列表里，无法手动勾选；
- 直接向 TCC 数据库写入路径记录无效（launchd 守护进程场景不走常规授权弹窗）。

**Apple 签名的系统二进制（`/usr/bin/ssh`、`/usr/bin/nc` 等）豁免此限制。** 这是整个方案的支点。

## 架构

```
公网客户端 ──> 中继 frps:<远程端口>
                  │ (frp 隧道)
                  ▼
        常开 Mac 上的 frpc ──> 127.0.0.1:<跳板端口>     ← frpc 只连回环，不触发 TCC
                                     │
                          launchd: com.frp-ssh-hop
                          /usr/bin/ssh -N -L 127.0.0.1:<跳板端口>:127.0.0.1:<目标端口> <用户>@<局域网IP>
                                     │ (ssh 加密隧道，系统二进制豁免 TCC)
                                     ▼
                          目标设备 127.0.0.1:<目标端口>（如 VNC 5900）
```

额外收益：局域网段流量被 ssh 加密（VNC 本身是明文协议）。

## 部署步骤

前提：目标设备已开启对应服务（macOS 目标机需在 系统设置 → 通用 → 共享 打开"远程登录"，VNC 则开"屏幕共享"）。

### 1. 本机到目标设备免密

```bash
ssh-copy-id -i ~/.ssh/id_ed25519.pub <用户>@<局域网IP>
# 验证（必须免密成功，launchd 里无法交互输密码）：
ssh -o BatchMode=yes <用户>@<局域网IP> 'echo OK'
```

### 2. ssh 跳板 LaunchAgent

写入 `~/Library/LaunchAgents/com.frp-ssh-hop.plist`（替换全部 `<占位符>`；跳板端口选一个本机空闲端口，如 15900）：

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.frp-ssh-hop</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/bin/ssh</string>
    <string>-N</string>
    <string>-o</string><string>BatchMode=yes</string>
    <string>-o</string><string>ExitOnForwardFailure=yes</string>
    <string>-o</string><string>ServerAliveInterval=30</string>
    <string>-o</string><string>ServerAliveCountMax=3</string>
    <string>-o</string><string>StrictHostKeyChecking=accept-new</string>
    <string>-L</string><string>127.0.0.1:<跳板端口>:127.0.0.1:<目标端口></string>
    <string><用户>@<局域网IP></string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>StandardOutPath</key><string><HOME>/frp/ssh-hop.log</string>
  <key>StandardErrorPath</key><string><HOME>/frp/ssh-hop.log</string>
</dict>
</plist>
```

参数要点：
- 必须用**绝对路径 `/usr/bin/ssh`**（系统签名二进制才豁免 TCC）；
- `ExitOnForwardFailure=yes`：转发建不起来就退出，交给 `KeepAlive` 重试，避免"进程活着但端口没通"的假健康；
- `ServerAliveInterval/CountMax`：目标机休眠/断网后 ~90s 内感知并重连；
- `BatchMode=yes`：禁止任何交互提示，认证问题直接失败进日志。

```bash
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.frp-ssh-hop.plist
# 旧式写法: launchctl load ~/Library/LaunchAgents/com.frp-ssh-hop.plist
```

### 3. frpc 增加指向跳板的代理

在 `~/frp/frpc.toml` 追加（命名建议 `p<目标端口>-tcp-<目标设备名>-<本机标签后缀>`，与脚本风格一致）：

```toml
[[proxies]]
name = "p<目标端口>-tcp-<目标设备标签>"
type = "tcp"
localIP = "127.0.0.1"
localPort = <跳板端口>          # 注意：是跳板端口，不是目标服务端口
remotePort = <分配的远程端口>    # 须在 frps allowPorts 内且避开登记簿已占端口
```

远程端口分配遵守 SKILL.md 的避让规则（ECS 实时监听 ∪ 本机保留 ∪ `/etc/frp/allocations.tsv`）。
手动追加后重跑 `setup_frpc.sh` 是安全的：幂等逻辑保留已有映射。**部署成功后记得把这条映射补进 ECS 登记簿**，否则离线时端口可能被新设备抢占。

```bash
launchctl kickstart -k gui/$(id -u)/com.frpc   # 重启 frpc 加载新代理
```

## 三级验证（逐段定位）

```bash
# ① 跳板段：本机读目标服务 banner（VNC 应返回 RFB 003.xxx）
#    macOS 自带 nc 在 stdin EOF 后不等响应，用 python3：
python3 -c 'import socket;s=socket.create_connection(("127.0.0.1",<跳板端口>),5);print(s.recv(12));s.close()'

# ② frpc 段：日志无报错、代理注册成功
tail -20 ~/frp/frpc.log

# ③ 端到端：从中继机本地探测远程端口（绕开访问端自身的网络干扰）
ssh <user>@<ECS_IP> 'timeout 8 bash -c "exec 3<>/dev/tcp/127.0.0.1/<远程端口> && head -c 12 <&3"'
```

① 失败查 ssh-hop.log（认证/目标服务未开）；① 通 ③ 不通查 frpc 与云安全组；③ 通但公网客户端连不上，见下节。

## 踩坑记录（泛化）

### 1. 访问端企业终端安全软件按目的 IP 本地拦截（2026-12-01 案例）

**症状**：中继侧一切正常，但从装了企业零信任/SASE 类网络扩展的访问端连中继代理端口，数据被丢弃。实测特征：

- 拦截**按目的 IP** 生效，与是否走 VPN 隧道接口无关（走物理网卡的目的 IP 一样被拦）；
- TCP connect 在 2–16ms 内即失败（如 `Bad file descriptor`）——毫秒级失败是**本地内容过滤器**特征，不是网络超时；
- UDP sendto 成功但永远无响应；
- **ICMP 放行**：ping 正常（~33ms），极易误判为"网络是通的"。

**排查顺序**：本机 TCP/UDP 异常先怀疑本地安全软件拦截（换一个目的 IP 对照、ping 对照），再查服务器侧。**不得绕过企业安全策略**，需要访问就走安全审批；或换一台不受管控的设备做访问端。

### 2. frpc 二进制被删 → launchd 退出码 78（2026-11-27 案例）

清理下载目录误删 `~/frp/bin/frpc` 后服务反复退出（exit 78 = 配置/路径不可用）。从发行包缓存目录（`~/Downloads/frp-setup-cache-v<版本>/`）恢复二进制即可，配置无损。教训：frpc 二进制与缓存目录不要当垃圾清理。

### 3. 目标 Mac 休眠

目标机休眠后 ssh 跳板断开，`ServerAliveInterval` + `KeepAlive` 会在目标机唤醒后自动重建；期间公网访问失败属预期。需要随时可达就在目标机 系统设置 → 能源 里防止自动休眠（或 `caffeinate`）。

### 4. launchctl list 里的退出码 255

`com.frp-ssh-hop` 显示上次退出码 255 但当前有 PID，是 ssh 断线后被 KeepAlive 拉起的正常痕迹，不代表故障；以"当前 PID + ① banner 验证"为准。

## 安全注意

- 跳板把目标服务暴露到公网：VNC 务必设强密码（系统设置 → 共享 → 屏幕共享ⓘ → "VNC 显示程序可以使用密码控制屏幕"）；
- 目标机只信任本机公钥，跳板 ssh 用 `BatchMode` 免密，私钥不加 passphrase 才能开机自启（权衡：本机被入侵即目标机可达，敏感环境改用带 passphrase 密钥 + 登录后手动启动）；
- 本方案不修改中继 frps 配置，登记簿按 SKILL.md 规则维护。