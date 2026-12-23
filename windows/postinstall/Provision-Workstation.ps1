<#
.SYNOPSIS
    Post-install provisioning for a Windows 11 workstation.

.DESCRIPTION
    Runs from FirstLogonCommands in the answer file. Reads the profile that
    scripts/render.py produced next to the answer file, installs the standard
    application set with winget (falling back to Chocolatey when winget is not
    available), applies the baseline settings, records a hardware snapshot
    before and after, and leaves a log behind.

    Nothing here needs a product key or a Microsoft account.

.EXAMPLE
    .\Provision-Workstation.ps1 -MediaRoot D:\

.EXAMPLE
    # Re-run by hand against an already installed machine
    .\Provision-Workstation.ps1 -MediaRoot D:\ -SkipComputerName
#>
[CmdletBinding()]
param(
    [string]$MediaRoot = 'D:\',
    [string]$StateDir = 'C:\ProgramData\zerotouch',
    [string]$AppsFile,
    [string]$ProfileEnv,
    [switch]$SkipComputerName,
    [switch]$NoRestart
)

$ErrorActionPreference = 'Stop'

if (-not $AppsFile)   { $AppsFile   = Join-Path $MediaRoot 'winget-apps.txt' }
if (-not $ProfileEnv) { $ProfileEnv = Join-Path $MediaRoot 'provision.env' }
$logPath = Join-Path $StateDir 'provision.log'

if (-not (Test-Path -LiteralPath $StateDir)) {
    New-Item -ItemType Directory -Path $StateDir -Force | Out-Null
}

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $line = '{0} [{1}] {2}' -f (Get-Date).ToString('s'), $Level, $Message
    Write-Host $line
    Add-Content -LiteralPath $logPath -Value $line -Encoding UTF8
}

function Read-ProfileEnv {
    param([string]$Path)
    $values = @{}
    if (-not (Test-Path -LiteralPath $Path)) {
        Write-Log "no profile at $Path, using defaults" 'WARN'
        return $values
    }
    foreach ($line in Get-Content -LiteralPath $Path) {
        if ($line -match '^\s*#' -or $line -notmatch '=') { continue }
        $key, $value = $line -split '=', 2
        $values[$key.Trim()] = $value.Trim().Trim('"')
    }
    return $values
}

function Invoke-HardwareSnapshot {
    param([string]$Name)
    $collector = Join-Path $PSScriptRoot '..\..\inventory\collect\Collect-HwInfo.ps1'
    if (-not (Test-Path -LiteralPath $collector)) {
        Write-Log "hardware collector not found at $collector, skipping snapshot" 'WARN'
        return
    }
    try {
        & $collector -Output (Join-Path $StateDir "hardware-$Name.json") -ProfileEnv $ProfileEnv
        Write-Log "hardware snapshot '$Name' written"
    } catch {
        Write-Log "hardware snapshot '$Name' failed: $($_.Exception.Message)" 'WARN'
    }
}

Write-Log 'provisioning start'
$profile = Read-ProfileEnv -Path $ProfileEnv
if ($profile.Count -eq 0) {
    Write-Log 'no profile found; the app list and baseline will be empty' 'WARN'
}

Invoke-HardwareSnapshot -Name 'before'

# --- identity -------------------------------------------------------------
if ($profile['TIMEZONE']) {
    try {
        Set-TimeZone -Id $profile['TIMEZONE']
        Write-Log "time zone set to $($profile['TIMEZONE'])"
    } catch {
        Write-Log "could not set time zone $($profile['TIMEZONE']): $($_.Exception.Message)" 'WARN'
    }
}

if (-not $SkipComputerName -and $profile['COMPUTERNAME']) {
    if ($env:COMPUTERNAME -ne $profile['COMPUTERNAME']) {
        try {
            Rename-Computer -NewName $profile['COMPUTERNAME'] -Force -ErrorAction Stop
            Write-Log "computer renamed to $($profile['COMPUTERNAME']) (takes effect after restart)"
        } catch {
            Write-Log "rename failed: $($_.Exception.Message)" 'WARN'
        }
    }
}

# --- application set ------------------------------------------------------
$apps = @()
if (Test-Path -LiteralPath $AppsFile) {
    $apps = Get-Content -LiteralPath $AppsFile |
        Where-Object { $_.Trim() -and -not $_.TrimStart().StartsWith('#') } |
        ForEach-Object { $_.Trim() }
    Write-Log "app list: $($apps.Count) entries from $AppsFile"
} else {
    Write-Log "no app list at $AppsFile" 'WARN'
}

$winget = Get-Command winget -ErrorAction SilentlyContinue
$choco = Get-Command choco -ErrorAction SilentlyContinue

if ($winget) {
    # The App Installer that ships with Windows 11 sometimes has no source
    # configured on a fresh image.
    & winget source list 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-Log 'winget has no usable source, trying to add the community source' 'WARN'
        & winget source add --name winget --arg https://cdn.winget.microsoft.com/cache 2>&1 |
            ForEach-Object { Write-Log "winget: $_" }
    }
}

$failed = @()
foreach ($app in $apps) {
    if ($winget) {
        Write-Log "installing $app with winget"
        & winget install --id $app --exact --silent --disable-interactivity `
            --accept-package-agreements --accept-source-agreements 2>&1 |
            ForEach-Object { Write-Log "winget($app): $_" }
        if ($LASTEXITCODE -eq 0) { continue }
        Write-Log "winget could not install $app (exit $LASTEXITCODE)" 'WARN'
    }
    if ($choco) {
        Write-Log "installing $app with Chocolatey"
        & choco install $app -y --no-progress 2>&1 | ForEach-Object { Write-Log "choco($app): $_" }
        if ($LASTEXITCODE -eq 0) { continue }
        Write-Log "choco could not install $app (exit $LASTEXITCODE)" 'WARN'
    }
    $failed += $app
}

if ($failed.Count -gt 0) {
    Write-Log "not installed: $($failed -join ', ')" 'WARN'
} else {
    Write-Log 'all listed applications installed'
}

# --- baseline settings ----------------------------------------------------
function Set-RegValue {
    param([string]$Path, [string]$Name, $Value, [string]$Type = 'DWord')
    try {
        if (-not (Test-Path -LiteralPath $Path)) {
            New-Item -Path $Path -Force | Out-Null
        }
        New-ItemProperty -Path $Path -Name $Name -Value $Value -PropertyType $Type -Force | Out-Null
        Write-Log "registry: $Path\$Name = $Value"
    } catch {
        Write-Log "registry write failed for $Path\$Name: $($_.Exception.Message)" 'WARN'
    }
}

if ($profile['DISABLE_CONSUMER_FEATURES'] -eq 'true') {
    # Stop Windows pushing suggested apps and consumer tiles onto a work image.
    $cdm = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent'
    Set-RegValue -Path $cdm -Name 'DisableWindowsConsumerFeatures' -Value 1
    Set-RegValue -Path $cdm -Name 'DisableConsumerAccountStateContent' -Value 1
}

if ($profile['DISABLE_TELEMETRY'] -eq 'true') {
    Set-RegValue -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DataCollection' `
        -Name 'AllowTelemetry' -Value 0
}

# One hour of clock accuracy, the usual domain baseline.
Set-RegValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Services\W32Time\TimeProviders\NtpClient' `
    -Name 'SpecialPollInterval' -Value 3600

# --- wrap up --------------------------------------------------------------
Invoke-HardwareSnapshot -Name 'after'

Remove-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon' `
    -Name AutoAdminLogon -ErrorAction SilentlyContinue
Set-RegValue -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon' `
    -Name AutoAdminLogon -Value '0' -Type String

New-Item -ItemType File -Path (Join-Path $StateDir 'provisioned') -Force | Out-Null
Write-Log 'provisioning complete'

if (-not $NoRestart) {
    Write-Log 'restarting in 30 seconds'
    shutdown.exe /r /t 30 /c 'Zero-touch provisioning finished'
}
