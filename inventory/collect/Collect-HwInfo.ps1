<#
.SYNOPSIS
    Record what a Windows machine actually is, as JSON.

.DESCRIPTION
    The Windows twin of collect-hwinfo.sh. Run it before and after
    provisioning so a machine that came back with a different disk, less RAM
    or a different BIOS can be spotted by diffing two files.

.EXAMPLE
    .\Collect-HwInfo.ps1 -Output C:\ProgramData\zerotouch\hardware-before.json

.NOTES
    Read-only: it queries CIM and writes one file. Works on Windows
    PowerShell 5.1 as shipped with Windows 11.
#>
[CmdletBinding()]
param(
    [string]$Output,
    [string]$ProfileEnv = 'C:\ProgramData\zerotouch\provision.env'
)

$ErrorActionPreference = 'Stop'

function Get-CimSafe {
    param([string]$ClassName)
    try {
        return Get-CimInstance -ClassName $ClassName -ErrorAction Stop
    } catch {
        Write-Verbose "Could not read $ClassName : $($_.Exception.Message)"
        return $null
    }
}

$computer = Get-CimSafe 'Win32_ComputerSystem'
$bios = Get-CimSafe 'Win32_BIOS'
$os = Get-CimSafe 'Win32_OperatingSystem'
$cpu = Get-CimSafe 'Win32_Processor'
$memory = Get-CimSafe 'Win32_PhysicalMemory'
$disks = Get-CimSafe 'Win32_DiskDrive'
$gpus = Get-CimSafe 'Win32_VideoController'
$adapters = Get-CimSafe 'Win32_NetworkAdapter'

$osName = 'unknown'; $osVersion = 'unknown'; $osBuild = 'unknown'
if ($os) {
    $osName = $os.Caption
    $osVersion = $os.Version
    $osBuild = $os.BuildNumber
}

$vendor = 'unknown'; $product = 'unknown'; $totalMemory = 0
if ($computer) {
    $vendor = $computer.Manufacturer
    $product = $computer.Model
    $totalMemory = [int64]$computer.TotalPhysicalMemory
}

$serial = 'unknown'; $biosVersion = 'unknown'
if ($bios) {
    $serial = $bios.SerialNumber
    $biosVersion = "$($bios.Manufacturer) $($bios.SMBIOSBIOSVersion)"
}

$cpuModel = 'unknown'; $cpuCores = 0; $cpuThreads = 0
if ($cpu) {
    $cpuModel = $cpu[0].Name.Trim()
    foreach ($socket in $cpu) {
        $cpuCores += [int]$socket.NumberOfCores
        $cpuThreads += [int]$socket.NumberOfLogicalProcessors
    }
}

$memoryModules = @()
if ($memory) {
    $memoryModules = @($memory | ForEach-Object {
        "$($_.Manufacturer) $($_.PartNumber) $([int64]$_.Capacity)"
    })
}

$gpuList = @()
if ($gpus) {
    $gpuList = @($gpus | ForEach-Object { "$($_.Name) $($_.DriverVersion)" })
}

$diskList = @()
if ($disks) {
    $diskList = @($disks | ForEach-Object {
        [ordered]@{
            index      = $_.Index
            model      = $_.Model
            serial     = $_.SerialNumber
            size_bytes = [int64]$_.Size
            interface  = $_.InterfaceType
        }
    })
}

$networkList = @()
if ($adapters) {
    $physical = $adapters | Where-Object { $_.PhysicalAdapter -eq $true -and $_.NetEnabled -eq $true }
    if ($physical) {
        $networkList = @($physical | ForEach-Object {
            [ordered]@{
                name  = $_.Name
                mac   = $_.MACAddress
                speed = $_.Speed
            }
        })
    }
}

$tpmPresent = 'unknown'
$tpmReady = 'unknown'
try {
    $tpm = Get-Tpm -ErrorAction Stop
    $tpmPresent = $tpm.TpmPresent
    $tpmReady = $tpm.TpmReady
} catch {
    Write-Verbose 'TPM state unavailable'
}

$profileName = ''
if (Test-Path -LiteralPath $ProfileEnv) {
    $profileLine = Get-Content -LiteralPath $ProfileEnv |
        Where-Object { $_ -match '^PROFILE=' } |
        Select-Object -First 1
    if ($profileLine) { $profileName = ($profileLine -split '=', 2)[1].Trim() }
}

$report = [ordered]@{
    collected_at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    hostname     = $env:COMPUTERNAME
    profile      = $profileName
    provisioned  = (Test-Path -LiteralPath 'C:\ProgramData\zerotouch\provisioned')
    os           = [ordered]@{
        name    = $osName
        version = $osVersion
        build   = $osBuild
        arch    = $env:PROCESSOR_ARCHITECTURE
    }
    hardware     = [ordered]@{
        vendor  = $vendor
        product = $product
        serial  = $serial
        bios    = $biosVersion
    }
    cpu          = [ordered]@{
        model   = $cpuModel
        cores   = $cpuCores
        threads = $cpuThreads
    }
    memory       = [ordered]@{
        total_bytes = $totalMemory
        modules     = $memoryModules
    }
    gpus         = $gpuList
    disks        = $diskList
    network      = $networkList
    tpm          = [ordered]@{
        present = $tpmPresent
        ready   = $tpmReady
    }
}

$json = $report | ConvertTo-Json -Depth 6

if ($Output) {
    $dir = Split-Path -Parent $Output
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $json | Set-Content -LiteralPath $Output -Encoding UTF8
    Write-Host "wrote $Output"
} else {
    $json
}
