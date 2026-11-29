<#
    AudioGuard.ps1  v1.1
    Realtek 音频自动守护：登录后常驻后台。
      · 每 20 秒巡检一次驱动栈健康状况，真的异常才自动修复，正常时不动、不打断声音
      · 开机/登录后 90 秒做一次“插孔检测预武装”：本机 Intel Detection Verification
        设备在每次开机时加载 WudfRd 会失败，导致插孔检测停摆；重载编解码器可重新武装
      · 唤醒（电源事件 EventType 7）后同样重新武装
      · 空闲兜底：耳机端点为“未插入”、且没有任何音频流占用时，每 90 分钟自动预武装一次，
        以此自愈“插着耳机却没被枚举”的状态；有声音在播时绝不动作

    用法：
      AudioGuard.ps1                 常驻守护（由计划任务在登录时自动启动）
      AudioGuard.ps1 -Status         打印当前健康状况
      AudioGuard.ps1 -Once           只做一次健康检查
      AudioGuard.ps1 -Once -Repair   检查，不健康则立即修复
      AudioGuard.ps1 -Status -PreArm 立即执行一次预武装（需管理员，会静音约 20 秒）
      AudioGuard.ps1 -Install        安装：复制到 ProgramData 并注册计划任务
      AudioGuard.ps1 -Uninstall      卸载：移除计划任务并停止守护
#>
param(
    [switch]$Install,
    [switch]$Uninstall,
    [switch]$Once,
    [switch]$Status,
    [switch]$Repair,
    [switch]$PreArm
)

$ErrorActionPreference = 'Continue'

$script:TaskName   = 'RealtekAudioGuard'
$script:DataDir    = Join-Path $env:ProgramData 'RealtekAudioGuard'
$script:Root       = if ($PSScriptRoot) { $PSScriptRoot } else { $script:DataDir }
$script:Engine     = Join-Path $script:DataDir 'Restart-Audio.ps1'
$script:LogDir     = if (Test-Path -LiteralPath $script:DataDir) { $script:DataDir } else { $script:Root }
$script:LogFile    = Join-Path $script:LogDir 'guard.log'
$script:EngineOut  = Join-Path $script:LogDir 'engine_last.out'
$script:Cooldown   = 300
$script:MaxPerHour = 5
$script:Echo       = [bool]($Once -or $Status -or $Repair -or $Install -or $Uninstall -or $PreArm)

# 必须用全路径：计划任务环境里 PATH 不一定含 System32，裸写 pnputil.exe 会静默失败
$script:PnPUtil    = Join-Path $env:SystemRoot 'System32\pnputil.exe'
$script:PowerCfg   = Join-Path $env:SystemRoot 'System32\powercfg.exe'
$script:LastPreArm = [datetime]::MinValue
$script:LastPolicyCheck = [datetime]::MinValue
$script:PreArmGap  = 90   # 分钟：空闲兜底预武装的最小间隔

# ---------------------------------------------------------------- 基础

function Test-Admin {
    try {
        return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

function Write-Guard {
    param([string]$Text, [string]$Level = 'INFO')
    $line = '[{0}] [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Text
    if ($script:Echo) { Write-Host $line }
    try {
        if ((Test-Path -LiteralPath $script:LogFile) -and ((Get-Item -LiteralPath $script:LogFile).Length -gt 512000)) {
            Move-Item -LiteralPath $script:LogFile -Destination ($script:LogFile + '.old') -Force -ErrorAction SilentlyContinue
        }
        Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
    } catch { }
}

# ---------------------------------------------------------------- 设备与端点

function Find-RealtekFunction {
    # 只在音频范围内匹配；Intel 平台的功能设备在 INTELAUDIO 下，幽灵副本在 HDAUDIO 下
    $func = $null
    try {
        $func = Get-PnpDevice -ErrorAction SilentlyContinue |
            Where-Object { $_.InstanceId -match '^(INTELAUDIO|HDAUDIO)\\FUNC_01&VEN_10EC' -and $_.Status -ne 'Unknown' } |
            Sort-Object { if ($_.InstanceId -like 'INTELAUDIO\*') { 0 } else { 1 } } |
            Select-Object -First 1
    } catch { }
    if (-not $func) { return $null }

    $parent = $null
    try { $parent = [string](Get-PnpDeviceProperty -InstanceId $func.InstanceId -KeyName 'DEVPKEY_Device_Parent' -ErrorAction Stop).Data } catch { }

    return [pscustomobject]@{ Func = $func.InstanceId; Parent = $parent }
}

function Get-DeviceState {
    param([string]$InstanceId)
    if (-not $InstanceId) { return $null }
    $d = $null
    try { $d = Get-PnpDevice -InstanceId $InstanceId -ErrorAction Stop } catch { return $null }
    $prob = ''
    try { $prob = [string](Get-PnpDeviceProperty -InstanceId $InstanceId -KeyName 'DEVPKEY_Device_ProblemCode' -ErrorAction Stop).Data } catch { }
    return [pscustomobject]@{ InstanceId = $InstanceId; Status = [string]$d.Status; Problem = $prob }
}

function Get-ActiveEndpoints {
    param([string]$Kind = 'Render')
    $base = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\' + $Kind
    $n = 0
    foreach ($k in (Get-ChildItem $base -ErrorAction SilentlyContinue)) {
        $st = (Get-ItemProperty $k.PSPath -ErrorAction SilentlyContinue).DeviceState
        if ($null -eq $st) { continue }
        # DEVICE_STATE_ACTIVE = 1；高位 0x10000000 是内部标记，不影响判断
        if (-not (($st -band 1) -eq 1)) { continue }
        $name = ''
        try {
            $props = Join-Path $k.PSPath 'Properties'
            $name = [string](Get-ItemProperty -LiteralPath $props -ErrorAction Stop).'{b3f8fa53-0004-438e-9003-51a46e139bfc},6'
        } catch { }
        if ($name -match 'Realtek') { $n++ }
    }
    return $n
}

function Get-RealtekEndpoints {
    # 取本机所有归属 Realtek 的播放端点（含插孔类型与端点状态）
    $base = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\Render'
    $list = New-Object System.Collections.ArrayList
    foreach ($k in (Get-ChildItem $base -ErrorAction SilentlyContinue)) {
        $st = (Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue).DeviceState
        if ($null -eq $st) { continue }
        $props = Join-Path $k.PSPath 'Properties'
        $name = ''
        $role = ''
        try { $name = [string](Get-ItemProperty -LiteralPath $props -ErrorAction Stop).'{b3f8fa53-0004-438e-9003-51a46e139bfc},6' } catch { }
        try { $role = [string](Get-ItemProperty -LiteralPath $props -ErrorAction Stop).'{a45c254e-df1c-4efd-8020-67d146a850e0},2' } catch { }
        if ($name -notmatch 'Realtek') { continue }
        [void]$list.Add([pscustomobject]@{
            Id     = $k.PSChildName
            State  = [int]$st
            Role   = $role
            Active = ((($st -band 1) -eq 1))
        })
    }
    return $list
}

function Get-JackState {
    # 插孔状态：Headphone 端点为 ACTIVE 说明系统已认到耳机；
    # 端点存在但非 ACTIVE（8=未插入 / 4=不存在）说明系统没认到耳机
    $eps = Get-RealtekEndpoints
    $hp  = $eps | Where-Object { $_.Role -eq 'Headphone' -and $_.State -ne 4 } | Select-Object -First 1
    $spk = $eps | Where-Object { $_.Role -eq 'Speaker'   -and $_.Active }        | Select-Object -First 1
    $plugged = [bool]($hp -and $hp.Active)
    return [pscustomobject]@{
        Plugged      = $plugged
        Known        = [bool]$hp
        HeadphoneId  = if ($hp) { $hp.Id } else { '' }
        HeadphoneRaw = if ($hp) { $hp.State } else { -1 }
        SpeakerOk    = [bool]$spk
    }
}

function Test-AudioBusy {
    # 有音频流占用时不做任何重载，避免把正在播放的声音打断
    # 只认音频类驱动请求：powercfg 的 DRIVER 段里也可能出现显卡/网卡，不能一概视为占用
    try { $req = (& $script:PowerCfg /requests 2>&1 | Out-String) } catch { return $false }
    return [bool]($req -match '\[DRIVER\].*(Audio|Realtek|音频|Intel)')
}

function Get-DetectionDevice {
    try {
        return (Get-PnpDevice -ErrorAction SilentlyContinue |
            Where-Object { $_.InstanceId -like '*DETECTIONVERIFICATION*' } |
            Select-Object -First 1)
    } catch { return $null }
}

function Repair-IdlePowerPolicy {
    # 让 Realtek 编解码器永不走空闲低功耗：
    # 音频类驱动一旦空闲进入低功耗，插孔检测就停摆；本机 DV（插孔卸载）开机又加载失败，
    # 没人把插拔事件叫醒它，于是"修好几分钟又变回未插入"。
    # PowerSettings = 3 个 DWORD：ConservationIdleTime, PerformanceIdleTime, IdlePowerState
    # IdlePowerState = 0 表示始终保持 D0（不掉电）。返回 $true 表示本次有改动。
    $cls = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e96c-e325-11ce-bfc1-08002be10318}'
    $changed = $false
    foreach ($k in (Get-ChildItem -LiteralPath $cls -ErrorAction SilentlyContinue)) {
        $p = Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue
        if (-not $p -or [string]$p.DriverDesc -notmatch 'Realtek|IntcAzAud') { continue }
        $ps = $p.PowerSettings
        $idle = $null
        if ($ps -and $ps.Length -ge 12) { $idle = [BitConverter]::ToUInt32($ps, 8) }
        if ($idle -eq 0) { continue }
        try {
            Set-ItemProperty -LiteralPath $k.PSPath -Name 'PowerSettings' -Value ([byte[]]@(0,0,0,0, 0,0,0,0, 0,0,0,0)) -Type Binary -ErrorAction Stop
            $changed = $true
            Write-Guard ('已关闭编解码器空闲掉电（' + $k.PSChildName + '  IdlePowerState=' + $idle + ' -> 0）')
        } catch {
            Write-Guard ('写入空闲掉电策略失败：' + $_.Exception.Message) 'WARN'
        }
    }
    return $changed
}

function Get-JackWarningCount {
    # 统计指定时间窗内 Kernel-PnP 219/225 里与插孔检测相关的加载失败
    param([datetime]$Since)
    try {
        $ev = Get-WinEvent -FilterHashtable @{LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-PnP'; Id = 219, 225; StartTime = $Since} -ErrorAction Stop
        return @($ev | Where-Object { $_.Message -match 'DetectionVerification|WudfRd' }).Count
    } catch { return 0 }
}

function Invoke-PreArm {
    # 预武装插孔检测：重载功能设备（编解码器），代价是约 20 秒端点重建
    # 只在没有音频流占用时执行；这是“插着耳机却没被系统认出”的唯一软件侧解法
    param([string]$FuncId = '', [string]$Why = '')
    if (Test-AudioBusy) {
        Write-Guard ('跳过预武装（有音频流占用）：' + $Why)
        return $false
    }
    if (-not $FuncId) {
        $t = Find-RealtekFunction
        if ($t) { $FuncId = $t.Func }
    }
    if (-not $FuncId) { Write-Guard '预武装失败：找不到 Realtek 功能设备' 'WARN'; return $false }

    $script:LastPreArm = Get-Date
    Write-Guard ('预武装插孔检测（' + $Why + '）：重载编解码器')
    return (Invoke-DeviceRestart $FuncId)
}

function Test-AudioHealth {
    param([string]$FuncId)

    $issues = New-Object System.Collections.ArrayList
    if (-not $FuncId) {
        $t = Find-RealtekFunction
        if ($t) { $FuncId = $t.Func }
    }

    $dev = $null
    if ($FuncId) { $dev = Get-DeviceState $FuncId }
    if (-not $dev) {
        [void]$issues.Add('未找到 Realtek 音频设备')
    } else {
        if ($dev.Status -ne 'OK') { [void]$issues.Add('设备状态 ' + $dev.Status) }
        if ($dev.Problem -ne '' -and $dev.Problem -ne '0') { [void]$issues.Add('设备问题码 ' + $dev.Problem) }
    }

    foreach ($svcName in @('AudioEndpointBuilder', 'Audiosrv')) {
        $s = Get-Service -Name $svcName -ErrorAction SilentlyContinue
        if (-not $s) { [void]$issues.Add('缺少服务 ' + $svcName) }
        elseif ($s.Status -ne 'Running') { [void]$issues.Add('服务 ' + $svcName + ' 未运行') }
    }

    $active = Get-ActiveEndpoints 'Render'
    if ($active -lt 1) { [void]$issues.Add('没有 ACTIVE 的 Realtek 播放端点') }

    # 插孔检测卸载设备（Intel Detection Verification）：它一挂，插孔事件就没人上报
    $dv = Get-DetectionDevice
    if ($dv) {
        if ([string]$dv.Status -ne 'OK') { [void]$issues.Add('插孔检测设备状态 ' + $dv.Status) }
    }

    return [pscustomobject]@{
        Healthy = ($issues.Count -eq 0)
        Issues  = @($issues)
        Active  = $active
        Device  = $dev
        Jack    = (Get-JackState)
        DetDev  = $dv
    }
}

# ---------------------------------------------------------------- 修复

function Invoke-DeviceRestart {
    # 只重启功能设备（编解码器）：约 1~3 秒静音，不停服务，能重新初始化插孔检测
    param([string]$FuncId = '')
    if (-not $FuncId) {
        $t = Find-RealtekFunction
        if ($t) { $FuncId = $t.Func }
    }
    if (-not $FuncId) { return $false }

    $out = ''
    try { $out = (& $script:PnPUtil /restart-device $FuncId 2>&1 | Out-String) } catch { $out = [string]$_ }
    if ($out -match 'Failed|pending system reboot|PendingReboot|not recognized') {
        $tail = (($out.Trim() -split "`r`n") | Select-Object -Last 1)
        Write-Guard ('设备重启未成功：' + $tail) 'WARN'
        return $false
    }

    # 实测本机端点重建最长约 20 秒（期间端点会短暂 NOTPRESENT），给足 30 秒
    for ($i = 0; $i -lt 43; $i++) {
        Start-Sleep -Milliseconds 700
        $now = Get-DeviceState $FuncId
        if ($now -and $now.Status -eq 'OK' -and (Get-ActiveEndpoints 'Render') -ge 1) { return $true }
    }
    Write-Guard '设备重启后未在预期时间内恢复' 'WARN'
    return $false
}

function Invoke-JackRefresh {
    # 唤醒后重初始化编解码器（重置插孔检测），代价最小
    param([string]$FuncId = '')
    return (Invoke-PreArm $FuncId '系统唤醒')
}

function Invoke-LightRepair {
    param([string]$FuncId = '')
    if (-not $FuncId) {
        $t = Find-RealtekFunction
        if ($t) { $FuncId = $t.Func }
    }
    if (-not $FuncId) { Write-Guard '没有可用设备，跳过轻量修复' 'WARN'; return $false }

    Write-Guard ('轻量修复：重启厂商服务并重初始化编解码器 ' + $FuncId)
    try { Restart-Service -Name 'RtkAudioUniversalService' -Force -ErrorAction SilentlyContinue } catch { }

    # 先重载插孔检测卸载设备（Intel Detection Verification），它能单独修复“插孔事件不上报”
    $dv = Get-DetectionDevice
    if ($dv) {
        try { $null = (& $script:PnPUtil /restart-device $dv.InstanceId 2>&1 | Out-String) } catch { }
    }

    # 只用 restart-device，不要用 disable/enable：后者会留下“待重启完成”的状态，反而让后续操作全部失败
    if (-not (Invoke-DeviceRestart $FuncId)) { return $false }

    # 设备重新枚举后系统服务可能仍是停止状态，补一次启动
    foreach ($svcName in @('AudioEndpointBuilder', 'Audiosrv')) {
        $s = Get-Service -Name $svcName -ErrorAction SilentlyContinue
        if ($s -and $s.Status -ne 'Running') {
            try { Start-Service -Name $svcName -ErrorAction SilentlyContinue } catch { }
        }
    }
    for ($i = 0; $i -lt 8; $i++) {
        $up = $true
        foreach ($svcName in @('AudioEndpointBuilder', 'Audiosrv')) {
            $s = Get-Service -Name $svcName -ErrorAction SilentlyContinue
            if (-not $s -or $s.Status -ne 'Running') { $up = $false }
        }
        if ($up) { break }
        Start-Sleep -Milliseconds 700
    }

    $h = Test-AudioHealth $FuncId
    if ($h.Healthy) { Write-Guard '轻量修复成功'; return $true }
    Write-Guard ('轻量修复后仍异常：' + ($h.Issues -join '；')) 'WARN'
    return $false
}

function Invoke-FullRepair {
    if (-not (Test-Path -LiteralPath $script:Engine)) { Write-Guard '缺少 Restart-Audio.ps1，无法深度修复' 'ERROR'; return $false }

    Write-Guard '深度修复：调用 Restart-Audio.ps1 完整重载音频驱动栈'
    $out = $script:EngineOut
    $err = $out + '.err'
    Remove-Item -LiteralPath $out, $err -Force -ErrorAction SilentlyContinue

    $arg = '-NoProfile -ExecutionPolicy Bypass -File "' + $script:Engine + '"'
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $arg -RedirectStandardOutput $out -RedirectStandardError $err -WindowStyle Hidden -PassThru
    $null = $p.WaitForExit(180000)

    $code = $null
    try {
        $text = [IO.File]::ReadAllText($out, [Text.Encoding]::UTF8)
        $m = [regex]::Match($text, '\[EXITCODE\]\s*(\d+)')
        if ($m.Success) { $code = [int]$m.Groups[1].Value }
    } catch { }
    if ($null -eq $code -and $p.HasExited) { try { $code = $p.ExitCode } catch { } }

    if ($null -ne $code -and $code -eq 0) {
        Write-Guard '深度修复成功'
        return $true
    }
    Write-Guard ('深度修复失败（退出码 ' + $code + '），详见 ' + $script:EngineOut) 'ERROR'
    return $false
}

function Invoke-Repair {
    param([string]$Why, [string]$FuncId = '')
    Write-Guard ('开始自动修复：' + $Why) 'WARN'
    $ok = Invoke-LightRepair $FuncId
    if (-not $ok) { $ok = Invoke-FullRepair }

    $h = Test-AudioHealth $FuncId
    if ($h.Healthy) { Write-Guard '修复完成，音频驱动栈已恢复' }
    else { Write-Guard ('修复后仍异常：' + ($h.Issues -join '；')) 'ERROR' }
    return $h.Healthy
}

# ---------------------------------------------------------------- 守护主循环

function Start-Watch {
    $mutex = $null
    try {
        $mutex = New-Object System.Threading.Mutex($false, 'Global\RealtekAudioGuard')
        if (-not $mutex.WaitOne(0)) {
            Write-Guard '已有守护进程在运行，本实例退出' 'WARN'
            return
        }
    } catch { $mutex = $null }

    try {
        Write-Guard ('守护启动，PID ' + $PID)

        $w = $null
        try {
            $w = Register-WmiEvent -Query 'SELECT * FROM Win32_PowerManagementEvent' -ErrorAction Stop
        } catch {
            Write-Guard '电源事件订阅失败，仅做定时巡检' 'WARN'
        }

        $funcId      = $null
        $t = Find-RealtekFunction
        if ($t) { $funcId = $t.Func }

        $lastRepair  = [datetime]::MinValue
        $repairTimes = New-Object System.Collections.ArrayList
        $badStreak   = 0

        # 开机/登录后的第一次预武装：本机 Intel Detection Verification 在每次开机时
        # 加载 WudfRd 都会失败，导致插孔检测停摆，只有重载编解码器才能重新武装
        $startAt     = Get-Date
        $bootArmed   = $false

        # 每次启动先确认"编解码器永不空闲掉电"，被系统或驱动重置过就立刻改回来
        if (Repair-IdlePowerPolicy) { Write-Guard '空闲掉电策略已纠正，将在预武装重载时生效' }

        while ($true) {
            $ev = $null
            try { $ev = Wait-Event -Timeout 20 } catch { Start-Sleep -Seconds 20 }

            $resume = $false
            if ($ev) {
                $etype = -1
                try { $etype = [int]$ev.SourceEventArgs.NewEvent.EventType } catch { }
                if ($etype -eq 7) { $resume = $true }
                try { Remove-Event -EventIdentifier $ev.EventIdentifier -ErrorAction SilentlyContinue } catch { }
            }

            if ($resume) {
                Write-Guard '检测到系统唤醒'
                Start-Sleep -Seconds 6
                if (-not $funcId) {
                    $t = Find-RealtekFunction
                    if ($t) { $funcId = $t.Func }
                }
                [void](Invoke-JackRefresh $funcId)
            }

            $h = Test-AudioHealth $funcId
            if ($h.Healthy) {
                if ($badStreak -gt 0) { Write-Guard '音频栈已恢复正常' }
                $badStreak = 0

                # 每小时复查一次"编解码器永不空闲掉电"，被系统/驱动重置就改回来并重载生效
                if (((Get-Date) - $script:LastPolicyCheck).TotalMinutes -ge 60) {
                    $script:LastPolicyCheck = Get-Date
                    if (Repair-IdlePowerPolicy) { [void](Invoke-PreArm $funcId '策略纠正') }
                }

                # 开机后 90 秒（等系统初始化完）做一次预武装；有声音在播就等下一轮，
                # 最多等 15 分钟，之后记一条 WARN 交给空闲兜底，避免一直卡着不动作
                if (-not $bootArmed -and ((Get-Date) - $startAt).TotalSeconds -ge 90) {
                    if (-not (Test-AudioBusy)) {
                        $bootArmed = $true
                        $warn = Get-JackWarningCount $startAt
                        $why = '开机预武装'
                        if ($warn -gt 0) { $why += '（本次启动有 ' + $warn + ' 条插孔检测加载失败）' }
                        [void](Invoke-PreArm $funcId $why)
                    }
                    elseif (((Get-Date) - $startAt).TotalMinutes -ge 15) {
                        $bootArmed = $true
                        Write-Guard '开机预武装被音频流占用，已跳过，改为空闲时兜底' 'WARN'
                    }
                }
                elseif ($bootArmed -and -not $h.Jack.Plugged -and
                        ((Get-Date) - $script:LastPreArm).TotalMinutes -ge $script:PreArmGap) {
                    # 空闲兜底：系统认不到耳机时，耳机端点为“未插入”，此时无人监听，
                    # 重载不会打断任何声音，正好用来恢复插孔检测
                    [void](Invoke-PreArm $funcId '空闲兜底')
                }
                continue
            }

            # 设备可能被整套重新枚举，重新定位一次
            if (-not $funcId -or -not $h.Device) {
                $t = Find-RealtekFunction
                if ($t) { $funcId = $t.Func }
            }

            $badStreak++
            Write-Guard ('巡检发现异常（连续第 ' + $badStreak + ' 次）：' + ($h.Issues -join '；')) 'WARN'

            # 唤醒后立刻处理；日常巡检连续 3 次（约 1 分钟）异常才动手，避免开机初始化阶段的误判
            if (-not ($resume -or ($badStreak -ge 3))) { continue }

            if (((Get-Date) - $lastRepair).TotalSeconds -lt $script:Cooldown) {
                Write-Guard '处于冷却期，暂不修复' 'WARN'
                continue
            }

            $recent = @($repairTimes | Where-Object { ((Get-Date) - $_).TotalHours -lt 1 })
            $repairTimes.Clear()
            foreach ($r in $recent) { [void]$repairTimes.Add($r) }
            if ($repairTimes.Count -ge $script:MaxPerHour) {
                Write-Guard '一小时内修复次数已达上限，暂停修复' 'WARN'
                Start-Sleep -Seconds 60
                continue
            }

            [void]$repairTimes.Add((Get-Date))
            $lastRepair = Get-Date

            [void](Invoke-Repair ($h.Issues -join '；') $funcId)
            $badStreak = 0
        }
    } finally {
        try {
            if ($mutex) { $mutex.ReleaseMutex(); $mutex.Dispose() }
        } catch { }
    }
}

# ---------------------------------------------------------------- 安装 / 卸载

function Install-Guard {
    if (-not (Test-Admin)) {
        Write-Host '需要管理员权限，正在请求提升...'
        $arg = '-NoProfile -ExecutionPolicy Bypass -File "' + $PSCommandPath + '" -Install'
        try { Start-Process -FilePath 'powershell.exe' -ArgumentList $arg -Verb RunAs -ErrorAction Stop }
        catch { Write-Host ('提升失败：' + $_.Exception.Message); exit 1 }
        exit 0
    }

    New-Item -ItemType Directory -Force -Path $script:DataDir | Out-Null

    $here = $PSScriptRoot
    foreach ($f in @('AudioGuard.ps1', 'Restart-Audio.ps1')) {
        $s = Join-Path $here $f
        if (Test-Path -LiteralPath $s) {
            $d = Join-Path $script:DataDir $f
            if ($s -ne $d) { Copy-Item -LiteralPath $s -Destination $d -Force }
        }
    }

    if (-not (Test-Path -LiteralPath $script:Engine)) {
        Write-Host ('缺少 Restart-Audio.ps1，安装中止。请把 AudioGuard.ps1 与 Restart-Audio.ps1 放在同一文件夹后再运行。')
        exit 1
    }

    $guardPath = Join-Path $script:DataDir 'AudioGuard.ps1'
    $arg = '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $guardPath + '"'

    $action    = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arg
    $trigger   = New-ScheduledTaskTrigger -AtLogOn
    $principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Highest
    $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
                     -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) `
                     -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)

    try {
        Register-ScheduledTask -TaskName $script:TaskName -Action $action -Trigger $trigger -Principal $principal `
            -Settings $settings -Description 'Realtek 音频自动守护：登录后常驻，唤醒与异常时自动修复音频驱动栈' -Force | Out-Null
    } catch {
        Write-Host ('注册计划任务失败：' + $_.Exception.Message)
        exit 1
    }

    Write-Host ('已注册计划任务：' + $script:TaskName)
    Write-Host ('安装目录：' + $script:DataDir)

    Start-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue
    Write-Host '守护已启动，现在起无需再手动运行程序。'
    Write-Host ('日志：' + $script:LogFile)
    Write-Host ('查看状态：powershell -NoProfile -ExecutionPolicy Bypass -File "' + $guardPath + '" -Status')
}

function Uninstall-Guard {
    if (-not (Test-Admin)) {
        Write-Host '需要管理员权限，正在请求提升...'
        $arg = '-NoProfile -ExecutionPolicy Bypass -File "' + $PSCommandPath + '" -Uninstall'
        try { Start-Process -FilePath 'powershell.exe' -ArgumentList $arg -Verb RunAs -ErrorAction Stop }
        catch { Write-Host ('提升失败：' + $_.Exception.Message); exit 1 }
        exit 0
    }

    try { Stop-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue } catch { }
    try { Unregister-ScheduledTask -TaskName $script:TaskName -Confirm:$false -ErrorAction SilentlyContinue } catch { }

    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -match 'AudioGuard\.ps1' } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

    Write-Host '已移除计划任务并停止守护进程。'
    Write-Host ('安装目录保留（含日志）：' + $script:DataDir)
    Write-Host '如不需要可手动删除该目录。'
}

# ---------------------------------------------------------------- 入口

if ($Install) {
    Install-Guard
    exit 0
}

if ($Uninstall) {
    Uninstall-Guard
    exit 0
}

if ($Status -or $Once -or $PreArm) {
    $t = Find-RealtekFunction
    $funcId = $null
    if ($t) { $funcId = $t.Func }

    $h = Test-AudioHealth $funcId
    Write-Host ('健康状况：' + $(if ($h.Healthy) { '正常' } else { '异常' }))
    if ($h.Device) {
        Write-Host ('设备：' + $h.Device.InstanceId)
        Write-Host ('  状态=' + $h.Device.Status + '  问题码=' + $h.Device.Problem)
    } else {
        Write-Host '设备：未找到'
    }
    Write-Host ('ACTIVE 的 Realtek 播放端点：' + $h.Active)
    $j = $h.Jack
    if ($j.Known) {
        Write-Host ('耳机插孔：' + $(if ($j.Plugged) { '已插入（系统已认到耳机）' } else { '未插入 / 系统没认到' }) +
                    '  端点状态=' + $j.HeadphoneRaw)
    } else {
        Write-Host '耳机插孔：找不到 Headphone 端点'
    }
    if ($h.DetDev) {
        Write-Host ('插孔检测设备：' + $h.DetDev.Status + '（' + $h.DetDev.FriendlyName + '）')
    } else {
        Write-Host '插孔检测设备：不存在'
    }
    Write-Host ('有音频流占用：' + $(if (Test-AudioBusy) { '是（不做任何重载）' } else { '否' }))
    Write-Host ('上次预武装：' + $(if ($script:LastPreArm -gt [datetime]::MinValue) { $script:LastPreArm.ToString('yyyy-MM-dd HH:mm:ss') } else { '本进程尚未执行' }))
    if ($h.Issues.Count -gt 0) { Write-Host ('问题：' + ($h.Issues -join '；')) }

    if ($Once -and $Repair -and -not $h.Healthy) {
        if (-not (Test-Admin)) { Write-Host '需要管理员权限才能修复'; exit 1 }
        [void](Invoke-Repair ($h.Issues -join '；') $funcId)
    }
    if ($PreArm) {
        if (-not (Test-Admin)) { Write-Host '需要管理员权限才能预武装'; exit 1 }
        [void](Invoke-PreArm $funcId '手动')
    }
    exit 0
}

Start-Watch
