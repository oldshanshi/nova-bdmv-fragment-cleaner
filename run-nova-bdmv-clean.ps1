#requires -Version 5.1
<#
.SYNOPSIS
    Windows host wrapper: push nova-bdmv-fragment-clean.sh to an Android device
    and run it as root through adb.

.DESCRIPTION
    Connects to the device, copies the device-side script to /data/local/tmp and
    executes it with su. Nothing is written to the device except that script and
    Nova's own database (plus the database backup the script makes).

.PARAMETER Serial
    adb serial of the target device (e.g. 192.168.1.50:5555). When omitted and
    exactly one device is attached, that device is used.

.PARAMETER AdbServerPort
    Port for the local adb server. Leave it alone unless port 5037 is in the
    Windows excluded port range, in which case pass e.g. -AdbServerPort 15037.

.PARAMETER Package
    Nova package name, passed on to the device script (auto-detected if omitted).

.PARAMETER BackupDir
    Device-side backup directory for media.db copies.

.PARAMETER DryRun
    Only scan and report, never modify the database.

.PARAMETER Rescan
    Relaunch Nova afterwards so it rescans the library.

.PARAMETER SizeMax
    Fragments smaller than this many bytes are hidden from the library list
    (device default: 209715200 = 200 MB). 0 keeps the device default.

.PARAMETER ExtraArgs
    Any additional device-side arguments, e.g. @('--name-regex','^[0-9]{5}[.]m2ts$').

.EXAMPLE
    .\run-nova-bdmv-clean.ps1 -DryRun

.EXAMPLE
    .\run-nova-bdmv-clean.ps1 -Serial 192.168.1.50:5555 -Rescan

.EXAMPLE
    # daily 04:00 scheduled run
    schtasks /Create /SC DAILY /TN "Nova BDMV Clean" /ST 04:00 /TR "powershell -NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Serial 192.168.1.50:5555"
#>
[CmdletBinding()]
param(
    [string]$Serial,
    [int]$AdbServerPort = 0,
    [string]$Package,
    [string]$BackupDir,
    [switch]$DryRun,
    [switch]$Rescan,
    [switch]$NoTriggers,
    [long]$SizeMax = 0,
    [string[]]$ExtraArgs = @(),
    [string]$RemotePath = '/data/local/tmp/nova-bdmv-fragment-clean.sh'
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$adb = (Get-Command adb -ErrorAction SilentlyContinue).Source
if (-not $adb) { throw 'adb not found in PATH, install platform-tools first' }
if ($AdbServerPort -gt 0) { $env:ANDROID_ADB_SERVER_PORT = "$AdbServerPort" }

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$local = Join-Path $here 'nova-bdmv-fragment-clean.sh'
if (-not (Test-Path $local)) { throw "device script not found: $local" }

if (-not $Serial) {
    $devices = & $adb devices |
        Select-Object -Skip 1 |
        Where-Object { $_ -match '\sdevice$' } |
        ForEach-Object { ($_ -split '\s+')[0] }
    if (@($devices).Count -ne 1) {
        throw "expected exactly one attached device, found $(@($devices).Count). Use -Serial to pick one."
    }
    $Serial = @($devices)[0]
}

if ($Serial -match ':') { & $adb connect $Serial | Out-Null }
$state = (& $adb -s $Serial get-state 2>&1)
if ($state -notmatch '^device') { throw "device $Serial is not ready: $state" }

$argList = @()
if ($DryRun) { $argList += '--dry-run' }
if ($Rescan) { $argList += '--rescan' }
if ($NoTriggers) { $argList += '--no-triggers' }
if ($SizeMax -gt 0) { $argList += @('--size-max', "$SizeMax") }
if ($Package) { $argList += @('--pkg', $Package) }
if ($BackupDir) { $argList += @('--backup-dir', $BackupDir) }
$argList += $ExtraArgs
$argStr = ($argList -join ' ')

Write-Host "== device $Serial =="
Write-Host "== push $local -> $RemotePath =="
& $adb -s $Serial push $local $RemotePath
if ($LASTEXITCODE -ne 0) { throw 'adb push failed' }

Write-Host '== run as root =='
& $adb -s $Serial shell "su -c 'sh $RemotePath $argStr'"
exit $LASTEXITCODE
