#Requires -Version 5.1
# ============================================================================
# setup_frpc.ps1 — frp 内网穿透客户端一键部署（Windows 原生 PowerShell 版）
#
# 与 setup_frpc.sh（macOS/Linux）逻辑一致：复用同一 frps 服务端、同一端口
# 登记簿（/etc/frp/allocations.tsv）、同一分配/避让/迁移规则，多设备互通。
#
# 用法（在 PowerShell 中）:
#   powershell -ExecutionPolicy Bypass -File setup_frpc.ps1 [-EcsHost <IP>] [选项]
# 一键部署(新设备,含下载;交互输入中继地址+密码后全自动,命令不含IP):
#   [Net.ServicePointManager]::SecurityProtocol = 'Tls12'
#   irm https://raw.githubusercontent.com/tianxuyuan/frpc-setup/main/setup_frpc.ps1 -OutFile "$env:TEMP\setup_frpc.ps1"
#   powershell -ExecutionPolicy Bypass -File "$env:TEMP\setup_frpc.ps1"
#
# 选项:
#   -EcsHost <ip|域名>    ECS 地址（缺省交互输入，本机有旧配置时可回车保留）
#   -User <name>          ECS 登录用户（默认 root）
#   -SshPort <n>          ECS SSH 端口（默认 22）
#   -KeyFile <path>       SSH 私钥（默认 ~\.ssh\id_ed25519，不存在则自动生成）
#   -Name <tag>           设备标签（默认 主机名-随机4位，用于代理名防冲突）
#   -Forward <port>[/tcp|/udp|/both]
#                         额外映射本机端口到公网（可重复数组；默认 both）
#   -LocalIP <ip>         转发目标地址（默认 127.0.0.1；填局域网其他机器 IP
#                         可把 frpc 装在常开机器上、转发另一台设备的端口）
#   -ServerPort <n>       frps bindPort（默认自动从 ECS 的 frps.toml 读取）
#   -DryRun               只输出计划与脱敏配置，不做任何修改
#   -Help                 帮助
#
# 默认映射: RDP 3389/tcp 始终提供（Windows 家庭版无 RDP 服务端，会警告）；
#           检测到本机 sshd(22) 监听时额外映射 SSH（优先远程端口 20022）。
#
# 认证: 优先 SSH 密钥（Windows 自带 OpenSSH 客户端）。未授权时:
#       交互场景直接由 ssh 提示输入 ECS 密码（不回显、不进历史）；
#       自动化场景设 $env:FRP_ECS_PASSWORD，经 Posh-SSH 模块推公钥。
#       密码与 token 一律不落盘（除受 ACL 保护的 frpc.toml）、不回显、不进日志。
#
# 自启: 管理员 → 计划任务 frpc（SYSTEM，开机即跑，无需登录）；
#       非管理员 → 当前用户登录时运行（注销后停止，脚本会警告）。
# 幂等/多设备/迁移: 与 bash 版完全一致，见 SKILL.md / README.md。
# 唯一可能的手动步骤: 云安全组放行新分配的远程端口（脚本会检测并提示）。
# ============================================================================
[CmdletBinding()]
param(
    [string]$EcsHost = "",
    [string]$User = "root",
    [int]$SshPort = 22,
    [string]$KeyFile = (Join-Path $HOME ".ssh\id_ed25519"),
    [string]$Name = "",
    [string[]]$Forward = @(),
    [string]$LocalIP = "127.0.0.1",
    [int]$ServerPort = 0,
    [switch]$DryRun,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'   # PS5.1 IWR 进度条会拖慢下载几十倍
try { [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false) } catch {}
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}
$OutputEncoding = [Text.UTF8Encoding]::new($false)   # 管道传给 ssh 的脚本用 UTF-8

$FRP_VER   = "0.72.0"
$GH_BASE   = "https://github.com/fatedier/frp/releases/download/v$FRP_VER"
$MIRROR    = "https://ghproxy.net/https://github.com/fatedier/frp/releases/download/v$FRP_VER"
$FRP_DIR   = Join-Path $HOME "frp"
$CACHE_DIR = Join-Path $HOME "Downloads\frp-setup-cache-v$FRP_VER"
$CONF      = Join-Path $FRP_DIR "frpc.toml"
$LOG       = Join-Path $FRP_DIR "frpc.log"
$REGISTRY  = "/etc/frp/allocations.tsv"

function Info { param([string]$Msg) Write-Host $Msg }
function Warn { param([string]$Msg) Write-Host "WARN: $Msg" -ForegroundColor Yellow }
function Die  { param([string]$Msg) Write-Host "ERROR: $Msg" -ForegroundColor Red; exit 1 }

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath -TotalCount 40 | ForEach-Object { $_ -replace '^# ?', '' }
    exit 0
}
if ($Help) { Show-Usage }

# ---------- 环境检查 ----------
if ($env:OS -ne 'Windows_NT') { Die "本脚本仅支持 Windows（macOS/Linux 请用 setup_frpc.sh）" }
$pkgArch = switch ($env:PROCESSOR_ARCHITECTURE) {
    'AMD64' { 'amd64' }
    'ARM64' { 'arm64' }
    default { Die "不支持的架构: $env:PROCESSOR_ARCHITECTURE" }
}
if (-not (Get-Command ssh -ErrorAction SilentlyContinue)) {
    Warn "未找到 OpenSSH 客户端，尝试自动安装（需要管理员）..."
    try { Add-WindowsCapability -Online -Name 'OpenSSH.Client~~~~0.0.1.0' | Out-Null } catch {}
    if (-not (Get-Command ssh -ErrorAction SilentlyContinue)) {
        Die "缺少 ssh 客户端。请安装: 设置 → 应用 → 可选功能 → 添加 OpenSSH 客户端，或管理员执行 Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0"
    }
}
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

# 临时工作目录（只清理自建文件，不触碰用户数据）
$WORK = Join-Path ([IO.Path]::GetTempPath()) ("frpc-setup-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $WORK -Force | Out-Null

# ---------- 交互输入（-EcsHost 缺省时） ----------
if (-not $EcsHost) {
    if (-not [Environment]::UserInteractive) { Show-Usage }
    $defHost = ""
    if (Test-Path -LiteralPath $CONF) {
        $m = [regex]::Match((Get-Content -LiteralPath $CONF -Raw), '(?m)^serverAddr\s*=\s*"([^"]*)"')
        if ($m.Success) { $defHost = $m.Groups[1].Value }
    }
    $prompt = "请输入中继机器(ECS)公网地址(IP或域名)"
    if ($defHost) { $prompt += " [回车保留 $defHost]" }
    try { $EcsHost = (Read-Host $prompt).Trim() } catch { Die "非交互环境请用 -EcsHost <IP> 参数运行" }
    if (-not $EcsHost) { $EcsHost = $defHost }
    if (-not $EcsHost -or $EcsHost -notmatch '^[A-Za-z0-9.-]+$') { Die "地址非法: '$EcsHost'（仅限 IP/域名）" }
    Info "中继机器地址: $EcsHost"
    if (-not $Forward -or $Forward.Count -eq 0) {
        $fwdInput = ""
        try { $fwdInput = Read-Host "额外映射的本机端口(如 5190/tcp，多个用空格分隔，回车跳过；RDP 3389 默认已映射)" } catch {}
        if ($fwdInput) { $Forward = @($fwdInput -split '\s+' | Where-Object { $_ }) }
    }
}
if ($LocalIP -notmatch '^[0-9]+(\.[0-9]+){3}$') { Die "-LocalIP 非法: '$LocalIP'（仅限 IPv4 地址）" }
$Target = "$User@$EcsHost"

# ---------- SSH 封装 ----------
$SshArgs = @('-i', $KeyFile, '-o', 'IdentitiesOnly=yes', '-p', "$SshPort",
    '-o', 'ConnectTimeout=10', '-o', 'StrictHostKeyChecking=accept-new', '-o', 'BatchMode=yes')

function Invoke-Remote {
    # 远程命令一律不含双引号（PS→ssh 传参安全）；复杂脚本走 Invoke-RemoteScript
    # 注意: 不重定向原生 stderr（PS5.1 + EAP=Stop 下 2>$null 会把 stderr 误报为终止错误）
    param([string]$Cmd, [switch]$AllowFail)
    $out = & ssh @SshArgs $Target $Cmd
    $code = $LASTEXITCODE
    if ($code -ne 0 -and -not $AllowFail) { Die "远程命令失败(exit=$code): $Cmd" }
    return (@($out) -join "`n")
}
function Invoke-RemoteScript {
    # 复杂 bash 脚本经 stdin 传给远端 bash -s，彻底绕开命令行引号问题
    param([string]$Script, [switch]$Sudo, [switch]$AllowFail)
    $f = Join-Path $WORK ("remote-" + [guid]::NewGuid().ToString('N') + ".sh")
    [IO.File]::WriteAllText($f, $Script.Replace("`r`n", "`n"))
    $rc = 'bash -s'; if ($Sudo) { $rc = 'sudo -n bash -s' }
    $out = Get-Content -LiteralPath $f -Raw | & ssh @SshArgs $Target $rc
    $code = $LASTEXITCODE
    Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
    if ($code -ne 0 -and -not $AllowFail) { Die "远程脚本执行失败(exit=$code)" }
    return (@($out) -join "`n")
}
function Test-TcpPort {
    param([string]$H, [int]$P, [int]$TimeoutMs = 3000)
    $c = New-Object Net.Sockets.TcpClient
    try {
        $t = $c.ConnectAsync($H, $P)
        if ($t.Wait($TimeoutMs) -and $c.Connected) { return $true }
        return $false
    } catch { return $false } finally { $c.Close() }
}

try {
# ---------- [1/7] SSH 认证 ----------
Info "===== [1/7] SSH 认证: $Target ====="
if (-not (Test-Path -LiteralPath $KeyFile)) {
    Info "私钥不存在，自动生成: $KeyFile"
    $sshDir = Split-Path -Parent $KeyFile
    if (-not (Test-Path -LiteralPath $sshDir)) { New-Item -ItemType Directory -Path $sshDir -Force | Out-Null }
    # -N '""' 经 Windows CRT 解析为空 passphrase；Legacy 传参模式保证 PS5.1/7 行为一致
    $prevPass = $null
    if (Test-Path Variable:\PSNativeCommandArgumentPassing) {
        $prevPass = $PSNativeCommandArgumentPassing; $PSNativeCommandArgumentPassing = 'Legacy'
    }
    & ssh-keygen -t ed25519 -N '""' -f $KeyFile -C "frpc-setup@$env:COMPUTERNAME" -q
    if ($prevPass) { $PSNativeCommandArgumentPassing = $prevPass }
    if (-not (Test-Path -LiteralPath $KeyFile)) { Die "ssh-keygen 生成密钥失败" }
}
$pubKey = (Get-Content -LiteralPath "$KeyFile.pub" -Raw).Trim()
$pushCmd = "umask 077; mkdir -p ~/.ssh; grep -qxF '$pubKey' ~/.ssh/authorized_keys 2>/dev/null || echo '$pubKey' >> ~/.ssh/authorized_keys"

Invoke-Remote 'true' -AllowFail | Out-Null
if ($LASTEXITCODE -ne 0) {
    if ($env:FRP_ECS_PASSWORD) {
        Info "使用密码推送公钥（Posh-SSH，密码不回显）..."
        try {
            if (-not (Get-Module -ListAvailable Posh-SSH)) {
                Info "安装 Posh-SSH 模块（CurrentUser，仅首次）..."
                try { Install-PackageProvider -Name NuGet -Force -Scope CurrentUser | Out-Null } catch {}
                Install-Module -Name Posh-SSH -Scope CurrentUser -Force -AllowClobber
            }
            Import-Module Posh-SSH
            $sec = ConvertTo-SecureString $env:FRP_ECS_PASSWORD -AsPlainText -Force
            $cred = New-Object Management.Automation.PSCredential($User, $sec)
            $s = New-SSHSession -ComputerName $EcsHost -Port $SshPort -Credential $cred -AcceptKey -ConnectionTimeout 15
            Invoke-SSHCommand -SessionId $s.SessionId -Command $pushCmd -TimeOut 30 | Out-Null
            Remove-SSHSession -SessionId $s.SessionId | Out-Null
        } catch {
            Die "Posh-SSH 推送公钥失败: $($_.Exception.Message)。可在自己的 PowerShell 窗口直接运行本脚本走交互输密码路径"
        }
    } else {
        Info "密钥未授权，接下来 ssh 会提示输入 $Target 的密码（不回显、不落盘，仅用于推送公钥）:"
        & ssh -p $SshPort -o StrictHostKeyChecking=accept-new -o PreferredAuthentications=password `
            -o PubkeyAuthentication=no -o NumberOfPasswordPrompts=1 $Target $pushCmd
        if ($LASTEXITCODE -ne 0) {
            Die "公钥推送失败。请在自己的 PowerShell 窗口运行本脚本（交互输密码），或设置 `$env:FRP_ECS_PASSWORD 后重跑，或手动执行: type $KeyFile.pub | ssh -p $SshPort $Target `"cat >> ~/.ssh/authorized_keys`""
        }
    }
    Remove-Item Env:\FRP_ECS_PASSWORD -ErrorAction SilentlyContinue
    Invoke-Remote 'true' -AllowFail | Out-Null
    if ($LASTEXITCODE -ne 0) { Die "公钥推送后仍无法免密登录，请检查 ECS sshd 配置" }
    Info "公钥推送成功，已切换为密钥认证"
} else {
    Info "密钥认证: OK"
}
Remove-Item Env:\FRP_ECS_PASSWORD -ErrorAction SilentlyContinue

$RSUDO = ""
if ($User -ne 'root') {
    Invoke-Remote 'sudo -n true' -AllowFail | Out-Null
    if ($LASTEXITCODE -ne 0) { Die "非 root 用户需要 NOPASSWD sudo 权限（安装/管理 frps 服务）" }
    $RSUDO = "sudo -n"
}

# ---------- [2/7] ECS 端 frps ----------
Info ""
Info "===== [2/7] 检查 ECS 端 frps ====="
$frpsConf = ""
Invoke-Remote 'test -f /etc/frp/frps.toml' -AllowFail | Out-Null
if ($LASTEXITCODE -eq 0) {
    $frpsConf = Invoke-Remote "$RSUDO cat /etc/frp/frps.toml"
    Invoke-Remote 'test -x /usr/local/bin/frps' -AllowFail | Out-Null
    if ($LASTEXITCODE -ne 0) { Die "ECS 有 /etc/frp/frps.toml 但缺少 /usr/local/bin/frps，请先修复服务端" }
    $active = Invoke-Remote 'systemctl is-active frps 2>/dev/null || true' -AllowFail
    if ($active.Trim() -ne 'active' -and -not $DryRun) {
        Invoke-Remote "$RSUDO systemctl start frps" | Out-Null
        Info "frps 未运行，已启动"
    }
    Info "frps 已存在，复用现有配置（token 不回显）"
} else {
    Info "ECS 未安装 frps，将自动安装 frp v$FRP_VER + systemd 自启"
}

# 下载并 SHA256 强校验（缓存可复用；校验失败拒绝安装）
function Fetch-Verified {
    param([string]$File)
    if (-not (Test-Path -LiteralPath $CACHE_DIR)) { New-Item -ItemType Directory -Path $CACHE_DIR -Force | Out-Null }
    $sums = Join-Path $CACHE_DIR "frp_sha256_checksums.txt"
    if (-not (Test-Path -LiteralPath $sums) -or (Get-Item -LiteralPath $sums).Length -eq 0) {
        $ok = $false
        foreach ($base in @($GH_BASE, $MIRROR)) {
            try { Invoke-WebRequest -Uri "$base/frp_sha256_checksums.txt" -OutFile $sums -UseBasicParsing -TimeoutSec 60; $ok = $true; break } catch {}
        }
        if (-not $ok) { Die "下载 SHA256 校验清单失败（GitHub 与镜像均不可达）" }
    }
    $local = Join-Path $CACHE_DIR $File
    $line = @(Get-Content -LiteralPath $sums | Where-Object { $_ -match ([regex]::Escape($File) + '$') })[0]
    if (-not $line) { Die "校验清单中找不到: $File" }
    $want = ($line -split '\s+')[0].ToLower()
    if ((Test-Path -LiteralPath $local) -and (Get-Item -LiteralPath $local).Length -gt 0) {
        if ((Get-FileHash -LiteralPath $local -Algorithm SHA256).Hash.ToLower() -eq $want) { return }
        Remove-Item -LiteralPath $local -Force
    }
    $ok = $false
    foreach ($base in @($GH_BASE, $MIRROR)) {
        try { Invoke-WebRequest -Uri "$base/$File" -OutFile $local -UseBasicParsing -TimeoutSec 300; $ok = $true; break } catch {}
    }
    if (-not $ok) { Die "下载失败: $File" }
    if ((Get-FileHash -LiteralPath $local -Algorithm SHA256).Hash.ToLower() -ne $want) { Die "SHA256 校验失败: $File（拒绝安装）" }
}

if (-not $frpsConf -and -not $DryRun) {
    $ecsArch = Invoke-Remote 'uname -m'
    $eArch = switch ($ecsArch.Trim()) {
        'x86_64' { 'amd64' } 'amd64' { 'amd64' } 'arm64' { 'arm64' } 'aarch64' { 'arm64' }
        default { Die "ECS 架构不支持: $ecsArch" }
    }
    $ePkg = "frp_${FRP_VER}_linux_${eArch}.tar.gz"
    if (-not (Get-Command tar -ErrorAction SilentlyContinue)) { Die "缺少 tar（Win10 1803+/Server 2019+ 自带）。全新 ECS 安装 frps 需要它；或先在已有 frps 的设备上完成服务端安装" }
    Info "下载并校验 $ePkg ..."
    Fetch-Verified $ePkg
    tar xzf (Join-Path $CACHE_DIR $ePkg) -C $CACHE_DIR
    if ($LASTEXITCODE -ne 0) { Die "解压失败: $ePkg" }
    $upName = "frps.upload.$PID" + (Get-Random -Maximum 99999)
    & scp -i $KeyFile -o IdentitiesOnly=yes -P $SshPort -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new -o BatchMode=yes `
        (Join-Path $CACHE_DIR "frp_${FRP_VER}_linux_${eArch}\frps") "${Target}:/tmp/$upName"
    if ($LASTEXITCODE -ne 0) { Die "上传 frps 失败" }
    Invoke-Remote "$RSUDO sh -c 'mv /tmp/$upName /usr/local/bin/frps && chmod +x /usr/local/bin/frps'" | Out-Null
    $installScript = @'
set -e
mkdir -p /etc/frp
if [ ! -f /etc/frp/frps.toml ]; then
  if command -v openssl >/dev/null 2>&1; then TOKEN=$(openssl rand -hex 24);
  else TOKEN=$(od -An -tx1 -N24 /dev/urandom | tr -d " \n"); fi
  umask 077
  cat > /etc/frp/frps.toml <<EOF
bindPort = 7000
auth.method = "token"
auth.token = "$TOKEN"
allowPorts = [
  { start = 20022, end = 20022 },
  { start = 5190, end = 5190 },
  { start = 20000, end = 20100 }
]
EOF
  chmod 600 /etc/frp/frps.toml
fi
cat > /etc/systemd/system/frps.service <<EOF
[Unit]
Description=frps service
After=network.target

[Service]
Type=simple
ExecStart=/usr/local/bin/frps -c /etc/frp/frps.toml
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now frps
'@
    Invoke-RemoteScript -Script $installScript -Sudo:($User -ne 'root') | Out-Null
    $frpsConf = Invoke-Remote "$RSUDO cat /etc/frp/frps.toml"
    Info "frps 安装完成并已启动"
}

# 提取参数（token 只进变量/受保护文件，绝不回显）
$TOKEN = ""
$ranges = @()
if ($frpsConf) {
    $m = [regex]::Match($frpsConf, '(?m)^auth\.token\s*=\s*"([^"]*)"')
    if ($m.Success) { $TOKEN = $m.Groups[1].Value }
    if (-not $TOKEN) { Die "无法从 frps.toml 提取 auth.token" }
    $m = [regex]::Match($frpsConf, '(?m)^bindPort\s*=\s*(\d+)')
    $bindPort = 7000; if ($m.Success) { $bindPort = [int]$m.Groups[1].Value }
    if ($ServerPort -le 0) { $ServerPort = $bindPort }
    foreach ($rm in [regex]::Matches(($frpsConf -replace "`r?`n", ' '), 'start\s*=\s*(\d+)\s*,\s*end\s*=\s*(\d+)')) {
        $ranges += ,@([int]$rm.Groups[1].Value, [int]$rm.Groups[2].Value)
    }
} else {
    if ($ServerPort -le 0) { $ServerPort = 7000 }
    $ranges = @(,@(20022, 20022)), @(,@(5190, 5190)), @(,@(20000, 20100))
}
if ($ranges.Count -eq 0) { $ranges = @(,@(1, 65535)) }   # 未配置 allowPorts = 不限制
Info ("frps bindPort=$ServerPort, allowPorts 范围: " + (($ranges | ForEach-Object { "$($_[0])-$($_[1])" }) -join ';'))

# ECS 当前已占用端口（含其他设备 frpc 注册的映射）
$usedPorts = New-Object 'System.Collections.Generic.HashSet[int]'
foreach ($proto in @('t', 'u')) {
    $cmd = "ss -${proto}lnH 2>/dev/null | awk '{print `$4}' | sed 's/.*://'"
    # 注意: 上面 `$4 是 PS 转义，实际传给远端的是 $4
    $txt = Invoke-Remote $cmd -AllowFail
    foreach ($ln in ($txt -split "`n")) {
        $p = 0; if ([int]::TryParse($ln.Trim(), [ref]$p)) { [void]$usedPorts.Add($p) }
    }
}
# 端口登记簿（离线设备端口保护）
$registryText = Invoke-Remote "cat $REGISTRY 2>/dev/null" -AllowFail
$registryPorts = New-Object 'System.Collections.Generic.HashSet[int]'
$regLines = @($registryText -split "`n" | Where-Object { $_.Trim() })
foreach ($ln in $regLines) {
    $f = $ln -split "`t"
    if ($f.Count -ge 4) { $p = 0; if ([int]::TryParse($f[3], [ref]$p)) { [void]$registryPorts.Add($p) } }
}
if ($regLines.Count -gt 0) { Info "端口登记簿: $($regLines.Count) 条记录（含离线设备保留端口）" }
else { Info "端口登记簿: 尚未创建（部署成功后自动创建）" }

# ---------- [3/7] 本机服务（RDP 默认 / SSH 可选） ----------
Info ""
Info "===== [3/7] 检查转发目标服务 ($LocalIP) ====="
$rdpUp = Test-TcpPort $LocalIP 3389
$sshUp = Test-TcpPort $LocalIP 22
if ($rdpUp) {
    Info "RDP (3389): OK"
} else {
    Warn "$LocalIP:3389 未监听（RDP 未开启或为家庭版）"
    if ($LocalIP -eq '127.0.0.1' -and -not $DryRun -and $isAdmin) {
        $caption = (Get-CimInstance Win32_OperatingSystem).Caption
        if ($caption -match 'Home|家庭') {
            Warn "Windows 家庭版不带远程桌面服务端，无法自动开启（可改用 -LocalIP 转发局域网其他机器，或升级专业版）"
        } else {
            try {
                Set-ItemProperty -Path 'HKLM:\System\CurrentControlSet\Control\Terminal Server' -Name fDenyTSConnections -Value 0
                Enable-NetFirewallRule -Name 'RemoteDesktop-UserMode-In-TCP' -ErrorAction SilentlyContinue
                Set-Service -Name TermService -StartupType Automatic
                Start-Service -Name TermService -ErrorAction SilentlyContinue
                Start-Sleep -Seconds 2
                if (Test-TcpPort $LocalIP 3389) { Info "已自动开启远程桌面" } else { Warn "已尝试开启远程桌面但 3389 仍未监听，请手动检查" }
            } catch { Warn "自动开启远程桌面失败: $($_.Exception.Message)。请手动: 设置 → 系统 → 远程桌面 → 启用" }
        }
    } elseif ($LocalIP -eq '127.0.0.1') {
        Warn "请手动开启: 设置 → 系统 → 远程桌面（家庭版无此功能）；或以管理员运行本脚本自动开启"
    } else {
        Warn "目标机器 $LocalIP 的 3389 不可达：请确认其已开启远程桌面且局域网可达（隧道可通但 RDP 连不上）"
    }
}
if ($sshUp) { Info "sshd (22): OK，将额外映射 SSH" } else { Info "sshd (22): 未监听，跳过 SSH 映射（Windows 可选功能，不影响 RDP）" }

# ---------- [4/7] 端口分配 + 生成 frpc.toml ----------
Info ""
Info "===== [4/7] 分配远程端口并生成配置 ====="
if (-not (Test-Path -LiteralPath $FRP_DIR)) { New-Item -ItemType Directory -Path $FRP_DIR -Force | Out-Null }

# 设备标签（首次生成后持久化）
$DEVICE_NAME = $Name
if (-not $DEVICE_NAME) {
    $tagFile = Join-Path $FRP_DIR "device_tag"
    if (Test-Path -LiteralPath $tagFile) {
        $DEVICE_NAME = (Get-Content -LiteralPath $tagFile -Raw).Trim()
    } else {
        $hn = ($env:COMPUTERNAME.ToLower() -replace '[^a-z0-9-]', '')
        if ($hn.Length -gt 20) { $hn = $hn.Substring(0, 20) }
        if (-not $hn) { $hn = 'device' }
        $DEVICE_NAME = "$hn-" + [guid]::NewGuid().ToString('N').Substring(0, 4)
        if (-not $DryRun) { [IO.File]::WriteAllText($tagFile, "$DEVICE_NAME`n") }
    }
}
Info "设备标签: $DEVICE_NAME"

# 解析已有配置：同一服务器 → 幂等复用；不同服务器 → 迁移模式
$MIGRATING = $false
$existing = @()
if (Test-Path -LiteralPath $CONF) {
    $oldText = Get-Content -LiteralPath $CONF -Raw
    $m = [regex]::Match($oldText, '(?m)^serverAddr\s*=\s*"([^"]*)"')
    $oldAddr = ""; if ($m.Success) { $oldAddr = $m.Groups[1].Value }
    if ($oldAddr -ne $EcsHost) {
        $MIGRATING = $true
        if (-not $DryRun) { Copy-Item -LiteralPath $CONF -Destination "$CONF.bak.$(Get-Date -Format yyyyMMddHHmmss)" }
        Warn "已有配置指向其他服务器($oldAddr)，已备份为 frpc.toml.bak.*；迁移模式：旧端口将在新服务器优先保留"
    }
    foreach ($bm in [regex]::Matches($oldText, '(?s)\[\[proxies\]\](.*?)(?=\[\[proxies\]\]|\z)')) {
        $b = $bm.Groups[1].Value
        $gn = [regex]::Match($b, '(?m)^name\s*=\s*"([^"]*)"')
        $gt = [regex]::Match($b, '(?m)^type\s*=\s*"([^"]*)"')
        $gl = [regex]::Match($b, '(?m)^localPort\s*=\s*(\d+)')
        $gr = [regex]::Match($b, '(?m)^remotePort\s*=\s*(\d+)')
        if ($gn.Success -and $gt.Success -and $gl.Success -and $gr.Success) {
            $existing += [pscustomobject]@{ Name = $gn.Groups[1].Value; Type = $gt.Groups[1].Value; LP = [int]$gl.Groups[1].Value; RP = [int]$gr.Groups[1].Value }
        }
    }
    if ($MIGRATING) { Info "迁移模式: $($existing.Count) 条旧映射，旧端口优先原样保留" }
    else { Info "检测到已有配置（同一服务器），保留全部现有映射" }
}

# 占用集 = ECS 实时监听 ∪ 登记簿 ∪（非迁移时）本机保留端口
$script:Taken = New-Object 'System.Collections.Generic.HashSet[int]'
foreach ($p in $usedPorts) { [void]$script:Taken.Add($p) }
foreach ($p in $registryPorts) { [void]$script:Taken.Add($p) }
if (-not $MIGRATING) { foreach ($e in $existing) { [void]$script:Taken.Add($e.RP) } }
$script:Proxies = @()

function InRanges { param([int]$P) foreach ($r in $ranges) { if ($P -ge $r[0] -and $P -le $r[1]) { return $true } } return $false }
function PortTaken { param([int]$P) return $script:Taken.Contains($P) }
function PickPort {
    param([int]$Pref)
    if ($Pref -gt 0 -and (InRanges $Pref) -and -not (PortTaken $Pref)) { return $Pref }
    foreach ($r in $ranges) {
        for ($p = $r[0]; $p -le $r[1]; $p++) { if (-not (PortTaken $p)) { return $p } }
    }
    return 0
}
function ExistingRp { param([string]$T, [int]$L) foreach ($e in $existing) { if ($e.Type -eq $T -and $e.LP -eq $L) { return $e.RP } } return 0 }
function ExistingName { param([string]$T, [int]$L) foreach ($e in $existing) { if ($e.Type -eq $T -and $e.LP -eq $L) { return $e.Name } } return "" }
function MigrationValidate {
    param([string]$T, [int]$L, [int]$R)
    foreach ($pr in $script:Proxies) { if ($pr.LP -eq $L) { return $pr.RP } }   # TCP+UDP 成对同号
    if (-not (InRanges $R) -or (PortTaken $R)) {
        $R = PickPort $R
        if ($R -le 0) { Die "allowPorts 范围内没有空闲端口可分配（$T/$L）" }
    }
    [void]$script:Taken.Add($R)
    return $R
}
function AddProxy {
    param([string]$T, [int]$L, [int]$Pref, [string]$DName)
    $rp = ExistingRp $T $L
    if ($rp -gt 0) {
        $nm = ExistingName $T $L
        if ($MIGRATING) { $rp = MigrationValidate $T $L $rp }
    } else {
        $rp = PickPort $Pref
        if ($rp -le 0) { Die "allowPorts 范围内没有空闲端口可分配（$T/$L）" }
        $nm = $DName
        [void]$script:Taken.Add($rp)
    }
    $script:Proxies += [pscustomobject]@{ Name = $nm; Type = $T; LP = $L; RP = $rp }
}

# 默认映射：RDP 始终提供；SSH 仅在目标 22 监听时提供
AddProxy 'tcp' 3389 3389 "rdp-$DEVICE_NAME"
if ($sshUp) { AddProxy 'tcp' 22 20022 "ssh-$DEVICE_NAME" }
# 额外映射
foreach ($f in $Forward) {
    $parts = $f -split '/'
    $lp = 0
    if (-not [int]::TryParse($parts[0], [ref]$lp) -or $lp -lt 1 -or $lp -gt 65535) { Die "-Forward 端口非法: $f" }
    $proto = 'both'; if ($parts.Count -ge 2) { $proto = $parts[1] }
    switch ($proto) {
        'tcp' { AddProxy 'tcp' $lp $lp "p$lp-tcp-$DEVICE_NAME" }
        'udp' { AddProxy 'udp' $lp $lp "p$lp-udp-$DEVICE_NAME" }
        'both' {
            if ((ExistingRp 'tcp' $lp) -gt 0 -or (ExistingRp 'udp' $lp) -gt 0) {
                AddProxy 'tcp' $lp $lp "p$lp-tcp-$DEVICE_NAME"
                AddProxy 'udp' $lp $lp "p$lp-udp-$DEVICE_NAME"
            } else {
                $rp = PickPort $lp
                if ($rp -le 0) { Die "allowPorts 范围内没有空闲端口可分配（both/$lp）" }
                [void]$script:Taken.Add($rp)
                $script:Proxies += [pscustomobject]@{ Name = "p$lp-tcp-$DEVICE_NAME"; Type = 'tcp'; LP = $lp; RP = $rp }
                $script:Proxies += [pscustomobject]@{ Name = "p$lp-udp-$DEVICE_NAME"; Type = 'udp'; LP = $lp; RP = $rp }
            }
        }
        default { Die "-Forward 协议非法: $f（可选 /tcp /udp /both）" }
    }
}
# 保留已有配置中本次未请求的映射（幂等，不丢映射）
foreach ($e in $existing) {
    if ($script:Proxies | Where-Object { $_.Name -eq $e.Name }) { continue }
    $rp = $e.RP
    if ($MIGRATING) { $rp = MigrationValidate $e.Type $e.LP $e.RP }
    $script:Proxies += [pscustomobject]@{ Name = $e.Name; Type = $e.Type; LP = $e.LP; RP = $rp }
}

# 生成配置（Windows 版用 frpc 内置日志，计划任务无法重定向输出）
$logPath = $LOG.Replace('\', '/')
$sb = New-Object Text.StringBuilder
[void]$sb.AppendLine("serverAddr = `"$EcsHost`"")
[void]$sb.AppendLine("serverPort = $ServerPort")
[void]$sb.AppendLine("auth.token = `"$TOKEN`"")
[void]$sb.AppendLine("loginFailExit = false")
[void]$sb.AppendLine("log.to = `"$logPath`"")
[void]$sb.AppendLine("log.level = `"info`"")
[void]$sb.AppendLine("log.maxDays = 7")
foreach ($pr in $script:Proxies) {
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("[[proxies]]")
    [void]$sb.AppendLine("name = `"$($pr.Name)`"")
    [void]$sb.AppendLine("type = `"$($pr.Type)`"")
    [void]$sb.AppendLine("localIP = `"$LocalIP`"")
    [void]$sb.AppendLine("localPort = $($pr.LP)")
    [void]$sb.AppendLine("remotePort = $($pr.RP)")
}
$newConf = $sb.ToString()
Info "计划生成的 frpc.toml（token 已脱敏）:"
Info ($newConf -replace '(?m)^auth\.token = .*$', 'auth.token = "***已脱敏***"')

if ($DryRun) {
    Info ""
    Info "[dry-run] 未做任何修改。去掉 -DryRun 重新执行即可部署。"
    exit 0
}
if (-not $TOKEN) { Die "token 为空（frps 未就绪？）" }
[IO.File]::WriteAllText($CONF, $newConf)
# ACL 等效 600：仅当前用户 + SYSTEM（SYSTEM 计划任务需读取）
$identity = [Security.Principal.WindowsIdentity]::GetCurrent().Name
& icacls $CONF /reset | Out-Null
& icacls $CONF /inheritance:r /grant:r "${identity}:(R,W)" 'SYSTEM:(F)' | Out-Null
if ($LASTEXITCODE -ne 0) { Warn "icacls 设置权限失败，请手动确认 frpc.toml 仅当前用户可读" }

# ---------- [5/7] 安装 frpc ----------
Info ""
Info "===== [5/7] 安装 frpc v$FRP_VER (windows/$pkgArch) ====="
$binDir = Join-Path $FRP_DIR "bin"
if (-not (Test-Path -LiteralPath $binDir)) { New-Item -ItemType Directory -Path $binDir -Force | Out-Null }
$FrpcExe = Join-Path $binDir "frpc.exe"
$needInstall = $true
if (Test-Path -LiteralPath $FrpcExe) {
    $v = (& $FrpcExe -v)
    if ($LASTEXITCODE -eq 0 -and "$v".Trim() -eq $FRP_VER) { $needInstall = $false; Info "frpc 已安装且版本一致，跳过下载" }
}
if ($needInstall) {
    $pkg = "frp_${FRP_VER}_windows_${pkgArch}.zip"
    Fetch-Verified $pkg
    Expand-Archive -LiteralPath (Join-Path $CACHE_DIR $pkg) -DestinationPath $CACHE_DIR -Force
    Copy-Item -LiteralPath (Join-Path $CACHE_DIR "frp_${FRP_VER}_windows_${pkgArch}\frpc.exe") -Destination $FrpcExe -Force
    Info "frpc 版本: $(& $FrpcExe -v)"
}

# ---------- [6/7] 注册计划任务并启动 ----------
Info ""
Info "===== [6/7] 注册开机自启（计划任务 frpc） ====="
$preLines = 0
if (Test-Path -LiteralPath $LOG) { $preLines = @(Get-Content -LiteralPath $LOG -ErrorAction SilentlyContinue).Count }
$action = New-ScheduledTaskAction -Execute $FrpcExe -Argument "-c `"$CONF`""
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
    -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -ExecutionTimeLimit (New-TimeSpan -Seconds 0) -MultipleInstances IgnoreNew
if ($isAdmin) {
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $trigger = New-ScheduledTaskTrigger -AtStartup
    Register-ScheduledTask -TaskName 'frpc' -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
    Info "计划任务 frpc 已注册（SYSTEM，开机即运行，无需登录；失败自动重启）"
} else {
    Warn "非管理员：注册为当前用户登录时运行（注销后 frpc 停止；建议以管理员运行以获得开机即跑）"
    $principal = New-ScheduledTaskPrincipal -UserId $identity -LogonType Interactive -RunLevel Limited
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $identity
    Register-ScheduledTask -TaskName 'frpc' -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
    Info "计划任务 frpc 已注册（当前用户登录时运行）"
}
Start-ScheduledTask -TaskName 'frpc'

# ---------- [7/7] 验证 ----------
Info ""
Info "===== [7/7] 端到端验证 ====="
$NPROXY = $script:Proxies.Count
$ok = $false
for ($i = 0; $i -lt 40; $i++) {
    Start-Sleep -Seconds 1
    $lines = @(Get-Content -LiteralPath $LOG -ErrorAction SilentlyContinue)
    if ($lines.Count -le $preLines) { continue }
    $newLog = ($lines[$preLines..($lines.Count - 1)] -join "`n")
    if ($newLog -match 'login to server success') {
        if ($newLog -match 'proxy already exists|port already used|port not allowed|token mismatch') {
            Warn (($newLog -split "`n" | Where-Object { $_ -match 'proxy already exists|port already used|port not allowed|token mismatch' }) -join "`n")
            Die "代理注册失败（端口/名称冲突或 token 不符），见上方日志"
        }
        $nsuc = ([regex]::Matches($newLog, 'start proxy success')).Count
        if ($nsuc -ge $NPROXY) { $ok = $true; break }
    }
}
if (-not $ok) {
    if (Test-Path -LiteralPath $LOG) { Get-Content -LiteralPath $LOG -Tail 15 | ForEach-Object { Warn $_ } }
    Die "40 秒内未看到全部代理注册成功，见上方日志"
}
Info "frpc 登录成功，$NPROXY 条代理全部注册"

# 更新端口登记簿（保留其他设备记录、重写本机记录；ECS 端 flock 原子合并）
$regTmp = "/etc/frp/.allocations.upload.$PID"
$upload = Join-Path $WORK "registry.upload"
$upSb = New-Object Text.StringBuilder
[void]$upSb.AppendLine($DEVICE_NAME)
foreach ($pr in $script:Proxies) { [void]$upSb.AppendLine("$DEVICE_NAME`t$($pr.Type)`t$($pr.LP)`t$($pr.RP)") }
[IO.File]::WriteAllText($upload, $upSb.ToString())
$catCmd = "cat > $regTmp && chmod 600 $regTmp"
if ($RSUDO) { $catCmd = "sudo -n sh -c 'cat > $regTmp && chmod 600 $regTmp'" }
Get-Content -LiteralPath $upload -Raw | & ssh @SshArgs $Target $catCmd
$uploadOk = ($LASTEXITCODE -eq 0)
$mergeTpl = @'
set -eu
TMP="__TMP__"; REG="__REG__"
DEV="$(head -n1 "$TMP")"
tail -n +2 "$TMP" > "$TMP.rows"
if command -v flock >/dev/null 2>&1; then exec 9>/etc/frp/.allocations.lock; flock 9; fi
awk -F'\t' -v d="$DEV" 'NF>=4 && $1!=d' "$REG" 2>/dev/null > "$TMP.merged" || true
cat "$TMP.rows" >> "$TMP.merged"
mv "$TMP.merged" "$REG"
chmod 600 "$REG"
rm -f "$TMP" "$TMP.rows"
'@
if ($uploadOk) {
    $merge = $mergeTpl.Replace('__TMP__', $regTmp).Replace('__REG__', $REGISTRY)
    Invoke-RemoteScript -Script $merge -Sudo:($User -ne 'root') -AllowFail | Out-Null
    if ($LASTEXITCODE -ne 0) { $uploadOk = $false }
}
if ($uploadOk) { Info "端口登记簿已更新: $REGISTRY（本机 $NPROXY 条；离线设备端口亦受保护）" }
else { Warn "端口登记簿更新失败（不影响本次隧道；重跑脚本可重试）" }

# 公网可达性
$sgWarn = @()
foreach ($pr in $script:Proxies) {
    if ($pr.Type -eq 'tcp') {
        $banner = ""
        $c = New-Object Net.Sockets.TcpClient
        $reach = $false
        try {
            $t = $c.ConnectAsync($EcsHost, $pr.RP)
            if ($t.Wait(8000) -and $c.Connected) {
                $reach = $true
                try {
                    $s = $c.GetStream(); $s.ReadTimeout = 4000
                    $buf = New-Object byte[] 128
                    $n = $s.Read($buf, 0, 128)
                    if ($n -gt 0) { $banner = [Text.Encoding]::UTF8.GetString($buf, 0, $n).Trim() }
                } catch {}
            }
        } catch {} finally { $c.Close() }
        if ($reach) { Info "PASS | 公网 ${EcsHost}:$($pr.RP) → ${LocalIP}:$($pr.LP)  [$($pr.Name)]  $banner" }
        else {
            Warn "公网 ${EcsHost}:$($pr.RP) 连不通，但 frps 已注册该代理 → 大概率是云安全组未放行 $($pr.RP)/tcp"
            $sgWarn += "$($pr.RP)/tcp"
        }
    } else {
        Info "INFO | UDP 映射 ${EcsHost}:$($pr.RP) → ${LocalIP}:$($pr.LP)/udp  [$($pr.Name)]（UDP 无法从客户端可靠探测，如不通请检查安全组）"
    }
}

$rdpRp = 0; $sshRp = 0
foreach ($pr in $script:Proxies) {
    if ($pr.Type -eq 'tcp' -and $pr.LP -eq 3389 -and $rdpRp -eq 0) { $rdpRp = $pr.RP }
    if ($pr.Type -eq 'tcp' -and $pr.LP -eq 22 -and $sshRp -eq 0) { $sshRp = $pr.RP }
}
Info ""
Info "===================== 部署完成 ====================="
Info "设备标签:   $DEVICE_NAME"
Info "配置文件:   $CONF（仅当前用户+SYSTEM 可读）"
Info "日志:       $LOG"
Info "服务管理:   Restart-ScheduledTask frpc   # 重启；Stop-ScheduledTask frpc 停止"
if ($rdpRp -gt 0) { Info "外网 RDP:   mstsc /v:${EcsHost}:$rdpRp   （或在远程桌面客户端填 ${EcsHost}:$rdpRp）" }
if ($sshRp -gt 0) { Info "外网 SSH:   ssh -p $sshRp $env:USERNAME@$EcsHost" }
if ($sgWarn.Count -gt 0) { Warn "以下步骤需手动完成: 阿里云控制台 → ECS → 安全组 → 入方向放行: $($sgWarn -join ' ')（及对应 UDP），然后重跑本脚本验证" }
Info "新增映射:   重跑本脚本并追加 -Forward <本机端口>[/tcp|/udp|/both]"
Info "===================================================="
}
finally {
    if (Test-Path -LiteralPath $WORK) { Remove-Item -LiteralPath $WORK -Recurse -Force -ErrorAction SilentlyContinue }
}