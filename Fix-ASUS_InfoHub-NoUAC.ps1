#Requires -Version 5.1
<#
    ASUS_InfoHub 开机 UAC 修复工具   v2.0.0
    ------------------------------------------------------------------
    问题：ASUS_InfoHub.exe 的清单要求管理员权限（requireAdministrator），
          华硕却把它写成普通的注册表 Run 键启动项。Windows 无法为 Run 键
          静默提权，于是每次登录都必须弹一次 UAC。

    思路：把“Run 键自启”换成“计划任务 + 最高权限”自启。计划任务在创建时
          就由管理员授权，之后登录时系统直接用完整令牌启动它，不再弹 UAC。

    用法：
      双击 Fix-ASUS-InfoHub-UAC.cmd          （推荐：自动提权 + 中文菜单）
      powershell -ExecutionPolicy Bypass -File .\Fix-ASUS_InfoHub-NoUAC.ps1

    命令行参数：
      -Mode Interactive|Task|Disable|Revert|Status|Test
      -DelaySeconds <秒>   登录后延迟启动秒数，默认 15
      -StartNow            创建任务后立即启动一次
      -DryRun              只预览，不修改系统
      -NoPause             结束时不等回车（供脚本调用）

    许可证：MIT
#>
[CmdletBinding()]
param(
    [ValidateSet('Interactive', 'Task', 'Disable', 'Revert', 'Status', 'Test')]
    [string] $Mode = 'Interactive',
    [int]    $DelaySeconds = 15,
    [switch] $StartNow,
    [switch] $DryRun,
    [switch] $NoPause
)

$ErrorActionPreference = 'Stop'

$Script:Version   = '2.0.0'
$Script:AppPath   = 'C:\Program Files (x86)\ASUS_InfoHub\ASUS_InfoHub.exe'
$Script:AppArgs   = 'min'
$Script:AppFolder = Split-Path -Parent $Script:AppPath
$Script:TaskName  = 'ASUS_InfoHub_AutoStart'
$Script:RunName   = 'ASUS_InfoHub'
$Script:WorkDir   = 'C:\ProgramData\ASUS_InfoHub_NoUAC'
$Script:TaskXml   = Join-Path $Script:WorkDir 'task.xml'
$Script:BackupFile = Join-Path $Script:WorkDir 'run-backup.json'
$Script:LogFile    = Join-Path $Script:WorkDir 'fix.log'
$Script:RunKeys = @(
    @{ Path = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'; Scope = '当前用户' },
    @{ Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'; Scope = '所有用户 (64 位)' },
    @{ Path = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'; Scope = '所有用户 (32 位)' }
)

# ================================================================ 基础工具 ====

function Get-TextWidth {
    param([string] $Text)
    $width = 0
    foreach ($ch in $Text.ToCharArray()) {
        if ([int] $ch -ge 0x1100) { $width += 2 } else { $width += 1 }
    }
    return $width
}

function Format-Row {
    param([string] $Label, [string] $Value, [int] $Width = 14)
    $pad = $Width - (Get-TextWidth $Label)
    if ($pad -lt 1) { $pad = 1 }
    return "  $Label" + (' ' * $pad) + $Value
}

function Write-Bar {
    param([string] $Char = '=')
    Write-Host ($Char * 66) -ForegroundColor DarkCyan
}

function Write-Title {
    param([string] $Text)
    Write-Bar
    Write-Host "  $Text" -ForegroundColor Cyan
    Write-Bar
}

function Write-Section {
    param([string] $Text)
    Write-Host ''
    Write-Host "【$Text】" -ForegroundColor Yellow
}

function Write-Note {
    param([string] $Text, [string] $Color = 'DarkGray')
    Write-Host "  $Text" -ForegroundColor $Color
}

function Test-IsAdmin {
    $identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Write-Log {
    param([string] $Message)
    if ($DryRun) { return }
    try {
        if (-not (Test-Path -LiteralPath $Script:WorkDir)) {
            New-Item -ItemType Directory -Path $Script:WorkDir -Force | Out-Null
        }
        $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
        Add-Content -LiteralPath $Script:LogFile -Value $line -Encoding UTF8
    }
    catch { }
}

function Read-RawText {
    param([string] $Path)
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    try { $bytes = [System.IO.File]::ReadAllBytes($Path) } catch { return '' }
    if ($bytes.Length -eq 0) { return '' }

    $isUtf16 = $false
    if ($bytes.Length -ge 2 -and (($bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) -or ($bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF))) {
        $isUtf16 = $true
    }
    else {
        $nulls = 0
        $limit = [Math]::Min($bytes.Length, 64)
        for ($i = 0; $i -lt $limit; $i++) { if ($bytes[$i] -eq 0) { $nulls++ } }
        if ($nulls -gt 4) { $isUtf16 = $true }
    }

    if ($isUtf16) { return ([System.Text.Encoding]::Unicode.GetString($bytes)).Trim([char] 0, [char] 0xFEFF) }
    return [System.Text.Encoding]::UTF8.GetString($bytes)
}

# ============================================================ 系统状态读取 ====

function Get-AppInfo {
    $exists = Test-Path -LiteralPath $Script:AppPath
    $version = ''
    if ($exists) {
        try { $version = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($Script:AppPath).FileVersion } catch { }
    }
    $processes = @(Get-Process -Name 'ASUS_InfoHub' -ErrorAction SilentlyContinue)
    return [pscustomobject]@{
        Exists    = $exists
        Version   = $version
        Processes = $processes
    }
}

function Get-RunEntries {
    $list = New-Object System.Collections.ArrayList
    foreach ($key in $Script:RunKeys) {
        if (-not (Test-Path -LiteralPath $key.Path)) { continue }
        try {
            $item = Get-ItemProperty -LiteralPath $key.Path -Name $Script:RunName -ErrorAction Stop
            $value = [string] $item.$($Script:RunName)
            [void] $list.Add([pscustomobject]@{ Path = $key.Path; Scope = $key.Scope; Value = $value })
        }
        catch { }
    }
    return @($list.ToArray())
}

function Invoke-SchTasks {
    param([string] $ArgumentLine)

    $exe     = Join-Path $env:SystemRoot 'System32\schtasks.exe'
    $id      = [guid]::NewGuid().ToString('N')
    $outFile = Join-Path $env:TEMP "asus-uac-$id.out"
    $errFile = Join-Path $env:TEMP "asus-uac-$id.err"

    try {
        $null = Start-Process -FilePath $exe -ArgumentList $ArgumentLine -Wait `
            -NoNewWindow -RedirectStandardOutput $outFile -RedirectStandardError $errFile
    }
    catch {
        return [pscustomobject]@{ Text = ''; Error = $_.Exception.Message }
    }

    $text  = Read-RawText $outFile
    $errorText = Read-RawText $errFile
    Remove-Item $outFile, $errFile -Force -ErrorAction SilentlyContinue
    return [pscustomobject]@{ Text = $text; Error = $errorText }
}

function Get-TaskInfo {
    $result = Invoke-SchTasks ("/query /tn {0} /xml" -f $Script:TaskName)
    $exists = ($result.Text -match '<Task\s') -or ($result.Text -match '<Task>')
    $info = [pscustomobject]@{
        Exists    = $exists
        RunLevel  = ''
        Delay     = ''
        Command   = ''
        Arguments = ''
        LogonType = ''
        Raw       = $result.Text
    }
    if (-not $exists) { return $info }

    if ($result.Text -match '<RunLevel>([^<]+)</RunLevel>') { $info.RunLevel = $Matches[1].Trim() }
    if ($result.Text -match '<Delay>([^<]+)</Delay>')       { $info.Delay    = $Matches[1].Trim() }
    if ($result.Text -match '<Command>([^<]+)</Command>')   { $info.Command  = $Matches[1].Trim() }
    if ($result.Text -match '<Arguments>([^<]*)</Arguments>') { $info.Arguments = $Matches[1].Trim() }
    if ($result.Text -match '<LogonType>([^<]+)</LogonType>') { $info.LogonType = $Matches[1].Trim() }
    return $info
}

function Get-OverallState {
    param($App, $RunEntries, $Task, [bool] $BackupExists)

    $state = [pscustomobject]@{
        Code  = 'NoAutostart'
        Text  = '未配置开机自启'
        Color = 'Gray'
        Hint  = '开机不会启动，也不会弹 UAC。需要时手动打开程序。'
    }

    if (-not $App.Exists) {
        $state.Code  = 'AppMissing'
        $state.Text  = '找不到 ASUS_InfoHub'
        $state.Color = 'Red'
        $state.Hint  = "请确认程序安装路径：$($Script:AppPath)"
        return $state
    }

    if ($RunEntries.Count -eq 0 -and -not $Task.Exists -and $BackupExists) {
        $state.Code  = 'Incomplete'
        $state.Text  = '上次修复没做完'
        $state.Color = 'Yellow'
        $state.Hint  = '启动项已删除，但计划任务不存在（现在不会自动启动）。执行 [1] 补齐即可。'
    }
    elseif ($RunEntries.Count -gt 0 -and $Task.Exists) {
        $state.Code  = 'Conflict'
        $state.Text  = '配置冲突：Run 键和计划任务同时存在'
        $state.Color = 'Yellow'
        $state.Hint  = '可能启动两次；建议执行 [1] 修复。'
    }
    elseif ($RunEntries.Count -gt 0) {
        $state.Code  = 'WillPrompt'
        $state.Text  = '开机时会弹 UAC'
        $state.Color = 'Red'
        $state.Hint  = '这就是你现在遇到的问题；执行 [1] 即可修复。'
    }
    elseif ($Task.Exists -and $Task.RunLevel -eq 'HighestAvailable') {
        $state.Code  = 'Fixed'
        $state.Text  = '已修复：计划任务静默提权'
        $state.Color = 'Green'
        $state.Hint  = '开机以管理员权限静默启动，不再弹 UAC。'
    }
    elseif ($Task.Exists) {
        $state.Code  = 'TaskNotElevated'
        $state.Text  = '计划任务未使用最高权限'
        $state.Color = 'Yellow'
        $state.Hint  = '仍可能弹 UAC；建议执行 [1] 重建任务。'
    }

    return $state
}

function Show-Environment {
    param($App, $RunEntries, $Task, $State)

    $osName = [System.Environment]::OSVersion.VersionString
    try {
        $cv = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
        $build = ''
        if ($cv.CurrentBuild) {
            $build = [string] $cv.CurrentBuild
            if ($cv.UBR) { $build = $build + '.' + $cv.UBR }
        }
        $display = $cv.DisplayVersion
        if (-not $display) { $display = $cv.ReleaseId }
        $osName = ('{0} {1} (build {2})' -f $cv.ProductName, $display, $build)
        $osName = ($osName -replace '\s+', ' ').Trim()
    }
    catch { }

    $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $appLine = $Script:AppPath
    if (-not $App.Exists) { $appLine += '   [未找到]' }

    Write-Section '环境'
    Write-Host (Format-Row 'Windows' $osName.Trim()) -ForegroundColor Gray
    Write-Host (Format-Row '用户' $user) -ForegroundColor Gray
    Write-Host (Format-Row '程序' $appLine) -ForegroundColor Gray
    if ($App.Version) { Write-Host (Format-Row '程序版本' $App.Version) -ForegroundColor Gray }

    if ($App.Processes.Count -gt 0) {
        $pids = ($App.Processes | ForEach-Object { $_.Id }) -join ', '
        Write-Host (Format-Row '运行中' "是（PID $pids）") -ForegroundColor Gray
    }
    else {
        Write-Host (Format-Row '运行中' '否') -ForegroundColor Gray
    }

    Write-Section '当前配置'
    if ($RunEntries.Count -gt 0) {
        $scopes = ($RunEntries | ForEach-Object { $_.Scope }) -join ' + '
        Write-Host (Format-Row '启动项' "$($RunEntries.Count) 处（$scopes）") -ForegroundColor Red
        foreach ($entry in $RunEntries) {
            Write-Note ("  {0}：{1}" -f $entry.Scope, $entry.Value)
        }
    }
    else {
        Write-Host (Format-Row '启动项' '无（Run 键已清理）') -ForegroundColor Gray
    }

    if ($Task.Exists) {
        $delayText = ''
        if ($Task.Delay -match 'PT(\d+)S') { $delayText = "，延迟 $($Matches[1]) 秒" }
        Write-Host (Format-Row '计划任务' "已创建（$($Task.RunLevel)$delayText）") -ForegroundColor Green
    }
    else {
        Write-Host (Format-Row '计划任务' '未创建') -ForegroundColor Gray
    }

    if (Test-Path -LiteralPath $Script:BackupFile) {
        Write-Host (Format-Row '备份文件' '已保存（可用 [3] 还原）') -ForegroundColor Gray
    }

    Write-Section '结论'
    Write-Host (Format-Row '状态' $State.Text) -ForegroundColor $State.Color
    Write-Note $State.Hint $State.Color
}

# ================================================================ 系统变更 ====

function Save-RunBackup {
    $entries = @(Get-RunEntries)
    if ($entries.Count -eq 0) { return 0 }
    if (Test-Path -LiteralPath $Script:BackupFile) { return 0 }
    if ($DryRun) {
        Write-Note "[预览] 将备份 $($entries.Count) 个启动项到 $($Script:BackupFile)"
        return $entries.Count
    }
    if (-not (Test-Path -LiteralPath $Script:WorkDir)) {
        New-Item -ItemType Directory -Path $Script:WorkDir -Force | Out-Null
    }
    $entries | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $Script:BackupFile -Encoding UTF8
    Write-Note "已备份原始启动项 → $($Script:BackupFile)"
    Write-Log "backup: $($entries.Count) run entries -> $($Script:BackupFile)"
    return $entries.Count
}

function Remove-RunEntries {
    $removed = 0
    foreach ($key in $Script:RunKeys) {
        if (-not (Test-Path -LiteralPath $key.Path)) { continue }
        try {
            $item = Get-ItemProperty -LiteralPath $key.Path -Name $Script:RunName -ErrorAction Stop
        }
        catch { continue }

        if ($DryRun) {
            Write-Note "[预览] 将删除启动项：$($key.Scope)"
            $removed++
            continue
        }
        Remove-ItemProperty -LiteralPath $key.Path -Name $Script:RunName -Force
        Write-Note "已删除启动项：$($key.Scope)"
        Write-Log "remove run entry: $($key.Path)"
        $removed++
    }
    return $removed
}

function Restore-RunEntries {
    if (-not (Test-Path -LiteralPath $Script:BackupFile)) {
        Write-Note '没有找到备份，无法还原。' 'Yellow'
        return 0
    }
    $entries = @(Get-Content -LiteralPath $Script:BackupFile -Raw | ConvertFrom-Json)
    $restored = 0
    foreach ($entry in $entries) {
        if ($DryRun) {
            Write-Note "[预览] 将还原启动项：$($entry.Key)"
            $restored++
            continue
        }
        if (-not (Test-Path -LiteralPath $entry.Key)) {
            New-Item -Path $entry.Key -Force | Out-Null
        }
        Set-ItemProperty -LiteralPath $entry.Key -Name $Script:RunName -Value ([string] $entry.Value)
        Write-Note "已还原启动项：$($entry.Key)"
        Write-Log "restore run entry: $($entry.Key)"
        $restored++
    }
    return $restored
}

function Remove-AppTask {
    $task = Get-TaskInfo
    if (-not $task.Exists) {
        Write-Note '计划任务不存在，跳过。'
        return $false
    }
    if ($DryRun) {
        Write-Note "[预览] 将删除计划任务：$($Script:TaskName)"
        return $true
    }
    $null = Invoke-SchTasks ("/delete /tn {0} /f" -f $Script:TaskName)
    $after = Get-TaskInfo
    if ($after.Exists) {
        throw "删除计划任务失败，请用管理员身份重试。"
    }
    Write-Note "已删除计划任务：$($Script:TaskName)"
    Write-Log "delete task: $($Script:TaskName)"
    return $true
}

function New-TaskXml {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value

    $service = New-Object -ComObject Schedule.Service
    $service.Connect()

    $definition = $service.NewTask(0)
    $definition.RegistrationInfo.Description =
        'Starts ASUS_InfoHub elevated at logon without a UAC prompt (replaces the ASUS Run-key autostart).'

    $principal = $definition.Principal
    $principal.UserId    = $sid
    $principal.LogonType = 3   # TASK_LOGON_INTERACTIVE_TOKEN
    $principal.RunLevel  = 1   # TASK_RUNLEVEL_HIGHEST

    $settings = $definition.Settings
    $settings.Enabled                    = $true
    $settings.DisallowStartIfOnBatteries = $false
    $settings.StopIfGoingOnBatteries     = $false
    $settings.StartWhenAvailable         = $true
    $settings.ExecutionTimeLimit         = 'PT0S'
    $settings.MultipleInstances          = 2   # IGNORE_NEW
    $settings.AllowDemandStart           = $true

    $trigger = $definition.Triggers.Create(9)  # LOGON
    $trigger.UserId  = $sid
    $trigger.Enabled = $true
    $trigger.Delay   = 'PT{0}S' -f [Math]::Max($DelaySeconds, 0)

    $action = $definition.Actions.Create(0)    # EXEC
    $action.Path             = $Script:AppPath
    $action.Arguments        = $Script:AppArgs
    $action.WorkingDirectory = $Script:AppFolder

    $xml = $definition.XmlText

    # 让系统自己再解析一遍，确认定义合法
    $check = $service.NewTask(0)
    $check.XmlText = $xml

    return $xml
}

function Register-AppTask {
    if (-not (Test-Path -LiteralPath $Script:AppPath)) {
        throw "找不到程序：$($Script:AppPath)"
    }

    if ($DryRun) {
        try {
            $preview = New-TaskXml
        }
        catch {
            Write-Note "无法生成任务定义预览：$($_.Exception.Message)" 'Yellow'
            return
        }
        Write-Note "[预览] 将创建计划任务：$($Script:TaskName)"
        Write-Host ''
        Write-Host '  --- 任务定义预览 ---' -ForegroundColor DarkCyan
        foreach ($line in ($preview -split "`r?`n")) {
            if ($line.Trim()) { Write-Host "  $line" -ForegroundColor DarkGray }
        }
        Write-Host '  --------------------' -ForegroundColor DarkCyan
        return
    }

    if (-not (Test-Path -LiteralPath $Script:WorkDir)) {
        New-Item -ItemType Directory -Path $Script:WorkDir -Force | Out-Null
    }

    $errors = New-Object System.Collections.ArrayList

    # 方式一：用系统生成的任务定义（正常路径）
    try {
        $xml = New-TaskXml
        [System.IO.File]::WriteAllText($Script:TaskXml, $xml, (New-Object System.Text.UnicodeEncoding($false, $true)))
        $result = Invoke-SchTasks ("/create /tn {0} /xml {1} /f" -f $Script:TaskName, $Script:TaskXml)
        if (-not (Get-TaskInfo).Exists) {
            [void] $errors.Add('XML: ' + (($result.Error + ' ' + $result.Text).Trim()))
        }
    }
    catch {
        [void] $errors.Add('XML: ' + $_.Exception.Message)
    }

    # 方式二：完全不依赖 XML 的命令行创建
    if (-not (Get-TaskInfo).Exists) {
        Write-Note 'XML 方式未成功，改用命令行参数方式重试……' 'Yellow'
        $commandLine = '"{0}" {1}' -f $Script:AppPath, $Script:AppArgs
        $delayText   = '0000:{0:00}' -f [Math]::Max($DelaySeconds, 0)
        $fallback = '/create /tn {0} /tr {1} /sc ONLOGON /rl HIGHEST /delay {2} /f' -f `
            $Script:TaskName, $commandLine, $delayText
        $result = Invoke-SchTasks $fallback
        if (-not (Get-TaskInfo).Exists) {
            [void] $errors.Add('命令行: ' + (($result.Error + ' ' + $result.Text).Trim()))
        }
    }

    $task = Get-TaskInfo
    if (-not $task.Exists) {
        $detail = ($errors -join ' | ').Trim()
        throw "创建计划任务失败（已完成删除启动项）。$detail"
    }

    Write-Note "已创建计划任务：$($Script:TaskName)"
    Write-Log "create task: $($Script:TaskName)"

    if ($task.RunLevel -ne 'HighestAvailable') {
        Write-Note "注意：任务的运行级别是 $($task.RunLevel)，可能仍会弹 UAC。" 'Yellow'
        Write-Log "warn: task run level = $($task.RunLevel)"
    }

    if ($StartNow) {
        $null = Invoke-SchTasks ("/run /tn {0}" -f $Script:TaskName)
        Write-Note '已立即启动一次（不应出现 UAC 弹窗）'
        Write-Log 'run task once'
    }
}

# ================================================================ 操作流程 ====

function Invoke-ApplyFix {
    Write-Section '准备修复'
    Write-Note '将执行以下操作：'
    Write-Note '  1. 备份并删除注册表 Run 键启动项（2 处）'
    Write-Note '  2. 创建计划任务，登录后以最高权限静默启动'
    Write-Note "  3. 延迟 $DelaySeconds 秒启动，避免和桌面加载抢资源"
    Write-Host ''

    if (-not $DryRun) {
        $answer = Read-Host '  确认执行？[Y/n]'
        if ($answer -and $answer -notmatch '^(y|yes|是|1)$') {
            Write-Note '已取消。' 'Yellow'
            return
        }
    }

    Write-Host ''
    Write-Note '[1/3] 备份启动项' 'White'
    $null = Save-RunBackup

    Write-Note '[2/3] 删除 Run 键启动项' 'White'
    $removed = Remove-RunEntries
    if ($removed -eq 0) { Write-Note '没有需要删除的启动项。' }

    Write-Note '[3/3] 创建计划任务' 'White'
    Register-AppTask

    Write-Host ''
    if ($DryRun) {
        Write-Note '预览结束，未做任何修改。' 'Cyan'
        return
    }

    $task = Get-TaskInfo
    $runs = @(Get-RunEntries)
    if ($task.Exists -and $task.RunLevel -eq 'HighestAvailable' -and $runs.Count -eq 0) {
        Write-Host '  修复成功！' -ForegroundColor Green
        Write-Note '下次登录时 ASUS_InfoHub 会以管理员权限静默启动，不再弹 UAC。' 'Green'
        Write-Note '想现在验证：选择菜单 [4]，或注销后重新登录观察。' 'DarkGray'
    }
    else {
        Write-Host '  修复未完全成功，请查看上面的提示。' -ForegroundColor Yellow
    }
}

function Invoke-DisableAutostart {
    Write-Section '取消开机自启'
    Write-Note '将删除 Run 键启动项和计划任务；备份保留，可随时还原。'
    Write-Note '副作用：水冷头的 LCD 会停在上次显示的内容，实时数据不再刷新。' 'Yellow'
    Write-Host ''

    if (-not $DryRun) {
        $answer = Read-Host '  确认执行？[y/N]'
        if (-not $answer -or $answer -notmatch '^(y|yes|是|1)$') {
            Write-Note '已取消。' 'Yellow'
            return
        }
    }

    Write-Host ''
    Write-Note '[1/2] 备份并删除启动项' 'White'
    $null = Save-RunBackup
    $null = Remove-RunEntries

    Write-Note '[2/2] 删除计划任务' 'White'
    $null = Remove-AppTask

    Write-Host ''
    if ($DryRun) { Write-Note '预览结束，未做任何修改。' 'Cyan'; return }
    Write-Host '  完成：ASUS_InfoHub 不再开机自启。' -ForegroundColor Green
}

function Invoke-RevertOriginal {
    Write-Section '还原为华硕原始配置'
    Write-Note '将删除计划任务，并把备份的 Run 键启动项写回去。'
    Write-Note '还原后开机时会重新出现 UAC 弹窗。' 'Yellow'
    Write-Host ''

    if (-not $DryRun) {
        $answer = Read-Host '  确认执行？[y/N]'
        if (-not $answer -or $answer -notmatch '^(y|yes|是|1)$') {
            Write-Note '已取消。' 'Yellow'
            return
        }
    }

    Write-Host ''
    Write-Note '[1/2] 删除计划任务' 'White'
    $null = Remove-AppTask

    Write-Note '[2/2] 还原启动项' 'White'
    $restored = Restore-RunEntries
    if ($restored -eq 0) { Write-Note '备份为空，未写回任何启动项。' 'Yellow' }

    Write-Host ''
    if ($DryRun) { Write-Note '预览结束，未做任何修改。' 'Cyan'; return }
    Write-Host '  完成：已还原华硕原始配置。' -ForegroundColor Green
}

function Invoke-TestLaunch {
    Write-Section '立即测试启动'
    $task = Get-TaskInfo
    if (-not $task.Exists) {
        Write-Note '还没有创建计划任务，请先执行 [1]。' 'Yellow'
        return
    }
    if ($DryRun) {
        Write-Note "[预览] 将执行：schtasks /run /tn $($Script:TaskName)"
        return
    }

    $before = @(Get-Process -Name 'ASUS_InfoHub' -ErrorAction SilentlyContinue).Count
    $null = Invoke-SchTasks ("/run /tn {0}" -f $Script:TaskName)
    Write-Note '已通过计划任务启动，正在等待进程出现……'
    Start-Sleep -Seconds 4

    $after = @(Get-Process -Name 'ASUS_InfoHub' -ErrorAction SilentlyContinue)
    if ($after.Count -gt $before) {
        Write-Host '  启动成功，且没有出现 UAC 弹窗。' -ForegroundColor Green
        Write-Note ("PID: " + (($after | ForEach-Object { $_.Id }) -join ', ')) 'DarkGray'
    }
    elseif ($after.Count -gt 0) {
        Write-Host '  ASUS_InfoHub 已经在运行（可能是刚才启动的）。' -ForegroundColor Green
        Write-Note '若刚才没有弹出 UAC，说明修复有效。' 'DarkGray'
    }
    else {
        Write-Host '  进程没有出现，请检查任务是否创建成功，或手动运行程序确认。' -ForegroundColor Yellow
    }
}

# ================================================================ 主界面 ====

function Show-Menu {
    Write-Host ''
    Write-Bar '-'
    Write-Host '  请选择操作：' -ForegroundColor White
    Write-Host ''
    Write-Host '    [1]  修复：保留开机自启，改为静默提权（推荐）' -ForegroundColor Green
    Write-Host '    [2]  取消开机自启（需要时手动打开程序）'
    Write-Host '    [3]  还原为华硕原始配置'
    Write-Host '    [4]  立即测试启动（验证是否还弹 UAC）'
    Write-Host '    [5]  刷新状态'
    Write-Host '    [0]  退出'
    Write-Bar '-'
    Write-Host '  项目：https://github.com/wenbenk/asus-infohub-no-uac' -ForegroundColor DarkGray
}

function Show-Screen {
    $app    = Get-AppInfo
    $runs   = @(Get-RunEntries)
    $task   = Get-TaskInfo
    $backup = Test-Path -LiteralPath $Script:BackupFile
    $state  = Get-OverallState -App $app -RunEntries $runs -Task $task -BackupExists $backup

    Write-Title "ASUS_InfoHub  开机 UAC 修复工具   v$($Script:Version)"
    Show-Environment -App $app -RunEntries $runs -Task $task -State $state
    return [pscustomobject]@{ App = $app; Runs = $runs; Task = $task; State = $state }
}

function Start-Interactive {
    while ($true) {
        Clear-Host
        $null = Show-Screen
        Show-Menu
        $choice = Read-Host '  输入编号'
        if (-not $choice) { return }

        switch ($choice) {
            '1' { Invoke-ApplyFix }
            '2' { Invoke-DisableAutostart }
            '3' { Invoke-RevertOriginal }
            '4' { Invoke-TestLaunch }
            '5' { continue }
            '0' { return }
            default {
                Write-Note "无效的编号：$choice" 'Red'
                Start-Sleep -Milliseconds 900
            }
        }

        if ($choice -in @('1', '2', '3', '4')) {
            Write-Host ''
            $null = Read-Host '  按回车返回菜单'
        }
    }
}

# ================================================================ 入口 ====

if ($Mode -eq 'Interactive' -and -not (Test-IsAdmin) -and -not $DryRun) {
    Write-Host ''
    Write-Host '  需要管理员权限，正在请求提权（只需这一次）……' -ForegroundColor Yellow
    $arguments = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', ('"{0}"' -f $PSCommandPath),
        '-Mode', 'Interactive',
        '-DelaySeconds', $DelaySeconds
    )
    if ($StartNow) { $arguments += '-StartNow' }
    try {
        $child = Start-Process -FilePath 'powershell.exe' -ArgumentList $arguments -Verb RunAs -Wait -PassThru
        exit $child.ExitCode
    }
    catch {
        Write-Host ''
        Write-Host '  提权被拒绝或失败，无法继续。' -ForegroundColor Red
        Write-Host '  请右键 Fix-ASUS-InfoHub-UAC.cmd，选择“以管理员身份运行”。' -ForegroundColor Yellow
        Write-Host ''
        if (-not $NoPause) { $null = Read-Host '  按回车退出' }
        exit 1
    }
}

try {
    switch ($Mode) {
        'Interactive' {
            Start-Interactive
        }
        'Status' {
            $null = Show-Screen
        }
        'Task' {
            $null = Show-Screen
            Invoke-ApplyFix
        }
        'Disable' {
            $null = Show-Screen
            Invoke-DisableAutostart
        }
        'Revert' {
            $null = Show-Screen
            Invoke-RevertOriginal
        }
        'Test' {
            Invoke-TestLaunch
        }
    }
}
catch {
    Write-Host ''
    Write-Host "  出错：$($_.Exception.Message)" -ForegroundColor Red
    Write-Log "ERROR: $($_.Exception.Message)"
    if (-not $NoPause) { $null = Read-Host '  按回车退出' }
    exit 1
}

if ($Mode -ne 'Interactive' -and -not $NoPause) {
    Write-Host ''
    $null = Read-Host '  按回车退出'
}
