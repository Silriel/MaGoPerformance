[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('Apply', 'Restore', 'Plan')]
    [string]$Operation,

    [Parameter(Mandatory = $true)]
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$')]
    [string]$OperationId,

    [Parameter(Mandatory = $true)]
    [ValidatePattern('^S-[0-9]+(?:-[0-9]+)+$')]
    [string]$UserSid,

    [string[]]$Categories = @('Recommended')
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:StartedAt = [DateTime]::UtcNow
$script:Actions = New-Object System.Collections.ArrayList
$script:JournalPath = $null
$script:BackupPath = $null
$script:DataRoot = Join-Path $env:ProgramData 'MaGoPerformance'
$script:BackupRoot = Join-Path $script:DataRoot 'Backups'
$script:OperationsRoot = Join-Path $script:DataRoot 'Operations'
$script:OperationLogPath = $null
$allowedCategories = @('Recommended', 'Maximum', 'VisualGaming', 'Experimental', 'Maintenance')
$normalizedCategories = New-Object System.Collections.ArrayList
foreach ($categoryArgument in @($Categories)) {
    foreach ($categoryToken in @([string]$categoryArgument -split ',')) {
        $category = $categoryToken.Trim()
        if (-not ($allowedCategories -ccontains $category)) {
            throw "Categoria invalida: '$category'. Valores aceitos: $($allowedCategories -join ', ')."
        }
        if (-not ($normalizedCategories -ccontains $category)) { [void]$normalizedCategories.Add($category) }
    }
}
$script:SelectedCategories = @($normalizedCategories)

function Test-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Write-JsonAtomic {
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)]$Value)
    $temporaryPath = "$Path.tmp"
    $json = $Value | ConvertTo-Json -Depth 16
    [IO.File]::WriteAllText($temporaryPath, $json, (New-Object Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $temporaryPath -Destination $Path -Force
}

function Write-ManifestWithHash {
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)]$Value)
    $payloadJson = $Value | ConvertTo-Json -Depth 16 -Compress
    $sha256 = [Security.Cryptography.SHA256]::Create()
    try {
        $hashBytes = $sha256.ComputeHash([Text.Encoding]::UTF8.GetBytes($payloadJson))
    }
    finally { $sha256.Dispose() }
    $hash = ([BitConverter]::ToString($hashBytes)).Replace('-', '').ToLowerInvariant()
    $envelope = [pscustomobject][ordered]@{
        EnvelopeVersion = 1
        PayloadSha256 = $hash
        PayloadJson = $payloadJson
    }
    Write-JsonAtomic -Path $Path -Value $envelope
}

function Read-ManifestVerified {
    param([Parameter(Mandatory = $true)][string]$Path)
    $envelope = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    if ([int]$envelope.EnvelopeVersion -ne 1 -or -not $envelope.PayloadJson -or -not $envelope.PayloadSha256) {
        throw 'Envelope de manifesto invalido.'
    }
    $sha256 = [Security.Cryptography.SHA256]::Create()
    try {
        $hashBytes = $sha256.ComputeHash([Text.Encoding]::UTF8.GetBytes([string]$envelope.PayloadJson))
    }
    finally { $sha256.Dispose() }
    $actual = ([BitConverter]::ToString($hashBytes)).Replace('-', '').ToLowerInvariant()
    if (-not $actual.Equals([string]$envelope.PayloadSha256, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'O hash do manifesto nao confere.'
    }
    return ([string]$envelope.PayloadJson | ConvertFrom-Json -ErrorAction Stop)
}

function Initialize-DataDirectories {
    foreach ($path in @($script:DataRoot, $script:BackupRoot, $script:OperationsRoot)) {
        New-Item -ItemType Directory -Path $path -Force | Out-Null
        $security = New-Object Security.AccessControl.DirectorySecurity
        $security.SetAccessRuleProtection($true, $false)
        $inheritance = [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
        $propagation = [Security.AccessControl.PropagationFlags]::None
        $allow = [Security.AccessControl.AccessControlType]::Allow
        $systemSid = New-Object Security.Principal.SecurityIdentifier('S-1-5-18')
        $administratorsSid = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')
        $usersSid = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-545')
        $security.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($systemSid, [Security.AccessControl.FileSystemRights]::FullControl, $inheritance, $propagation, $allow)))
        $security.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($administratorsSid, [Security.AccessControl.FileSystemRights]::FullControl, $inheritance, $propagation, $allow)))
        $security.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($usersSid, [Security.AccessControl.FileSystemRights]'ReadAndExecute, Synchronize', $inheritance, $propagation, $allow)))
        Set-Acl -LiteralPath $path -AclObject $security
    }
    $script:OperationLogPath = Join-Path $script:OperationsRoot "$OperationId.log"
    [IO.File]::WriteAllText($script:OperationLogPath, '', (New-Object Text.UTF8Encoding($false)))
}

function Add-Action {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][ValidateSet('Succeeded', 'Failed', 'Warning', 'Skipped')][string]$Status,
        [string]$Message = ''
    )
    $entry = [ordered]@{
        Timestamp = [DateTime]::UtcNow.ToString('o')
        Name      = $Name
        Status    = $Status
        Message   = $Message
    }
    [void]$script:Actions.Add([pscustomobject]$entry)
    if ($script:OperationLogPath) {
        $operationLine = ([pscustomobject]$entry | ConvertTo-Json -Compress -Depth 6) + [Environment]::NewLine
        [IO.File]::AppendAllText($script:OperationLogPath, $operationLine, (New-Object Text.UTF8Encoding($false)))
    }
    if ($script:JournalPath) {
        $line = ([pscustomobject]$entry | ConvertTo-Json -Compress -Depth 6) + [Environment]::NewLine
        [IO.File]::AppendAllText($script:JournalPath, $line, (New-Object Text.UTF8Encoding($false)))
    }
}

function Invoke-NativeCommand {
    param([Parameter(Mandatory = $true)][string]$FilePath, [string[]]$ArgumentList = @())
    try {
        $output = & $FilePath @ArgumentList 2>&1 | Out-String
        return [pscustomobject]@{ ExitCode = [int]$LASTEXITCODE; Output = $output.Trim() }
    }
    catch {
        return [pscustomobject]@{ ExitCode = -1; Output = $_.Exception.Message }
    }
}

function Get-RegistryDefinitions {
    param([string[]]$Selected)

    $hklm = 'Registry::HKEY_LOCAL_MACHINE'
    $hku = "Registry::HKEY_USERS\$UserSid"
    $items = @(
        [pscustomobject]@{ Category='Recommended'; Key="$hklm\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management"; Name='ClearPageFileAtShutdown'; Kind='DWord'; Value=0; Id='Memory.ClearPageFileAtShutdown' },
        [pscustomobject]@{ Category='Recommended'; Key="$hklm\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management"; Name='DisablePagingExecutive'; Kind='DWord'; Value=0; Id='Memory.DisablePagingExecutive' },
        [pscustomobject]@{ Category='Recommended'; Key="$hklm\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management"; Name='LargeSystemCache'; Kind='DWord'; Value=0; Id='Memory.LargeSystemCache' },
        [pscustomobject]@{ Category='Recommended'; Key="$hklm\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management"; Name='FeatureSettingsOverride'; Kind='DWord'; Value=0; Id='Memory.FeatureSettingsOverride' },
        [pscustomobject]@{ Category='Recommended'; Key="$hklm\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management"; Name='FeatureSettingsOverrideMask'; Kind='DWord'; Value=3; Id='Memory.FeatureSettingsOverrideMask' },
        [pscustomobject]@{ Category='Recommended'; Key="$hklm\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management\PrefetchParameters"; Name='EnablePrefetcher'; Kind='DWord'; Value=3; Id='Memory.EnablePrefetcher' },
        [pscustomobject]@{ Category='Experimental'; Key="$hklm\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management\PrefetchParameters"; Name='EnableBootTrace'; Kind='DWord'; Value=0; Id='Memory.EnableBootTrace' },
        [pscustomobject]@{ Category='Recommended'; Key="$hku\Software\Policies\Microsoft\Windows\Explorer"; Name='DisableSearchBoxSuggestions'; Kind='DWord'; Value=1; Id='Search.DisableSuggestions' },
        [pscustomobject]@{ Category='Experimental'; Key="$hklm\SYSTEM\CurrentControlSet\Services\Ndu"; Name='Start'; Kind='DWord'; Value=2; Id='Ndu.Start' },
        [pscustomobject]@{ Category='VisualGaming'; Key="$hklm\SOFTWARE\Policies\Microsoft\Windows\GameDVR"; Name='AllowGameDVR'; Kind='DWord'; Value=0; Id='GameDVR.Policy' },
        [pscustomobject]@{ Category='Recommended'; Key="$hku\Software\Microsoft\Windows\CurrentVersion\Explorer\Serialize"; Name='StartupDelayInMSec'; Kind='DWord'; Value=0; Id='Explorer.StartupDelay' },
        [pscustomobject]@{ Category='Experimental'; Key="$hklm\SOFTWARE\Policies\Microsoft\Windows\AppPrivacy"; Name='LetAppsRunInBackground'; Kind='DWord'; Value=2; Id='Apps.BackgroundPolicy' },
        [pscustomobject]@{ Category='VisualGaming'; Key="$hku\Software\Microsoft\Windows\CurrentVersion\GameDVR"; Name='AppCaptureEnabled'; Kind='DWord'; Value=0; Id='GameDVR.Capture' },
        [pscustomobject]@{ Category='VisualGaming'; Key="$hku\System\GameConfigStore"; Name='GameDVR_Enabled'; Kind='DWord'; Value=0; Id='GameDVR.Enabled' },
        [pscustomobject]@{ Category='Recommended'; Key="$hku\Software\Microsoft\GameBar"; Name='AllowAutoGameMode'; Kind='DWord'; Value=1; Id='GameMode.AllowAuto' },
        [pscustomobject]@{ Category='Recommended'; Key="$hku\Software\Microsoft\GameBar"; Name='AutoGameModeEnabled'; Kind='DWord'; Value=1; Id='GameMode.AutoEnabled' },
        [pscustomobject]@{ Category='Recommended'; Key="$hklm\SYSTEM\CurrentControlSet\Control\FileSystem"; Name='NtfsDisableDeleteNotification'; Kind='DWord'; Value=0; Id='Storage.TrimNtfs' },
        [pscustomobject]@{ Category='Recommended'; Key="$hklm\SYSTEM\CurrentControlSet\Control\FileSystem"; Name='RefsDisableDeleteNotification'; Kind='DWord'; Value=0; Id='Storage.TrimRefs' },

        [pscustomobject]@{ Category='Maximum'; Key="$hklm\SYSTEM\CurrentControlSet\Control\PriorityControl"; Name='Win32PrioritySeparation'; Kind='DWord'; Value=38; Id='Cpu.PrioritySeparation' },
        [pscustomobject]@{ Category='Maximum'; Key="$hklm\SYSTEM\CurrentControlSet\Control\Power\PowerThrottling"; Name='PowerThrottlingOff'; Kind='DWord'; Value=1; Id='Power.ThrottlingOff' },
        [pscustomobject]@{ Category='Maximum'; Key="$hklm\SYSTEM\CurrentControlSet\Control\Power\PowerSettings\54533251-82be-4824-96c1-47b60b740d00\be337238-0d82-4146-a960-4f3749d470c7"; Name='Attributes'; Kind='DWord'; Value=2; Id='Power.ShowBoostMode' },

        [pscustomobject]@{ Category='VisualGaming'; Key="$hku\Control Panel\Desktop"; Name='MenuShowDelay'; Kind='String'; Value='0'; Id='Visual.MenuDelay' },
        [pscustomobject]@{ Category='VisualGaming'; Key="$hku\Control Panel\Desktop"; Name='DragFullWindows'; Kind='String'; Value='0'; Id='Visual.DragFullWindows' },
        [pscustomobject]@{ Category='VisualGaming'; Key="$hku\Control Panel\Desktop\WindowMetrics"; Name='MinAnimate'; Kind='String'; Value='0'; Id='Visual.MinAnimate' },
        [pscustomobject]@{ Category='VisualGaming'; Key="$hku\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced"; Name='TaskbarAnimations'; Kind='DWord'; Value=0; Id='Visual.TaskbarAnimations' },
        [pscustomobject]@{ Category='VisualGaming'; Key="$hku\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced"; Name='ListviewAlphaSelect'; Kind='DWord'; Value=0; Id='Visual.ListviewAlphaSelect' },
        [pscustomobject]@{ Category='VisualGaming'; Key="$hku\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced"; Name='ListviewShadow'; Kind='DWord'; Value=0; Id='Visual.ListviewShadow' },
        [pscustomobject]@{ Category='VisualGaming'; Key="$hku\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced"; Name='DisablePreviewDesktop'; Kind='DWord'; Value=1; Id='Visual.DisablePreviewDesktop' },
        [pscustomobject]@{ Category='VisualGaming'; Key="$hku\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced"; Name='EnableAeroPeek'; Kind='DWord'; Value=0; Id='Visual.AeroPeek' },
        [pscustomobject]@{ Category='VisualGaming'; Key="$hku\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects"; Name='VisualFXSetting'; Kind='DWord'; Value=2; Id='Visual.FxSetting' },
        [pscustomobject]@{ Category='VisualGaming'; Key="$hku\Control Panel\Mouse"; Name='MouseThreshold1'; Kind='String'; Value='0'; Id='Input.MouseThreshold1' },
        [pscustomobject]@{ Category='VisualGaming'; Key="$hku\Control Panel\Mouse"; Name='MouseThreshold2'; Kind='String'; Value='0'; Id='Input.MouseThreshold2' },
        [pscustomobject]@{ Category='VisualGaming'; Key="$hku\Control Panel\Mouse"; Name='MouseSpeed'; Kind='String'; Value='1'; Id='Input.MouseSpeed' },
        [pscustomobject]@{ Category='VisualGaming'; Key="$hku\Control Panel\Accessibility\MouseKeys"; Name='Flags'; Kind='String'; Value='0'; Id='Accessibility.MouseKeys' },
        [pscustomobject]@{ Category='VisualGaming'; Key="$hku\Control Panel\Accessibility\Keyboard Response"; Name='Flags'; Kind='String'; Value='0'; Id='Accessibility.KeyboardResponse' },
        [pscustomobject]@{ Category='VisualGaming'; Key="$hklm\SYSTEM\CurrentControlSet\Control\GraphicsDrivers"; Name='HwSchMode'; Kind='DWord'; Value=2; Id='Gpu.HardwareScheduling' },
        [pscustomobject]@{ Category='VisualGaming'; Key="$hklm\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile\Tasks\Games"; Name='GPU Priority'; Kind='DWord'; Value=8; Id='Games.GpuPriority' },
        [pscustomobject]@{ Category='VisualGaming'; Key="$hklm\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile\Tasks\Games"; Name='Priority'; Kind='DWord'; Value=6; Id='Games.Priority' },
        [pscustomobject]@{ Category='VisualGaming'; Key="$hklm\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile\Tasks\Games"; Name='Scheduling Category'; Kind='String'; Value='High'; Id='Games.SchedulingCategory' },
        [pscustomobject]@{ Category='VisualGaming'; Key="$hklm\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile\Tasks\Games"; Name='SFIO Priority'; Kind='String'; Value='High'; Id='Games.SfioPriority' },

        [pscustomobject]@{ Category='Experimental'; Key="$hklm\SYSTEM\CurrentControlSet\Control"; Name='SvcHostSplitThresholdInKB'; Kind='DWord'; Value=-1; Id='Experimental.SvcHostSplitThreshold' },
        [pscustomobject]@{ Category='Experimental'; Key="$hklm\SOFTWARE\Microsoft\Windows\Dwm"; Name='OverlayTestMode'; Kind='DWord'; Value=5; Id='Experimental.OverlayTestMode' },
        [pscustomobject]@{ Category='Experimental'; Key="$hklm\SYSTEM\CurrentControlSet\Control\GraphicsDrivers"; Name='DisableMultiplaneOverlay'; Kind='DWord'; Value=1; Id='Experimental.DisableMpo' },
        [pscustomobject]@{ Category='Experimental'; Key="$hklm\SYSTEM\CurrentControlSet\Control\Session Manager\Environment"; Name='GPU_SCHEDULER_MODE'; Kind='String'; Value='47'; Id='Experimental.GpuSchedulerVariable' }
    )
    return @($items | Where-Object { $Selected -contains $_.Category })
}

function Get-PowerSettings {
    $processor = '54533251-82be-4824-96c1-47b60b740d00'
    return @(
        [pscustomobject]@{ Id='Cpu.Minimum'; Subgroup=$processor; Setting='PROCTHROTTLEMIN'; AC=100; DC=100; Optional=$false },
        [pscustomobject]@{ Id='Cpu.Maximum'; Subgroup=$processor; Setting='PROCTHROTTLEMAX'; AC=100; DC=100; Optional=$false },
        [pscustomobject]@{ Id='Cpu.BoostMode'; Subgroup=$processor; Setting='PERFBOOSTMODE'; AC=2; DC=2; Optional=$false },
        [pscustomobject]@{ Id='Cpu.BoostPolicy'; Subgroup=$processor; Setting='PERFBOOSTPOL'; AC=100; DC=100; Optional=$true },
        [pscustomobject]@{ Id='Cpu.Epp'; Subgroup=$processor; Setting='PERFEPP'; AC=0; DC=0; Optional=$true },
        [pscustomobject]@{ Id='Cpu.Autonomous'; Subgroup=$processor; Setting='PERFAUTONOMOUS'; AC=1; DC=1; Optional=$true },
        [pscustomobject]@{ Id='Cpu.CoreParkingMin.Class0'; Subgroup=$processor; Setting='CPMINCORES'; AC=100; DC=100; Optional=$false },
        [pscustomobject]@{ Id='Cpu.CoreParkingMax.Class0'; Subgroup=$processor; Setting='CPMAXCORES'; AC=100; DC=100; Optional=$false },
        [pscustomobject]@{ Id='Cpu.CoreParkingMin.Class1'; Subgroup=$processor; Setting='CPMINCORES1'; AC=100; DC=100; Optional=$true },
        [pscustomobject]@{ Id='Cpu.CoreParkingMax.Class1'; Subgroup=$processor; Setting='CPMAXCORES1'; AC=100; DC=100; Optional=$true },
        [pscustomobject]@{ Id='Cpu.IncreasePolicy'; Subgroup=$processor; Setting='PERFINCPOL'; AC=2; DC=2; Optional=$true },
        [pscustomobject]@{ Id='Cpu.DecreasePolicy'; Subgroup=$processor; Setting='PERFDECPOL'; AC=1; DC=1; Optional=$true },
        [pscustomobject]@{ Id='Cpu.IncreaseTime'; Subgroup=$processor; Setting='PERFINCTIME'; AC=0; DC=0; Optional=$true },
        [pscustomobject]@{ Id='Cpu.IncreaseThreshold'; Subgroup=$processor; Setting='PERFINCTHRESHOLD'; AC=2; DC=2; Optional=$true },
        [pscustomobject]@{ Id='Cpu.DecreaseThreshold'; Subgroup=$processor; Setting='PERFDECTHRESHOLD'; AC=1; DC=1; Optional=$true },
        [pscustomobject]@{ Id='Cpu.LatencyUnpark'; Subgroup=$processor; Setting='LATENCYHINTUNPARK'; AC=100; DC=100; Optional=$true },
        [pscustomobject]@{ Id='Cpu.LatencyPerformance'; Subgroup=$processor; Setting='LATENCYHINTPERF'; AC=100; DC=100; Optional=$true },
        [pscustomobject]@{ Id='Cpu.LatencyEpp'; Subgroup=$processor; Setting='LATENCYHINTEPP'; AC=0; DC=0; Optional=$true },
        [pscustomobject]@{ Id='Cpu.CoolingPolicy'; Subgroup=$processor; Setting='SYSCOOLPOL'; AC=1; DC=1; Optional=$false },
        [pscustomobject]@{ Id='Usb.SelectiveSuspend'; Subgroup='2a737441-1930-4402-8d77-b2bebba308a3'; Setting='48e6b7a6-50f5-4782-a5d4-53bb8f07e226'; AC=0; DC=0; Optional=$false },
        [pscustomobject]@{ Id='PciExpress.Aspm'; Subgroup='SUB_PCIEXPRESS'; Setting='ASPM'; AC=0; DC=0; Optional=$false },
        [pscustomobject]@{ Id='Disk.Idle'; Subgroup='SUB_DISK'; Setting='DISKIDLE'; AC=0; DC=0; Optional=$false },
        [pscustomobject]@{ Id='Disk.AhciLinkPower'; Subgroup='SUB_DISK'; Setting='0b2d69d7-a2a1-449c-9680-f91c70521c60'; AC=0; DC=0; Optional=$true },
        [pscustomobject]@{ Id='Nvme.PrimaryIdleTimeout'; Subgroup='SUB_DISK'; Setting='fc95af4d-40e7-4b6d-835a-56d131dbc80e'; AC=0; DC=0; Optional=$true },
        [pscustomobject]@{ Id='Nvme.SecondaryIdleTimeout'; Subgroup='SUB_DISK'; Setting='dbc9e238-6de9-49e3-92cd-8c2b4946b472'; AC=0; DC=0; Optional=$true },
        [pscustomobject]@{ Id='Nvme.Nopme'; Subgroup='SUB_DISK'; Setting='51dea550-bb38-4bc4-991b-eacf37be5ec8'; AC=100; DC=100; Optional=$true }
    )
}

function Get-RegistrySnapshot {
    param([Parameter(Mandatory = $true)]$Definition)
    $keyExists = Test-Path -LiteralPath $Definition.Key
    $valueExists = $false
    $kind = $null
    $data = $null
    if ($keyExists) {
        $key = Get-Item -LiteralPath $Definition.Key
        $valueExists = @($key.GetValueNames()) -contains $Definition.Name
        if ($valueExists) {
            $kind = $key.GetValueKind($Definition.Name).ToString()
            $data = $key.GetValue($Definition.Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        }
    }
    return [pscustomobject]@{
        Id          = $Definition.Id
        Category    = $Definition.Category
        Key         = $Definition.Key
        Name        = $Definition.Name
        KeyExisted  = [bool]$keyExists
        ValueExisted= [bool]$valueExists
        Kind        = $kind
        Value       = $data
    }
}

function Convert-RegistryValue {
    param([string]$Kind, $Value)
    switch ($Kind) {
        'DWord'       { return [int]$Value }
        'QWord'       { return [long]$Value }
        'Binary'      { return [byte[]]@($Value) }
        'MultiString' { return [string[]]@($Value) }
        default       { return $Value }
    }
}

function Set-RegistryValueExact {
    param([string]$Key, [string]$Name, [string]$Kind, $Value)
    if (-not (Test-Path -LiteralPath $Key)) {
        [void](New-Item -Path $Key -Force)
    }
    $converted = Convert-RegistryValue -Kind $Kind -Value $Value
    [void](New-ItemProperty -LiteralPath $Key -Name $Name -PropertyType $Kind -Value $converted -Force)
}

function Test-RegistryValueExact {
    param([string]$Key, [string]$Name, [string]$Kind, $Value)
    if (-not (Test-Path -LiteralPath $Key)) { return $false }
    $item = Get-Item -LiteralPath $Key
    if (-not (@($item.GetValueNames()) -contains $Name)) { return $false }
    if ($item.GetValueKind($Name).ToString() -ne $Kind) { return $false }
    $actual = $item.GetValue($Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    return (($actual | ConvertTo-Json -Compress) -eq ((Convert-RegistryValue -Kind $Kind -Value $Value) | ConvertTo-Json -Compress))
}

function Get-ActivePowerSchemeGuid {
    $result = Invoke-NativeCommand -FilePath 'powercfg.exe' -ArgumentList @('/getactivescheme')
    if ($result.ExitCode -ne 0 -or $result.Output -notmatch '(?i)([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})') {
        throw "Nao foi possivel identificar o plano de energia ativo: $($result.Output)"
    }
    return $Matches[1].ToLowerInvariant()
}

function Get-MMAgentSnapshot {
    $command = Get-Command Get-MMAgent -ErrorAction SilentlyContinue
    if (-not $command) { return [pscustomobject]@{ Supported=$false } }
    $state = Get-MMAgent
    return [pscustomobject]@{
        Supported                       = $true
        ApplicationLaunchPrefetching    = [bool]$state.ApplicationLaunchPrefetching
        ApplicationPreLaunch            = [bool]$state.ApplicationPreLaunch
        MemoryCompression                = [bool]$state.MemoryCompression
        OperationAPI                     = [bool]$state.OperationAPI
        PageCombining                    = [bool]$state.PageCombining
    }
}

function Get-PagefileSnapshot {
    $system = Get-CimInstance -ClassName Win32_ComputerSystem
    $settings = @(
        Get-CimInstance -ClassName Win32_PageFileSetting -ErrorAction Stop |
            ForEach-Object {
                [pscustomobject]@{
                    Name = [string]$_.Name
                    InitialSize = [uint32]$_.InitialSize
                    MaximumSize = [uint32]$_.MaximumSize
                }
            }
    )
    return [pscustomobject]@{
        AutomaticManagedPagefile = [bool]$system.AutomaticManagedPagefile
        Settings = $settings
    }
}

function Get-DynamicTargets {
    param([string[]]$Selected)
    $registry = New-Object System.Collections.ArrayList
    $adapterProperties = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList

    if ($Selected -contains 'Experimental') {
        $displayClass = 'Registry::HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
        if (Test-Path -LiteralPath $displayClass) {
            foreach ($child in @(Get-ChildItem -LiteralPath $displayClass -ErrorAction SilentlyContinue)) {
                $descriptionProperty = Get-ItemProperty -LiteralPath $child.PSPath -Name DriverDesc -ErrorAction SilentlyContinue
                $description = $null
                if ($descriptionProperty -and $descriptionProperty.PSObject.Properties['DriverDesc']) {
                    $description = [string]$descriptionProperty.DriverDesc
                }
                if ($description -match 'NVIDIA') {
                    [void]$registry.Add([pscustomobject]@{ Category='Experimental'; Key=$child.PSPath; Name='RMHdcpKeyGlobZero'; Kind='DWord'; Value=1; Id="Experimental.NvidiaHdcp.$($child.PSChildName)" })
                }
            }
        }

        $getAdapter = Get-Command Get-NetAdapter -ErrorAction SilentlyContinue
        if ($getAdapter) {
            foreach ($adapter in @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' })) {
                $guid = '{' + $adapter.InterfaceGuid.ToString() + '}'
                $tcpKey = "Registry::HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\$guid"
                if (Test-Path -LiteralPath $tcpKey) {
                    [void]$registry.Add([pscustomobject]@{ Category='Experimental'; Key=$tcpKey; Name='TcpAckFrequency'; Kind='DWord'; Value=1; Id="Experimental.TcpAck.$($adapter.InterfaceGuid)" })
                    [void]$registry.Add([pscustomobject]@{ Category='Experimental'; Key=$tcpKey; Name='TCPNoDelay'; Kind='DWord'; Value=1; Id="Experimental.TcpNoDelay.$($adapter.InterfaceGuid)" })
                }
                $properties = @(Get-NetAdapterAdvancedProperty -Name $adapter.Name -AllProperties -ErrorAction SilentlyContinue)
                foreach ($keyword in @('TxAbsIntDelay','TxIntDelay','RxAbsIntDelay','RxIntDelay','PowerSavingMode')) {
                    $property = $properties | Where-Object { $_.RegistryKeyword -eq $keyword } | Select-Object -First 1
                    if ($property) {
                        [void]$adapterProperties.Add([pscustomobject]@{
                            Id            = "Experimental.Nic.$($adapter.InterfaceGuid).$keyword"
                            AdapterName   = $adapter.Name
                            InterfaceGuid = $adapter.InterfaceGuid.ToString()
                            Keyword       = $keyword
                            RegistryValue = @($property.RegistryValue)
                            DisplayValue  = $property.DisplayValue
                        })
                    }
                }
            }
        }
        else {
            [void]$warnings.Add('NetAdapter cmdlets nao estao disponiveis neste Windows.')
        }
    }
    return [pscustomobject]@{ Registry=@($registry); AdapterProperties=@($adapterProperties); Warnings=@($warnings) }
}

function New-BackupManifest {
    param($RegistryDefinitions, $DynamicTargets, [string]$CreatedSchemeGuid)

    $timestamp = Get-Date -Format 'yyyyMMdd-HHmmssfff'
    $folderName = "$timestamp-$OperationId"
    $backupPath = Join-Path $script:BackupRoot $folderName
    New-Item -ItemType Directory -Path $backupPath -Force | Out-Null
    $script:BackupPath = $backupPath
    $script:JournalPath = Join-Path $backupPath 'journal.jsonl'

    $snapshots = New-Object System.Collections.ArrayList
    foreach ($definition in @($RegistryDefinitions)) {
        [void]$snapshots.Add((Get-RegistrySnapshot -Definition $definition))
    }

    $activeScheme = Get-ActivePowerSchemeGuid
    $manifest = [ordered]@{
        SchemaVersion = 1
        Status = 'SnapshotComplete'
        OperationId = $OperationId
        UserSid = $UserSid
        CreatedAt = [DateTime]::UtcNow.ToString('o')
        RestoredAt = $null
        RestoreOperationId = $null
        Categories = @($script:SelectedCategories)
        Registry = @($snapshots)
        MMAgent = Get-MMAgentSnapshot
        Pagefile = Get-PagefileSnapshot
        Power = [ordered]@{
            ActiveSchemeGuid = $activeScheme
            CreatedSchemeGuid = $CreatedSchemeGuid
        }
        AdapterAdvancedProperties = @($DynamicTargets.AdapterProperties)
    }
    Write-ManifestWithHash -Path (Join-Path $backupPath 'manifest.json') -Value ([pscustomobject]$manifest)
    Add-Action -Name 'Backup' -Status 'Succeeded' -Message $backupPath
    return [pscustomobject]$manifest
}

function Save-Manifest {
    param([Parameter(Mandatory = $true)]$Manifest)
    if (-not $script:BackupPath) { throw 'O caminho do backup ainda nao foi definido.' }
    Write-ManifestWithHash -Path (Join-Path $script:BackupPath 'manifest.json') -Value $Manifest
}

function Set-ManifestStatus {
    param([Parameter(Mandatory = $true)]$Manifest, [Parameter(Mandatory = $true)][string]$Status)
    $Manifest.Status = $Status
    Save-Manifest -Manifest $Manifest
}

function Invoke-RegistryApply {
    param($Definitions)
    foreach ($definition in @($Definitions)) {
        try {
            Set-RegistryValueExact -Key $definition.Key -Name $definition.Name -Kind $definition.Kind -Value $definition.Value
            if (-not (Test-RegistryValueExact -Key $definition.Key -Name $definition.Name -Kind $definition.Kind -Value $definition.Value)) {
                throw 'A verificacao apos a escrita nao correspondeu ao valor solicitado.'
            }
            Add-Action -Name $definition.Id -Status 'Succeeded'
        }
        catch {
            Add-Action -Name $definition.Id -Status 'Failed' -Message $_.Exception.Message
        }
    }
}

function Invoke-MMAgentApply {
    if (-not (Get-Command Enable-MMAgent -ErrorAction SilentlyContinue)) {
        Add-Action -Name 'MMAgent' -Status 'Warning' -Message 'Cmdlets MMAgent indisponiveis.'
        return
    }
    foreach ($feature in @('MemoryCompression','PageCombining')) {
        try {
            if ($feature -eq 'MemoryCompression') { Enable-MMAgent -MemoryCompression }
            else { Enable-MMAgent -PageCombining }
            $state = Get-MMAgent
            if (-not [bool]$state.$feature) { throw 'O recurso nao ficou habilitado.' }
            Add-Action -Name "MMAgent.$feature" -Status 'Succeeded'
        }
        catch {
            Add-Action -Name "MMAgent.$feature" -Status 'Warning' -Message $_.Exception.Message
        }
    }
    try {
        $system = Get-CimInstance -ClassName Win32_ComputerSystem
        Set-CimInstance -InputObject $system -Property @{ AutomaticManagedPagefile=$true } | Out-Null
        $verified = Get-CimInstance -ClassName Win32_ComputerSystem
        if (-not [bool]$verified.AutomaticManagedPagefile) { throw 'A verificacao do pagefile automatico falhou.' }
        Add-Action -Name 'Pagefile.AutomaticManaged' -Status 'Succeeded'
    }
    catch {
        Add-Action -Name 'Pagefile.AutomaticManaged' -Status 'Failed' -Message $_.Exception.Message
    }
}

function Invoke-TrimApply {
    $trim = Invoke-NativeCommand -FilePath 'fsutil.exe' -ArgumentList @('behavior','set','DisableDeleteNotify','0')
    if ($trim.ExitCode -eq 0) { Add-Action -Name 'Storage.EnableTrim' -Status 'Succeeded' }
    else { Add-Action -Name 'Storage.EnableTrim' -Status 'Failed' -Message $trim.Output }
}

function Invoke-AdapterApply {
    param($Targets)
    foreach ($target in @($Targets)) {
        try {
            Set-NetAdapterAdvancedProperty -Name $target.AdapterName -RegistryKeyword $target.Keyword -RegistryValue 0 -NoRestart -ErrorAction Stop
            $current = Get-NetAdapterAdvancedProperty -Name $target.AdapterName -RegistryKeyword $target.Keyword -AllProperties -ErrorAction Stop
            if (-not (@($current.RegistryValue) -contains '0') -and -not (@($current.RegistryValue) -contains 0)) {
                throw 'A verificacao da propriedade do adaptador falhou.'
            }
            Add-Action -Name $target.Id -Status 'Succeeded'
        }
        catch {
            Add-Action -Name $target.Id -Status 'Warning' -Message $_.Exception.Message
        }
    }
}

function Invoke-PowerApply {
    param([string]$SchemeGuid, [Parameter(Mandatory = $true)]$Manifest)
    $duplicate = Invoke-NativeCommand -FilePath 'powercfg.exe' -ArgumentList @('/duplicatescheme',[string]$Manifest.Power.ActiveSchemeGuid,$SchemeGuid)
    if ($duplicate.ExitCode -ne 0) {
        Add-Action -Name 'Power.CreateScheme' -Status 'Failed' -Message $duplicate.Output
        return
    }
    $Manifest.Power.CreatedSchemeGuid = $SchemeGuid
    Save-Manifest -Manifest $Manifest
    Add-Action -Name 'Power.CreateScheme' -Status 'Succeeded' -Message $SchemeGuid
    $name = "MaGo Performance $OperationId"
    $rename = Invoke-NativeCommand -FilePath 'powercfg.exe' -ArgumentList @('/changename',$SchemeGuid,$name)
    if ($rename.ExitCode -ne 0) { Add-Action -Name 'Power.RenameScheme' -Status 'Warning' -Message $rename.Output }
    else { Add-Action -Name 'Power.RenameScheme' -Status 'Succeeded' }

    foreach ($setting in @(Get-PowerSettings)) {
        $result = Invoke-NativeCommand -FilePath 'powercfg.exe' -ArgumentList @('/setacvalueindex',$SchemeGuid,$setting.Subgroup,$setting.Setting,[string]$setting.AC)
        $actionName = "Power.$($setting.Id).AC"
        if ($result.ExitCode -eq 0) { Add-Action -Name $actionName -Status 'Succeeded' }
        elseif ([bool]$setting.Optional) { Add-Action -Name $actionName -Status 'Warning' -Message $result.Output }
        else { Add-Action -Name $actionName -Status 'Failed' -Message $result.Output }
    }
    $activate = Invoke-NativeCommand -FilePath 'powercfg.exe' -ArgumentList @('/setactive',$SchemeGuid)
    if ($activate.ExitCode -ne 0) { Add-Action -Name 'Power.ActivateScheme' -Status 'Failed' -Message $activate.Output; return }
    try {
        if ((Get-ActivePowerSchemeGuid) -ne $SchemeGuid.ToLowerInvariant()) { throw 'O plano criado nao ficou ativo.' }
        Add-Action -Name 'Power.ActivateScheme' -Status 'Succeeded'
    }
    catch { Add-Action -Name 'Power.ActivateScheme' -Status 'Failed' -Message $_.Exception.Message }
}

function Invoke-Maintenance {
    $defrag = Invoke-NativeCommand -FilePath 'defrag.exe' -ArgumentList @('/C','/O','/U','/V')
    if ($defrag.ExitCode -eq 0) { Add-Action -Name 'Maintenance.OptimizeVolumes' -Status 'Succeeded' }
    else { Add-Action -Name 'Maintenance.OptimizeVolumes' -Status 'Failed' -Message $defrag.Output }

    Add-Action -Name 'Maintenance.RestartExplorer' -Status 'Skipped' -Message 'A interface reiniciara somente o Explorer da sessao do usuario original.'
}

function Restore-MMAgentFeature {
    param([string]$Name, [bool]$Enabled)
    if ($Enabled) {
        switch ($Name) {
            'ApplicationLaunchPrefetching' { Enable-MMAgent -ApplicationLaunchPrefetching }
            'ApplicationPreLaunch'         { Enable-MMAgent -ApplicationPreLaunch }
            'MemoryCompression'            { Enable-MMAgent -MemoryCompression }
            'OperationAPI'                 { Enable-MMAgent -OperationAPI }
            'PageCombining'                { Enable-MMAgent -PageCombining }
        }
    }
    else {
        switch ($Name) {
            'ApplicationLaunchPrefetching' { Disable-MMAgent -ApplicationLaunchPrefetching }
            'ApplicationPreLaunch'         { Disable-MMAgent -ApplicationPreLaunch }
            'MemoryCompression'            { Disable-MMAgent -MemoryCompression }
            'OperationAPI'                 { Disable-MMAgent -OperationAPI }
            'PageCombining'                { Disable-MMAgent -PageCombining }
        }
    }
}

function Invoke-Restore {
    $candidates = @()
    if (Test-Path -LiteralPath $script:BackupRoot) {
        foreach ($file in @(Get-ChildItem -LiteralPath $script:BackupRoot -Filter 'manifest.json' -Recurse -File -ErrorAction SilentlyContinue)) {
            try {
                $candidate = Read-ManifestVerified -Path $file.FullName
                if ($candidate.UserSid -eq $UserSid -and @('Applying','Applied','ApplyFailed','RestoreFailed') -contains $candidate.Status -and -not $candidate.RestoredAt) {
                    $candidates += [pscustomobject]@{ File=$file.FullName; Manifest=$candidate; Created=[DateTime]$candidate.CreatedAt }
                }
            }
            catch { }
        }
    }
    $selected = $candidates | Sort-Object Created -Descending | Select-Object -First 1
    if (-not $selected) { throw 'Nenhum backup completo e ainda nao restaurado foi encontrado.' }
    $manifest = $selected.Manifest
    $script:BackupPath = Split-Path -LiteralPath $selected.File -Parent
    $script:JournalPath = Join-Path $script:BackupPath 'journal.jsonl'
    Add-Action -Name 'Restore.LoadBackup' -Status 'Succeeded' -Message $script:BackupPath

    foreach ($snapshot in @($manifest.Registry)) {
        try {
            if ([bool]$snapshot.ValueExisted) {
                Set-RegistryValueExact -Key $snapshot.Key -Name $snapshot.Name -Kind $snapshot.Kind -Value $snapshot.Value
                if (-not (Test-RegistryValueExact -Key $snapshot.Key -Name $snapshot.Name -Kind $snapshot.Kind -Value $snapshot.Value)) {
                    throw 'A verificacao do valor restaurado falhou.'
                }
            }
            elseif (Test-Path -LiteralPath $snapshot.Key) {
                Remove-ItemProperty -LiteralPath $snapshot.Key -Name $snapshot.Name -ErrorAction SilentlyContinue
                $key = Get-Item -LiteralPath $snapshot.Key
                if (@($key.GetValueNames()) -contains $snapshot.Name) { throw 'O valor que antes nao existia nao foi removido.' }
            }
            Add-Action -Name "Restore.$($snapshot.Id)" -Status 'Succeeded'
        }
        catch { Add-Action -Name "Restore.$($snapshot.Id)" -Status 'Failed' -Message $_.Exception.Message }
    }

    foreach ($snapshot in @($manifest.Registry | Where-Object { -not [bool]$_.KeyExisted } | Sort-Object { $_.Key.Length } -Descending)) {
        try {
            if (Test-Path -LiteralPath $snapshot.Key) {
                $key = Get-Item -LiteralPath $snapshot.Key
                if ($key.SubKeyCount -eq 0 -and $key.ValueCount -eq 0) { Remove-Item -LiteralPath $snapshot.Key -Force }
            }
        }
        catch { Add-Action -Name "Restore.RemoveEmptyKey.$($snapshot.Id)" -Status 'Failed' -Message $_.Exception.Message }
    }

    if ($manifest.Categories -contains 'Experimental') {
      foreach ($property in @($manifest.AdapterAdvancedProperties)) {
        try {
            $adapter = Get-NetAdapter -Physical -ErrorAction Stop |
                Where-Object { $_.InterfaceGuid.ToString() -eq [string]$property.InterfaceGuid } |
                Select-Object -First 1
            if (-not $adapter) { throw "O adaptador $($property.InterfaceGuid) nao foi encontrado." }
            $values = [string[]]@($property.RegistryValue | ForEach-Object { [string]$_ })
            Set-NetAdapterAdvancedProperty -Name $adapter.Name -RegistryKeyword $property.Keyword -RegistryValue $values -NoRestart -ErrorAction Stop
            Add-Action -Name "Restore.$($property.Id)" -Status 'Succeeded'
        }
        catch { Add-Action -Name "Restore.$($property.Id)" -Status 'Failed' -Message $_.Exception.Message }
      }
    }

    if ($manifest.Categories -contains 'Recommended' -and [bool]$manifest.MMAgent.Supported) {
        foreach ($feature in @('MemoryCompression','PageCombining')) {
            try {
                Restore-MMAgentFeature -Name $feature -Enabled ([bool]$manifest.MMAgent.$feature)
                $verified = Get-MMAgent
                if ([bool]$verified.$feature -ne [bool]$manifest.MMAgent.$feature) { throw 'A verificacao do MMAgent restaurado falhou.' }
                Add-Action -Name "Restore.MMAgent.$feature" -Status 'Succeeded'
            }
            catch { Add-Action -Name "Restore.MMAgent.$feature" -Status 'Failed' -Message $_.Exception.Message }
        }
    }

    if ($manifest.Categories -contains 'Recommended') {
        try {
            $system = Get-CimInstance -ClassName Win32_ComputerSystem
            Set-CimInstance -InputObject $system -Property @{ AutomaticManagedPagefile=[bool]$manifest.Pagefile.AutomaticManagedPagefile } | Out-Null
            if (-not [bool]$manifest.Pagefile.AutomaticManagedPagefile) {
                foreach ($current in @(Get-CimInstance -ClassName Win32_PageFileSetting -ErrorAction Stop)) {
                    Remove-CimInstance -InputObject $current -ErrorAction Stop
                }
                foreach ($pagefile in @($manifest.Pagefile.Settings)) {
                    [void](New-CimInstance -ClassName Win32_PageFileSetting -Property @{
                        Name=[string]$pagefile.Name
                        InitialSize=[uint32]$pagefile.InitialSize
                        MaximumSize=[uint32]$pagefile.MaximumSize
                    } -ErrorAction Stop)
                }
            }
            $verifiedSystem = Get-CimInstance -ClassName Win32_ComputerSystem
            if ([bool]$verifiedSystem.AutomaticManagedPagefile -ne [bool]$manifest.Pagefile.AutomaticManagedPagefile) { throw 'A verificacao do pagefile restaurado falhou.' }
            if (-not [bool]$manifest.Pagefile.AutomaticManagedPagefile) {
                $verifiedSettings = @(
                    Get-CimInstance -ClassName Win32_PageFileSetting -ErrorAction Stop |
                        ForEach-Object {
                            [pscustomobject][ordered]@{
                                Name = [string]$_.Name
                                InitialSize = [uint32]$_.InitialSize
                                MaximumSize = [uint32]$_.MaximumSize
                            }
                        } | Sort-Object Name
                )
                $expectedSettings = @(
                    $manifest.Pagefile.Settings |
                        ForEach-Object {
                            [pscustomobject][ordered]@{
                                Name = [string]$_.Name
                                InitialSize = [uint32]$_.InitialSize
                                MaximumSize = [uint32]$_.MaximumSize
                            }
                        } | Sort-Object Name
                )
                if (($verifiedSettings | ConvertTo-Json -Compress) -ne ($expectedSettings | ConvertTo-Json -Compress)) {
                    throw 'As configuracoes manuais do pagefile nao foram restauradas exatamente.'
                }
            }
            Add-Action -Name 'Restore.Pagefile' -Status 'Succeeded'
        }
        catch { Add-Action -Name 'Restore.Pagefile' -Status 'Failed' -Message $_.Exception.Message }
    }

    if ($manifest.Categories -contains 'Maximum') {
        $activate = Invoke-NativeCommand -FilePath 'powercfg.exe' -ArgumentList @('/setactive',[string]$manifest.Power.ActiveSchemeGuid)
        if ($activate.ExitCode -eq 0) { Add-Action -Name 'Restore.Power.ActiveScheme' -Status 'Succeeded' }
        else { Add-Action -Name 'Restore.Power.ActiveScheme' -Status 'Failed' -Message $activate.Output }

        if ($manifest.Power.CreatedSchemeGuid) {
            if ($activate.ExitCode -eq 0) {
                $delete = Invoke-NativeCommand -FilePath 'powercfg.exe' -ArgumentList @('/delete',[string]$manifest.Power.CreatedSchemeGuid)
                if ($delete.ExitCode -eq 0 -or $delete.Output -match '(?i)not exist|nao existe|não existe|nao foi encontrado|não foi encontrado') { Add-Action -Name 'Restore.Power.DeleteCreatedScheme' -Status 'Succeeded' }
                else { Add-Action -Name 'Restore.Power.DeleteCreatedScheme' -Status 'Failed' -Message $delete.Output }
            }
            else { Add-Action -Name 'Restore.Power.DeleteCreatedScheme' -Status 'Skipped' -Message 'O plano original nao foi reativado.' }
        }
    }

    $failed = @($script:Actions | Where-Object { $_.Status -eq 'Failed' }).Count
    if ($failed -eq 0) {
        $manifest.Status = 'Restored'
        $manifest.RestoredAt = [DateTime]::UtcNow.ToString('o')
        $manifest.RestoreOperationId = $OperationId
        Write-ManifestWithHash -Path $selected.File -Value $manifest
    }
    else {
        $manifest.Status = 'RestoreFailed'
        Write-ManifestWithHash -Path $selected.File -Value $manifest
    }
}

function New-Result {
    param([bool]$Success, [string]$Message, [object[]]$PlanItems = @())
    $failed = @($script:Actions | Where-Object { $_.Status -eq 'Failed' }).Count
    $warnings = @($script:Actions | Where-Object { $_.Status -eq 'Warning' }).Count
    $succeeded = @($script:Actions | Where-Object { $_.Status -eq 'Succeeded' }).Count
    return [pscustomobject][ordered]@{
        SchemaVersion = 1
        Success = $Success
        Operation = $Operation
        OperationId = $OperationId
        UserSid = $UserSid
        Categories = @($script:SelectedCategories)
        ItemCount = if ($Operation -eq 'Plan') { @($PlanItems).Count } else { $script:Actions.Count }
        SucceededCount = $succeeded
        FailedCount = $failed
        WarningCount = $warnings
        RebootRecommended = ($Operation -in @('Apply','Restore'))
        RequiresRestart = ($Operation -in @('Apply','Restore'))
        BackupPath = $script:BackupPath
        LogPath = $script:OperationLogPath
        StartedAt = $script:StartedAt.ToString('o')
        CompletedAt = [DateTime]::UtcNow.ToString('o')
        Message = $Message
        Items = if ($Operation -eq 'Plan') { @($PlanItems) } else { @($script:Actions) }
    }
}

$result = $null
$exitCode = 0
try {
    if ($script:SelectedCategories.Count -eq 0) { throw 'Informe pelo menos uma categoria.' }

    $userHive = "Registry::HKEY_USERS\$UserSid"
    if (-not (Test-Path -LiteralPath $userHive)) {
        throw "O hive do usuario $UserSid nao esta carregado. Entre nessa conta e execute o app novamente."
    }

    $registryDefinitions = @(Get-RegistryDefinitions -Selected $script:SelectedCategories)
    $dynamicTargets = Get-DynamicTargets -Selected $script:SelectedCategories
    $registryDefinitions += @($dynamicTargets.Registry)

    if ($Operation -eq 'Plan') {
        $planItems = New-Object System.Collections.ArrayList
        foreach ($definition in $registryDefinitions) { [void]$planItems.Add([pscustomobject]@{ Id=$definition.Id; Category=$definition.Category; Type='Registry' }) }
        if ($script:SelectedCategories -contains 'Recommended') {
            foreach ($id in @('MMAgent.MemoryCompression','MMAgent.PageCombining','Pagefile.AutomaticManaged','Storage.EnableTrim')) { [void]$planItems.Add([pscustomobject]@{ Id=$id; Category='Recommended'; Type='System' }) }
        }
        if ($script:SelectedCategories -contains 'Maximum') {
            [void]$planItems.Add([pscustomobject]@{ Id='Power.CreateTemporaryScheme'; Category='Maximum'; Type='PowerPlan' })
            foreach ($power in @(Get-PowerSettings)) { [void]$planItems.Add([pscustomobject]@{ Id=$power.Id; Category='Maximum'; Type='PowerSetting' }) }
        }
        foreach ($property in @($dynamicTargets.AdapterProperties)) { [void]$planItems.Add([pscustomobject]@{ Id=$property.Id; Category='Experimental'; Type='AdapterProperty' }) }
        if ($script:SelectedCategories -contains 'Maintenance') {
            foreach ($id in @('Maintenance.OptimizeVolumes','Maintenance.RestartExplorer.CurrentSession')) { [void]$planItems.Add([pscustomobject]@{ Id=$id; Category='Maintenance'; Type='Maintenance' }) }
        }
        $result = New-Result -Success $true -Message 'Plano calculado sem alterar o sistema.' -PlanItems @($planItems)
    }
    else {
        if (-not (Test-Administrator)) { throw 'Esta operacao exige execucao como Administrador.' }
        Initialize-DataDirectories
        Add-Action -Name $Operation -Status 'Succeeded' -Message 'Operacao elevada iniciada.'
        if ($Operation -eq 'Apply') {
            $schemeGuid = $null
            if ($script:SelectedCategories -contains 'Maximum') { $schemeGuid = [guid]::NewGuid().Guid }
            $manifest = New-BackupManifest -RegistryDefinitions $registryDefinitions -DynamicTargets $dynamicTargets -CreatedSchemeGuid $null
            foreach ($warning in @($dynamicTargets.Warnings)) { Add-Action -Name 'Discovery' -Status 'Warning' -Message $warning }
            Set-ManifestStatus -Manifest $manifest -Status 'Applying'
            Invoke-RegistryApply -Definitions $registryDefinitions
            if ($script:SelectedCategories -contains 'Recommended') { Invoke-MMAgentApply; Invoke-TrimApply }
            if ($script:SelectedCategories -contains 'Experimental') { Invoke-AdapterApply -Targets $dynamicTargets.AdapterProperties }
            if ($script:SelectedCategories -contains 'Maximum') { Invoke-PowerApply -SchemeGuid $schemeGuid -Manifest $manifest }
            if ($script:SelectedCategories -contains 'Maintenance') { Invoke-Maintenance }
            $failed = @($script:Actions | Where-Object { $_.Status -eq 'Failed' }).Count
            Set-ManifestStatus -Manifest $manifest -Status $(if ($failed -eq 0) { 'Applied' } else { 'ApplyFailed' })
            $result = New-Result -Success ($failed -eq 0) -Message $(if ($failed -eq 0) { 'Configuracoes aplicadas. Reinicie o Windows para concluir.' } else { 'Aplicacao concluida com falhas parciais; use o journal e o backup para diagnostico ou restauracao.' })
        }
        else {
            Invoke-Restore
            $failed = @($script:Actions | Where-Object { $_.Status -eq 'Failed' }).Count
            $result = New-Result -Success ($failed -eq 0) -Message $(if ($failed -eq 0) { 'Backup restaurado com sucesso.' } else { 'Restauracao parcial; o backup continua disponivel para nova tentativa.' })
        }
    }
}
catch {
    $exitCode = 1
    if ($script:JournalPath) { Add-Action -Name $Operation -Status 'Failed' -Message $_.Exception.Message }
    $result = New-Result -Success $false -Message $_.Exception.Message
}

if (-not $result.Success) { $exitCode = 1 }
if ($script:BackupPath -and $Operation -ne 'Plan') {
    try {
        $resultName = if ($Operation -eq 'Restore') { "restore-$OperationId-result.json" } else { 'result.json' }
        Write-JsonAtomic -Path (Join-Path $script:BackupPath $resultName) -Value $result
    }
    catch { }
}
if ($script:OperationsRoot -and $Operation -ne 'Plan' -and (Test-Path -LiteralPath $script:OperationsRoot)) {
    try { Write-JsonAtomic -Path (Join-Path $script:OperationsRoot "$OperationId.json") -Value $result } catch { }
}
$result | ConvertTo-Json -Depth 16 -Compress
exit $exitCode
