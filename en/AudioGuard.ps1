<#
    AudioGuard.ps1  v1.1
    Realtek audio auto-guard: resident in the background after logon.
      * polls the audio stack every 20 s; repairs only real failures, stays idle otherwise, never interrupts audio
      * one "jack-detect pre-arm" 90 s after logon: on this machine the Intel Detection Verification
        device fails to load WudfRd at every boot, which stalls jack detection; reloading the codec re-arms it
      * re-arms the same way after wake (power event EventType 7)
      * idle fallback: when the headphone endpoint reads "not plugged" and no audio stream is active, it pre-arms once every 90 min,
        which self-heals "headphones plugged but never enumerated"; it never acts while audio is playing

    Usage:
      AudioGuard.ps1                 Run the guard (started by a scheduled task at logon)
      AudioGuard.ps1 -Status         Print current health
      AudioGuard.ps1 -Once           Single health check
      AudioGuard.ps1 -Once -Repair   Check, and repair immediately if unhealthy
      AudioGuard.ps1 -Status -PreArm  Pre-arm once now (admin, ~20 s of silence)
      AudioGuard.ps1 -Install        Install: copy to ProgramData and register the scheduled task
      AudioGuard.ps1 -Uninstall      Uninstall: remove the scheduled task and stop the guard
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

# Always use full paths: a scheduled task PATH may lack System32, and a bare pnputil.exe fails silently
$script:PnPUtil    = Join-Path $env:SystemRoot 'System32\pnputil.exe'
$script:PowerCfg   = Join-Path $env:SystemRoot 'System32\powercfg.exe'
$script:LastPreArm = [datetime]::MinValue
$script:LastPolicyCheck = [datetime]::MinValue
$script:PreArmGap  = 90   # minutes: minimum gap between idle pre-arms

# ---------------------------------------------------------------- Basics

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

# ---------------------------------------------------------------- Devices and endpoints

function Find-RealtekFunction {
    # Match inside audio devices only; Intel function devices live under INTELAUDIO, the phantom copy under HDAUDIO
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
        # DEVICE_STATE_ACTIVE = 1; the 0x10000000 high bit is an internal flag and does not change the check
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
    # All Realtek-owned render endpoints (with jack role and state)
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
    # Jack state: an ACTIVE Headphone endpoint means Windows has detected the headphones;
    # an existing but non-ACTIVE endpoint (8=unplugged / 4=not present) means it has not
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
    # Never reload while an audio stream is active, so playback is not interrupted
    # Audio drivers only: the powercfg DRIVER section can also list GPU/NIC entries, which are not audio load
    try { $req = (& $script:PowerCfg /requests 2>&1 | Out-String) } catch { return $false }
    return [bool]($req -match '\[DRIVER\].*(Audio|Realtek|Intel)')
}

function Get-DetectionDevice {
    try {
        return (Get-PnpDevice -ErrorAction SilentlyContinue |
            Where-Object { $_.InstanceId -like '*DETECTIONVERIFICATION*' } |
            Select-Object -First 1)
    } catch { return $null }
}

function Repair-IdlePowerPolicy {
    # Keep the Realtek codec out of idle low power, permanently:
    # once the audio class driver idles into low power, jack detection stalls; and this machine's DV (jack
    # offload) also fails to load at boot, so nothing wakes it up - hence "fixed for a few minutes, then unplugged" again.
    # PowerSettings = 3 DWORDs: ConservationIdleTime, PerformanceIdleTime, IdlePowerState
    # IdlePowerState = 0 keeps it in D0 (never powers down). Returns $true when something was changed.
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
            Write-Guard ('codec idle power-down disabled (' + $k.PSChildName + '  IdlePowerState=' + $idle + ' -> 0)')
        } catch {
            Write-Guard ('failed to write the idle power policy: ' + $_.Exception.Message) 'WARN'
        }
    }
    return $changed
}

function Get-JackWarningCount {
    # Count jack-detection related load failures in Kernel-PnP 219/225 within the window
    param([datetime]$Since)
    try {
        $ev = Get-WinEvent -FilterHashtable @{LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-PnP'; Id = 219, 225; StartTime = $Since} -ErrorAction Stop
        return @($ev | Where-Object { $_.Message -match 'DetectionVerification|WudfRd' }).Count
    } catch { return 0 }
}

function Invoke-PreArm {
    # Pre-arm jack detection: reload the function device (codec); costs ~20 s of endpoint rebuild
    # Only runs when no audio stream is active; this is the only software-side fix for "plugged but not detected"
    param([string]$FuncId = '', [string]$Why = '')
    if (Test-AudioBusy) {
        Write-Guard ('pre-arm skipped (audio stream active): ' + $Why)
        return $false
    }
    if (-not $FuncId) {
        $t = Find-RealtekFunction
        if ($t) { $FuncId = $t.Func }
    }
    if (-not $FuncId) { Write-Guard 'pre-arm failed: no Realtek function device' 'WARN'; return $false }

    $script:LastPreArm = Get-Date
    Write-Guard ('pre-arming jack detection (' + $Why + '): reloading codec')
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
        [void]$issues.Add('no Realtek audio device found')
    } else {
        if ($dev.Status -ne 'OK') { [void]$issues.Add('device status ' + $dev.Status) }
        if ($dev.Problem -ne '' -and $dev.Problem -ne '0') { [void]$issues.Add('device problem code ' + $dev.Problem) }
    }

    foreach ($svcName in @('AudioEndpointBuilder', 'Audiosrv')) {
        $s = Get-Service -Name $svcName -ErrorAction SilentlyContinue
        if (-not $s) { [void]$issues.Add('missing service ' + $svcName) }
        elseif ($s.Status -ne 'Running') { [void]$issues.Add('service ' + $svcName + ' is not running') }
    }

    $active = Get-ActiveEndpoints 'Render'
    if ($active -lt 1) { [void]$issues.Add('no ACTIVE Realtek playback endpoint') }

    # Jack-detect offload device (Intel Detection Verification): when it fails, no jack event reaches Windows
    $dv = Get-DetectionDevice
    if ($dv) {
        if ([string]$dv.Status -ne 'OK') { [void]$issues.Add('jack detection device status ' + $dv.Status) }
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

# ---------------------------------------------------------------- Repair

function Invoke-DeviceRestart {
    # Restart only the function device (codec): ~1-3 s of silence, services stay up, jack detection re-initializes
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
        Write-Guard ('device restart did not succeed: ' + $tail) 'WARN'
        return $false
    }

    # Measured: endpoint rebuild takes up to ~20 s here (endpoints are briefly NOTPRESENT); allow 30 s
    for ($i = 0; $i -lt 43; $i++) {
        Start-Sleep -Milliseconds 700
        $now = Get-DeviceState $FuncId
        if ($now -and $now.Status -eq 'OK' -and (Get-ActiveEndpoints 'Render') -ge 1) { return $true }
    }
    Write-Guard 'device did not recover in time after restart' 'WARN'
    return $false
}

function Invoke-JackRefresh {
    # Re-initialize the codec after wake (reset jack detection) - the cheapest fix
    param([string]$FuncId = '')
    return (Invoke-PreArm $FuncId 'system wake')
}

function Invoke-LightRepair {
    param([string]$FuncId = '')
    if (-not $FuncId) {
        $t = Find-RealtekFunction
        if ($t) { $FuncId = $t.Func }
    }
    if (-not $FuncId) { Write-Guard 'no usable device; skipping light repair' 'WARN'; return $false }

    Write-Guard ('light repair: restart vendor service and re-initialize codec ' + $FuncId)
    try { Restart-Service -Name 'RtkAudioUniversalService' -Force -ErrorAction SilentlyContinue } catch { }

    # Reload the jack-detect offload device first (Intel Detection Verification); it alone can fix "no jack events"
    $dv = Get-DetectionDevice
    if ($dv) {
        try { $null = (& $script:PnPUtil /restart-device $dv.InstanceId 2>&1 | Out-String) } catch { }
    }

    # Use restart-device only, never disable/enable: the latter leaves a pending-reboot state that makes every later operation fail
    if (-not (Invoke-DeviceRestart $FuncId)) { return $false }

    # After re-enumeration the services may still be stopped; start them explicitly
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
    if ($h.Healthy) { Write-Guard 'light repair succeeded'; return $true }
    Write-Guard ('still unhealthy after light repair: ' + ($h.Issues -join '; ')) 'WARN'
    return $false
}

function Invoke-FullRepair {
    if (-not (Test-Path -LiteralPath $script:Engine)) { Write-Guard 'Restart-Audio.ps1 is missing; cannot do a deep repair' 'ERROR'; return $false }

    Write-Guard 'deep repair: calling Restart-Audio.ps1 for a full audio stack reload'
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
        Write-Guard 'deep repair succeeded'
        return $true
    }
    Write-Guard ('deep repair failed (exit code ' + $code + '), see ' + $script:EngineOut) 'ERROR'
    return $false
}

function Invoke-Repair {
    param([string]$Why, [string]$FuncId = '')
    Write-Guard ('starting automatic repair: ' + $Why) 'WARN'
    $ok = Invoke-LightRepair $FuncId
    if (-not $ok) { $ok = Invoke-FullRepair }

    $h = Test-AudioHealth $FuncId
    if ($h.Healthy) { Write-Guard 'repair finished; audio driver stack restored' }
    else { Write-Guard ('still unhealthy after repair: ' + ($h.Issues -join '; ')) 'ERROR' }
    return $h.Healthy
}

# ---------------------------------------------------------------- Main watch loop

function Start-Watch {
    $mutex = $null
    try {
        $mutex = New-Object System.Threading.Mutex($false, 'Global\RealtekAudioGuard')
        if (-not $mutex.WaitOne(0)) {
            Write-Guard 'another guard instance is already running; exiting' 'WARN'
            return
        }
    } catch { $mutex = $null }

    try {
        Write-Guard ('guard started, PID ' + $PID)

        $w = $null
        try {
            $w = Register-WmiEvent -Query 'SELECT * FROM Win32_PowerManagementEvent' -ErrorAction Stop
        } catch {
            Write-Guard 'power event subscription failed; polling only' 'WARN'
        }

        $funcId      = $null
        $t = Find-RealtekFunction
        if ($t) { $funcId = $t.Func }

        $lastRepair  = [datetime]::MinValue
        $repairTimes = New-Object System.Collections.ArrayList
        $badStreak   = 0

        # First pre-arm after boot/logon: on this machine the Intel Detection Verification device
        # fails to load WudfRd at every boot, which stalls jack detection; only a codec reload re-arms it
        $startAt     = Get-Date
        $bootArmed   = $false

        # At every start, verify "codec never idles into low power"; revert it immediately if Windows or a driver reset it
        if (Repair-IdlePowerPolicy) { Write-Guard 'idle power policy corrected; takes effect on the next pre-arm reload' }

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
                Write-Guard 'system wake detected'
                Start-Sleep -Seconds 6
                if (-not $funcId) {
                    $t = Find-RealtekFunction
                    if ($t) { $funcId = $t.Func }
                }
                [void](Invoke-JackRefresh $funcId)
            }

            $h = Test-AudioHealth $funcId
            if ($h.Healthy) {
                if ($badStreak -gt 0) { Write-Guard 'audio stack is healthy again' }
                $badStreak = 0

                # Re-check "codec never idles into low power" hourly; revert and reload when it was reset
                if (((Get-Date) - $script:LastPolicyCheck).TotalMinutes -ge 60) {
                    $script:LastPolicyCheck = Get-Date
                    if (Repair-IdlePowerPolicy) { [void](Invoke-PreArm $funcId 'policy fix') }
                }

                # One pre-arm 90 s after boot (let the system settle); if audio is playing, wait for the next poll,
                # for at most 15 min, then log a WARN and leave it to the idle fallback instead of never acting
                if (-not $bootArmed -and ((Get-Date) - $startAt).TotalSeconds -ge 90) {
                    if (-not (Test-AudioBusy)) {
                        $bootArmed = $true
                        $warn = Get-JackWarningCount $startAt
                        $why = 'boot pre-arm'
                        if ($warn -gt 0) { $why += ' (' + $warn + ' jack-detection load failures this boot)' }
                        [void](Invoke-PreArm $funcId $why)
                    }
                    elseif (((Get-Date) - $startAt).TotalMinutes -ge 15) {
                        $bootArmed = $true
                        Write-Guard 'boot pre-arm skipped (audio stream active); leaving it to the idle fallback' 'WARN'
                    }
                }
                elseif ($bootArmed -and -not $h.Jack.Plugged -and
                        ((Get-Date) - $script:LastPreArm).TotalMinutes -ge $script:PreArmGap) {
                    # Idle fallback: when the headphones are not detected the endpoint reads "not plugged", so
                    # nobody is listening and a reload interrupts nothing - perfect for restoring jack detection
                    [void](Invoke-PreArm $funcId 'idle fallback')
                }
                continue
            }

            # The device may have been re-enumerated as a whole; locate it again
            if (-not $funcId -or -not $h.Device) {
                $t = Find-RealtekFunction
                if ($t) { $funcId = $t.Func }
            }

            $badStreak++
            Write-Guard ('poll found a problem (consecutive #' + $badStreak + '): ' + ($h.Issues -join '; ')) 'WARN'

            # Act immediately after wake; for routine polls require 3 consecutive failures (~1 min) to avoid false positives during boot
            if (-not ($resume -or ($badStreak -ge 3))) { continue }

            if (((Get-Date) - $lastRepair).TotalSeconds -lt $script:Cooldown) {
                Write-Guard 'in cooldown; not repairing yet' 'WARN'
                continue
            }

            $recent = @($repairTimes | Where-Object { ((Get-Date) - $_).TotalHours -lt 1 })
            $repairTimes.Clear()
            foreach ($r in $recent) { [void]$repairTimes.Add($r) }
            if ($repairTimes.Count -ge $script:MaxPerHour) {
                Write-Guard 'hourly repair limit reached; pausing repairs' 'WARN'
                Start-Sleep -Seconds 60
                continue
            }

            [void]$repairTimes.Add((Get-Date))
            $lastRepair = Get-Date

            [void](Invoke-Repair ($h.Issues -join '; ') $funcId)
            $badStreak = 0
        }
    } finally {
        try {
            if ($mutex) { $mutex.ReleaseMutex(); $mutex.Dispose() }
        } catch { }
    }
}

# ---------------------------------------------------------------- Install / uninstall

function Install-Guard {
    if (-not (Test-Admin)) {
        Write-Host 'administrator rights required; requesting elevation...'
        $arg = '-NoProfile -ExecutionPolicy Bypass -File "' + $PSCommandPath + '" -Install'
        try { Start-Process -FilePath 'powershell.exe' -ArgumentList $arg -Verb RunAs -ErrorAction Stop }
        catch { Write-Host ('elevation failed: ' + $_.Exception.Message); exit 1 }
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
        Write-Host ('Restart-Audio.ps1 is missing; installation aborted. Keep AudioGuard.ps1 and Restart-Audio.ps1 in the same folder and run again.')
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
            -Settings $settings -Description 'Realtek audio auto-guard: resident after logon, repairs the audio driver stack on wake or on failure' -Force | Out-Null
    } catch {
        Write-Host ('failed to register the scheduled task: ' + $_.Exception.Message)
        exit 1
    }

    Write-Host ('scheduled task registered: ' + $script:TaskName)
    Write-Host ('install directory: ' + $script:DataDir)

    Start-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue
    Write-Host 'the guard is running; you no longer need to start anything manually.'
    Write-Host ('log: ' + $script:LogFile)
    Write-Host ('check status: powershell -NoProfile -ExecutionPolicy Bypass -File "' + $guardPath + '" -Status')
}

function Uninstall-Guard {
    if (-not (Test-Admin)) {
        Write-Host 'administrator rights required; requesting elevation...'
        $arg = '-NoProfile -ExecutionPolicy Bypass -File "' + $PSCommandPath + '" -Uninstall'
        try { Start-Process -FilePath 'powershell.exe' -ArgumentList $arg -Verb RunAs -ErrorAction Stop }
        catch { Write-Host ('elevation failed: ' + $_.Exception.Message); exit 1 }
        exit 0
    }

    try { Stop-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue } catch { }
    try { Unregister-ScheduledTask -TaskName $script:TaskName -Confirm:$false -ErrorAction SilentlyContinue } catch { }

    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -match 'AudioGuard\.ps1' } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

    Write-Host 'scheduled task removed and guard process stopped.'
    Write-Host ('install directory kept (with logs): ' + $script:DataDir)
    Write-Host 'delete it manually if you no longer need it.'
}

# ---------------------------------------------------------------- Entry point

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
    Write-Host ('health: ' + $(if ($h.Healthy) { 'healthy' } else { 'unhealthy' }))
    if ($h.Device) {
        Write-Host ('device: ' + $h.Device.InstanceId)
        Write-Host ('  status=' + $h.Device.Status + '  problem code=' + $h.Device.Problem)
    } else {
        Write-Host 'device: not found'
    }
    Write-Host ('ACTIVE Realtek playback endpoints: ' + $h.Active)
    $j = $h.Jack
    if ($j.Known) {
        Write-Host ('headphone jack: ' + $(if ($j.Plugged) { 'plugged (detected)' } else { 'not plugged / not detected' }) +
                    '  endpoint state=' + $j.HeadphoneRaw)
    } else {
        Write-Host 'headphone jack: no Headphone endpoint found'
    }
    if ($h.DetDev) {
        Write-Host ('jack detection device: ' + $h.DetDev.Status + ' (' + $h.DetDev.FriendlyName + ')')
    } else {
        Write-Host 'jack detection device: not present'
    }
    Write-Host ('audio stream active: ' + $(if (Test-AudioBusy) { 'yes (no reload)' } else { 'no' }))
    Write-Host ('last pre-arm: ' + $(if ($script:LastPreArm -gt [datetime]::MinValue) { $script:LastPreArm.ToString('yyyy-MM-dd HH:mm:ss') } else { 'not yet in this process' }))
    if ($h.Issues.Count -gt 0) { Write-Host ('issues: ' + ($h.Issues -join '; ')) }

    if ($Once -and $Repair -and -not $h.Healthy) {
        if (-not (Test-Admin)) { Write-Host 'administrator rights are required to repair'; exit 1 }
        [void](Invoke-Repair ($h.Issues -join '; ') $funcId)
    }
    if ($PreArm) {
        if (-not (Test-Admin)) { Write-Host 'administrator rights are required to pre-arm'; exit 1 }
        [void](Invoke-PreArm $funcId 'manual')
    }
    exit 0
}

Start-Watch
