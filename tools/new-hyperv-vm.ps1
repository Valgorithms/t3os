<#
.SYNOPSIS
Creates a safe Hyper-V Generation 2 VM for testing a t3os Rigmesh ISO.

.DESCRIPTION
Validates inputs before calling any Hyper-V cmdlet, refuses to overwrite an
existing VHDX, never attaches physical host disks, and orders firmware boot
so a blank VHDX falls through to the ISO on first boot and boots the installed
OS automatically after reboot.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$')]
    [string]$VmName = 't3os-rigmesh',

    [Parameter(Mandatory = $true)]
    [string]$IsoPath,

    [string]$VhdxPath = '',

    [ValidateRange(40, 2048)]
    [int]$DiskSizeGB = 128,

    [ValidateRange(4, 256)]
    [int]$MemoryStartupGB = 8,

    [ValidateRange(2, 64)]
    [int]$ProcessorCount = 4,

    [string]$SwitchName = 'Default Switch',

    [ValidateSet('MicrosoftUEFICertificateAuthority', 'OpenSourceShieldedVM', 'Off')]
    [string]$SecureBoot = 'MicrosoftUEFICertificateAuthority',

    [switch]$Start
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Validate paths before invoking any Hyper-V cmdlet (safe under -WhatIf without elevation).
if (-not (Test-Path -LiteralPath $IsoPath -PathType Leaf)) {
    throw "ISO file not found: $IsoPath"
}
$resolvedIso = (Resolve-Path -LiteralPath $IsoPath).Path
if ($resolvedIso -notmatch '\.iso$') {
    throw "IsoPath must end with .iso: $resolvedIso"
}

if ([string]::IsNullOrWhiteSpace($VhdxPath)) {
    $VhdxPath = Join-Path -Path (Split-Path -Parent $resolvedIso) -ChildPath "$VmName.vhdx"
}
if ($VhdxPath -notmatch '\.vhdx$') {
    throw "VhdxPath must end with .vhdx: $VhdxPath"
}
if ($VhdxPath -match '^\\\\\.\\PhysicalDrive') {
    throw "Refusing physical disk path: $VhdxPath"
}
if (Test-Path -LiteralPath $VhdxPath) {
    throw "Refusing to overwrite existing VHDX: $VhdxPath"
}

$vmTarget = "Hyper-V Gen2 VM '$VmName' ($ProcessorCount vCPU, ${MemoryStartupGB} GB RAM, ${DiskSizeGB} GB VHDX at '$VhdxPath', switch '$SwitchName', SecureBoot '$SecureBoot')"
if (-not $PSCmdlet.ShouldProcess($vmTarget, 'Create VM from ISO')) {
    return
}

if (-not (Get-Command -Name New-VM -ErrorAction SilentlyContinue)) {
    throw 'Hyper-V PowerShell cmdlet New-VM is not available on this host.'
}
$vmms = Get-Service -Name vmms -ErrorAction Stop
if ($vmms.Status -ne 'Running') {
    throw "Hyper-V Virtual Machine Management service (vmms) is not running (status: $($vmms.Status))."
}
if (Get-VM -Name $VmName -ErrorAction SilentlyContinue) {
    throw "A Hyper-V VM named '$VmName' already exists."
}
if (-not (Get-VMSwitch -Name $SwitchName -ErrorAction SilentlyContinue)) {
    throw "Hyper-V virtual switch not found: '$SwitchName'."
}

$vhdxDir = Split-Path -Parent $VhdxPath
if (-not [string]::IsNullOrWhiteSpace($vhdxDir) -and -not (Test-Path -LiteralPath $vhdxDir)) {
    New-Item -ItemType Directory -Path $vhdxDir -Force | Out-Null
}

$memoryBytes = [int64]$MemoryStartupGB * 1GB
$diskBytes = [int64]$DiskSizeGB * 1GB

New-VM -Name $VmName -Generation 2 -MemoryStartupBytes $memoryBytes -SwitchName $SwitchName -NoVHD | Out-Null
Set-VM -Name $VmName -ProcessorCount $ProcessorCount -DynamicMemory:$false -AutomaticCheckpointsEnabled:$false | Out-Null
New-VHD -Path $VhdxPath -SizeBytes $diskBytes -Dynamic | Out-Null
$vhdDrive = Add-VMHardDiskDrive -VMName $VmName -Path $VhdxPath -ControllerType SCSI -Passthru
$dvdDrive = Add-VMDvdDrive -VMName $VmName -Path $resolvedIso -Passthru

# Put VHDX first: blank disk falls through to ISO on initial install, then boots OS after reboot.
Set-VMFirmware -VMName $VmName -BootOrder $vhdDrive, $dvdDrive | Out-Null
if ($SecureBoot -eq 'Off') {
    Set-VMFirmware -VMName $VmName -EnableSecureBoot Off | Out-Null
} else {
    Set-VMFirmware -VMName $VmName -EnableSecureBoot On -SecureBootTemplate $SecureBoot | Out-Null
}

if ($Start) {
    Start-VM -Name $VmName | Out-Null
}

Write-Output "Created Hyper-V Gen2 VM '$VmName'."
Write-Output 'Next steps:'
Write-Output "  1. Open console: vmconnect.exe localhost $VmName"
if (-not $Start) {
    Write-Output "  2. Start VM:     Start-VM -Name $VmName"
}
Write-Output '  3. Wait for the console to show: t3os: ready: ssh <user>@<host>'
Write-Output "  4. Eject ISO:    Set-VMDvdDrive -VMName $VmName -Path `$null"
Write-Output '  5. Verify Rigmesh over SSH:'
Write-Output '       php -v && composer --version'
Write-Output '       php components/rigmesh-env/bin/rigmesh-env doctor'
