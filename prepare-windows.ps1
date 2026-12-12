# Turn a Windows 10 22H2+ / Windows 11 machine (x64) into a Kempu dev server
# Run it in an ELEVATED PowerShell by the one command the console
# shows; prepare-linux.sh must sit next to it. Windows PowerShell 5.1 and
# PowerShell 7 both work.
#
#   $env:DEVSRV_ENROL = '<value from the console>'
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\prepare-windows.ps1
#
# DEVSRV_ENROL holds a single-use Tailscale auth key and a single-use join code,
# both valid for 30 minutes. It is never written to disk, never put on a command
# line, never printed. It reaches the Linux side as an environment variable of
# the one wsl.exe process that runs prepare-linux.sh (WSLENV), nothing else.
#
# What it does, each step safe to run again:
#   1. checks: elevated, Windows build, x64, memory and disk, that the pins
#      below are not placeholders, that a .wslconfig it did not write is not
#      about to be overwritten
#   2. enables WSL (`wsl --install --no-distribution`). If Windows needs a
#      restart for that, it registers a RunOnce that reopens an elevated
#      window after the restart, says so, and stops (exit 3010). The window
#      asks for the enrolment value again: nothing secret is stored over a
#      restart, and the value may have expired by then (ask the console for a new command)
#   3. writes a managed %USERPROFILE%\.wslconfig (below)
#   4. imports the Ubuntu 24.04 distro `devsrv` from a pinned, SHA-256 verified
#      root file system and turns on systemd. Windows drives are not mounted in
#      it and Windows programs cannot be started from it: a server, not a shell
#   5. runs prepare-linux.sh in it as root
#   6. registers the scheduled task that keeps the distro running (below)
#
# THE .wslconfig. WSL reads one file for every distro of the user, and only when
# its VM starts. The managed copy carries the settings measured on the first
# server, with the ceiling derived from this machine's memory: Windows must
# be able to back every byte the guest believes it has. A ceiling above that
# does not give the guest more memory, it puts guest RAM in pagefile.sys and
# freezes the whole VM without an OOM kill.
# memory is 3/8 of the physical memory (12 GB on a 32 GB machine, the measured
# safe value there), never less than 4 GB and never more than total - 8 GB.
# A .wslconfig that this script did not write is never overwritten: the script
# stops and says what to do. It restarts nothing: the file is live at the next
# `wsl --shutdown`.
#
# KEEPING THE DISTRO UP WITH NOBODY LOGGED ON. WSL2 stops a distro's VM when its
# last session ends. Something has to hold one session open: a scheduled task
# running `wsl.exe -d devsrv -u root --exec /usr/bin/sleep infinity`. It has
# to run AS THE USER, not as SYSTEM: a WSL distro is registered under one user's
# profile (HKCU), SYSTEM has its own, empty list of distros and cannot see it.
# "Run whether the user is logged on or not" has two forms:
#   S4U (the default here): no password is asked for or stored; the task runs
#       with the user's identity and profile but without network credentials,
#       which a local VM needs none of. Task Scheduler runs it AT STARTUP, so
#       a power cut or a Windows Update restart brings the server back with
#       nobody signing in. Also triggered at logon, as a second chance.
#   -TaskLogon Password: asks for the account's password once, hands it to Task
#       Scheduler, which keeps it as an LSA secret (the usual cost of that
#       mode: a stored credential on this machine). Use it if S4U does not
#       keep the distro up on your build: check after a restart with
#       `wsl -l -v` that `devsrv` is Running before anyone signs in.
# AutoAdminLogon (a password in the registry) is not used.
#
[CmdletBinding()]
param(
  [switch]$Resume,
  [ValidateSet('S4U', 'Password')][string]$TaskLogon = 'S4U',
  [int]$MemoryGB = 0
)
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Pins. A value containing PLACEHOLDER makes the script refuse to run.
# ---------------------------------------------------------------------------
# Ubuntu 24.04.5 WSL root file system, published 2026-09-08 on releases.ubuntu.com;
# the SHA-256 is the one in https://releases.ubuntu.com/noble/SHA256SUMS.
# Only x64 is pinned: Ubuntu publishes no arm64 WSL image on that server.
$Pins = [ordered]@{
  RootfsUrl    = 'https://releases.ubuntu.com/noble/ubuntu-24.04.5-wsl-amd64.wsl'
  RootfsSha256 = 'bb415d824822c4b878125729af451a5d18fb13d1cf5cbed9a7393ad64ac6039e'
}

$DistroName = 'devsrv'
$TaskName = 'DEVSRV WSL keepalive'
$WorkDir = Join-Path $env:LOCALAPPDATA 'kempu-devsrv'
$ManagedMarker = '# Managed by the Kempu dev server setup. Changes here are replaced.'
$MinBuildWin10 = 19045   # Windows 10 22H2
$MinTotalGB = 12
$MinFreeDiskGB = 30
$WslConfText = $null

function Say([string]$m) { [Console]::Out.WriteLine("prepare: $m") }
function Fail([string]$m) { throw "prepare: FAIL $m" }

# ---------------------------------------------------------------------------
# Pure functions (tested)
# ---------------------------------------------------------------------------
function Get-PlaceholderPins([System.Collections.IDictionary]$P) {
  @($P.Keys | Where-Object { [string]::IsNullOrWhiteSpace([string]$P[$_]) -or ([string]$P[$_]) -match 'PLACEHOLDER' })
}

# $null when supported, else the reason.
function Get-WindowsSupport([int]$Build, [int]$ProductType, [string]$Arch) {
  if ($Arch -ne 'AMD64') { return "this machine is $Arch; only x64 (AMD64) Windows is supported (no pinned arm64 WSL image)" }
  if ($ProductType -ne 1) { return 'only Windows 10 22H2+ and Windows 11 (not Windows Server) are supported' }
  if ($Build -lt $MinBuildWin10) { return "Windows build $Build is older than Windows 10 22H2 (build $MinBuildWin10)" }
  $null
}

# The ceiling WSL may use, in whole GB, from the physical memory in GB.
function Get-SafeMemoryGB([double]$TotalGB, [int]$Requested = 0) {
  $max = [math]::Floor($TotalGB - 8)
  if ($Requested -gt 0) {
    if ($Requested -gt [math]::Floor($TotalGB / 2)) { Fail "-MemoryGB $Requested is more than half of this machine's $([math]::Round($TotalGB, 1)) GB. A ceiling Windows cannot back freezes the whole VM" }
    return $Requested
  }
  $m = [math]::Floor($TotalGB * 3 / 8)
  if ($m -gt $max) { $m = $max }
  if ($m -lt 4) { Fail "this machine has $([math]::Round($TotalGB, 1)) GB; at least $MinTotalGB GB are needed for a dev server" }
  [int]$m
}

function Get-ManagedWslConfig([int]$MemoryGB) {
  @"
$ManagedMarker
# Change it there; a copy of this file edited by hand is reported and left alone.
# WSL reads this file only when its VM starts (after `wsl --shutdown`) and it
# applies to every WSL distro of this user.
[wsl2]
# The dev server lives in this VM and must stay reachable on the tailnet.
# Without this, WSL2 stops it ~60s after the last wsl session ends.
vmIdleTimeout=-1
# Windows must be able to back every byte of this. A higher ceiling puts guest
# RAM in pagefile.sys and freezes the whole VM (no OOM kill) instead of helping.
memory=${MemoryGB}GB
# Guest swap, not the pagefile: the guest chooses what to page out. swap=0
# livelocked a 12 GB host; 8 GB gives the cold pages of idle databases room.
swap=8GB
# Compaction and the free-memory reserve for every WSL start, before any distro
# boots.
kernelCommandLine=sysctl.vm.compaction_proactiveness=20 sysctl.vm.min_free_kbytes=131072

[experimental]
# Give page cache back to Windows while the VM is idle.
autoMemoryReclaim=dropcache
"@ -replace "`r`n", "`n"
}

function Get-DistroWslConf {
  "[boot]`nsystemd=true`n`n[automount]`nenabled=false`n`n[interop]`nenabled=false`nappendWindowsPath=false`n"
}

# 'create' (no file), 'same', 'update' (ours, different) or 'foreign' (not ours).
function Get-WslConfigAction([string]$Path, [string]$Wanted) {
  if (-not (Test-Path -LiteralPath $Path)) { return 'create' }
  $have = ((Get-Content -Raw -LiteralPath $Path) -replace "`r`n", "`n")
  $first = ($have -split "`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
  if ($first -ne $ManagedMarker) { return 'foreign' }
  if ($have.TrimEnd("`n") -eq $Wanted.TrimEnd("`n")) { return 'same' }
  'update'
}

# One argument as CommandLineToArgvW wants it.
function ConvertTo-WinArg([string]$Arg) {
  if ($Arg -ne '' -and $Arg -notmatch '[\s"]') { return $Arg }
  $sb = New-Object Text.StringBuilder
  [void]$sb.Append('"')
  $bs = 0
  foreach ($c in $Arg.ToCharArray()) {
    if ($c -eq '\') { $bs++; continue }
    if ($c -eq '"') { [void]$sb.Append('\' * ($bs * 2 + 1)); [void]$sb.Append('"'); $bs = 0; continue }
    if ($bs -gt 0) { [void]$sb.Append('\' * $bs); $bs = 0 }
    [void]$sb.Append($c)
  }
  if ($bs -gt 0) { [void]$sb.Append('\' * ($bs * 2)) }
  [void]$sb.Append('"')
  $sb.ToString()
}

# WSLENV with DEVSRV_ENROL added, keeping what is already there.
function Get-WslEnvValue([string]$Current) {
  $parts = @()
  if ($Current) { $parts = @($Current -split ':' | Where-Object { $_ -and ($_ -split '/')[0] -ne 'DEVSRV_ENROL' }) }
  (@($parts) + 'DEVSRV_ENROL') -join ':'
}

# The slug in DEVSRV_ENROL (base64url JSON), or $null when it does not parse.
# Returns nothing else of it.
function Get-EnrolSlug([string]$Enrol) {
  try {
    $s = ($Enrol -replace '\s', '').Replace('-', '+').Replace('_', '/')
    switch ($s.Length % 4) { 2 { $s += '==' } 3 { $s += '=' } 1 { return $null } }
    $o = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($s)) | ConvertFrom-Json
    if ($o.slug -match '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$' -and $o.tskey -and $o.code) { return [string]$o.slug }
  } catch { return $null }
  $null
}

# ---------------------------------------------------------------------------
# wsl.exe
# ---------------------------------------------------------------------------
# Runs wsl.exe with the given arguments. -Stdin is raw bytes (no encoding, no
# added newline); -Env is set on that one process only. Without -Capture the
# child writes to this console.
function Invoke-Wsl([string[]]$Arguments, [byte[]]$Stdin = $null, [hashtable]$ChildEnv = @{}, [switch]$Capture) {
  $psi = New-Object Diagnostics.ProcessStartInfo
  $psi.FileName = (Get-Command wsl.exe).Source
  $psi.Arguments = (($Arguments | ForEach-Object { ConvertTo-WinArg $_ }) -join ' ')
  $psi.UseShellExecute = $false
  $psi.RedirectStandardInput = ($null -ne $Stdin)
  if ($Capture) { $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true }
  foreach ($k in $ChildEnv.Keys) { $psi.EnvironmentVariables[$k] = [string]$ChildEnv[$k] }
  $p = [Diagnostics.Process]::Start($psi)
  if ($null -ne $Stdin) { $p.StandardInput.BaseStream.Write($Stdin, 0, $Stdin.Length); $p.StandardInput.Close() }
  $out = ''; $err = ''
  if ($Capture) { $out = $p.StandardOutput.ReadToEnd(); $err = $p.StandardError.ReadToEnd() }
  $p.WaitForExit()
  [pscustomobject]@{ ExitCode = $p.ExitCode; Out = ($out -replace "`0", ''); Err = ($err -replace "`0", '') }
}

function Invoke-WslRoot([string[]]$Command, [byte[]]$Stdin = $null, [hashtable]$ChildEnv = @{}, [switch]$Capture) {
  Invoke-Wsl -Arguments (@('-d', $DistroName, '-u', 'root', '--exec') + $Command) -Stdin $Stdin -ChildEnv $ChildEnv -Capture:$Capture
}

# ---------------------------------------------------------------------------
# Steps
# ---------------------------------------------------------------------------
function Test-Elevated {
  ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-OsArch {
  if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
}

function Read-Enrol {
  $e = $env:DEVSRV_ENROL
  if (-not $e -and $Resume) {
    Say 'Paste the enrolment value from the console (DEVSRV_ENROL). The input is hidden.'
    $sec = Read-Host -AsSecureString 'DEVSRV_ENROL'
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
    try { $e = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
  }
  Remove-Item Env:DEVSRV_ENROL -ErrorAction SilentlyContinue
  if (-not $e) { Fail 'DEVSRV_ENROL is not set. Use the command the console shows for this server' }
  $e.Trim()
}

function Get-WslFeaturesState {
  @('Microsoft-Windows-Subsystem-Linux', 'VirtualMachinePlatform') | ForEach-Object {
    (Get-WindowsOptionalFeature -Online -FeatureName $_).State.ToString()
  }
}

function Test-WslReady {
  $states = @(Get-WslFeaturesState)
  if (@($states | Where-Object { $_ -ne 'Enabled' }).Count -gt 0) { return $false }
  $r = Invoke-Wsl -Arguments @('--version') -Capture
  $r.ExitCode -eq 0
}

# The RunOnce command: reopen an elevated window that runs SELF with -Resume.
# Encoded, so no path (spaces, apostrophes) can break the quoting.
function Get-ResumeCommand([string]$Self) {
  $q = $Self.Replace("'", "''")
  $dq = [char]34
  $inner = "Start-Process powershell.exe -Verb RunAs -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-NoExit','-File','$dq$q$dq','-Resume')"
  $b64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($inner))
  "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -EncodedCommand $b64"
}

# Registers a RunOnce that reopens an elevated window which runs this script
# again with -Resume; the copies it runs live in the user's own profile folder.
function Register-Resume {
  New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
  $self = Join-Path $WorkDir 'prepare-windows.ps1'
  $linux = Join-Path $WorkDir 'prepare-linux.sh'
  if ($PSCommandPath -ne $self) { Copy-Item -LiteralPath $PSCommandPath -Destination $self -Force }
  $srcLinux = Join-Path $PSScriptRoot 'prepare-linux.sh'
  if ($srcLinux -ne $linux) { Copy-Item -LiteralPath $srcLinux -Destination $linux -Force }
  New-Item -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce' -Force | Out-Null
  Set-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce' -Name 'DevsrvPrepare' -Value (Get-ResumeCommand $self)
}

function Ensure-Wsl {
  if (Test-WslReady) { Say 'WSL is installed'; return $true }
  Say 'installing WSL (wsl --install --no-distribution)'
  $r = Invoke-Wsl -Arguments @('--install', '--no-distribution')
  if (Test-WslReady) { Say 'WSL is installed'; return $true }
  $pending = @(Get-WslFeaturesState | Where-Object { $_ -eq 'EnablePending' }).Count -gt 0
  if ($pending -or $r.ExitCode -eq 3010) { return $false }
  Fail "wsl --install --no-distribution did not leave WSL usable (exit $($r.ExitCode)) and Windows does not report a restart as pending"
}

function Write-WslConfig([string]$Path, [string]$Text) {
  $tmp = "$Path.new"
  [IO.File]::WriteAllText($tmp, (($Text.TrimEnd("`n") -replace "`n", "`r`n") + "`r`n"), (New-Object Text.UTF8Encoding($false)))
  Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Get-DistroNames {
  $r = Invoke-Wsl -Arguments @('--list', '--quiet') -Capture
  @($r.Out -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

function Import-Distro {
  New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
  $file = Join-Path $WorkDir 'ubuntu-24.04-wsl-amd64.wsl'
  $ok = (Test-Path -LiteralPath $file) -and ((Get-FileHash -Algorithm SHA256 -LiteralPath $file).Hash -eq $Pins.RootfsSha256.ToUpper())
  if (-not $ok) {
    Say 'downloading the Ubuntu 24.04 root file system (about 370 MB)'
    $part = "$file.partial"
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $ProgressPreference = 'SilentlyContinue'
    Invoke-WebRequest -UseBasicParsing -Uri $Pins.RootfsUrl -OutFile $part
    $got = (Get-FileHash -Algorithm SHA256 -LiteralPath $part).Hash
    if ($got -ne $Pins.RootfsSha256.ToUpper()) { Remove-Item -LiteralPath $part -Force; Fail "the downloaded root file system has SHA-256 $got, not the pinned one; not importing it" }
    Move-Item -LiteralPath $part -Destination $file -Force
  }
  $dir = Join-Path $WorkDir 'distro'
  New-Item -ItemType Directory -Force -Path $dir | Out-Null
  Say "importing the distro '$DistroName'"
  $r = Invoke-Wsl -Arguments @('--import', $DistroName, $dir, $file, '--version', '2')
  if ($r.ExitCode -ne 0) { Fail "wsl --import failed (exit $($r.ExitCode))" }
}

# /etc/wsl.conf: systemd on, no Windows drives, no Windows programs.
function Ensure-DistroConf {
  $want = Get-DistroWslConf
  $have = (Invoke-WslRoot -Command @('/bin/sh', '-c', 'cat /etc/wsl.conf 2>/dev/null; true') -Capture).Out -replace "`r`n", "`n"
  if ($have.TrimEnd("`n") -ne $want.TrimEnd("`n")) {
    Say 'writing /etc/wsl.conf (systemd, no Windows drives, no Windows interop)'
    $b64 = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes($want))
    $r = Invoke-WslRoot -Command @('/bin/sh', '-c', "printf %s $b64 | base64 -d > /etc/wsl.conf") -Capture
    if ($r.ExitCode -ne 0) { Fail "could not write /etc/wsl.conf: $($r.Err)" }
    [void](Invoke-Wsl -Arguments @('--terminate', $DistroName) -Capture)
  }
  for ($i = 0; $i -lt 60; $i++) {
    $r = Invoke-WslRoot -Command @('/bin/sh', '-c', 'systemctl is-system-running 2>&1; true') -Capture
    if ($r.Out.Trim() -in @('running', 'degraded')) { return }
    Start-Sleep -Seconds 2
  }
  Fail "systemd did not come up in the distro '$DistroName' within 2 minutes"
}

function Invoke-LinuxPrepare([string]$Enrol) {
  $src = Join-Path $PSScriptRoot 'prepare-linux.sh'
  if ($Resume) { $src = Join-Path $WorkDir 'prepare-linux.sh' }
  if (-not (Test-Path -LiteralPath $src)) { Fail "prepare-linux.sh is not next to this script ($src). Download both files, check both hashes, then run again" }
  $bytes = [IO.File]::ReadAllBytes($src)
  if ($bytes -contains 13) { Fail 'prepare-linux.sh has Windows line endings; download it with curl.exe -o (not through an editor or Invoke-WebRequest into a string)' }
  $r = Invoke-WslRoot -Command @('/bin/sh', '-c', 'mkdir -p /root/devsrv-prepare && chmod 0700 /root/devsrv-prepare && cat > /root/devsrv-prepare/prepare-linux.sh && chmod 0700 /root/devsrv-prepare/prepare-linux.sh') -Stdin $bytes -Capture
  if ($r.ExitCode -ne 0) { Fail "could not copy prepare-linux.sh into the distro: $($r.Err)" }
  Say 'running prepare-linux.sh in the distro'
  $childEnv = @{ DEVSRV_ENROL = $Enrol; WSLENV = (Get-WslEnvValue $env:WSLENV) }
  $r = Invoke-WslRoot -Command @('/bin/bash', '/root/devsrv-prepare/prepare-linux.sh') -ChildEnv $childEnv
  $r.ExitCode
}

function Register-Keepalive {
  $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
  $action = New-ScheduledTaskAction -Execute (Get-Command wsl.exe).Source -Argument "-d $DistroName -u root --exec /usr/bin/sleep infinity"
  $triggers = @((New-ScheduledTaskTrigger -AtStartup), (New-ScheduledTaskTrigger -AtLogOn -User $user))
  $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
    -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1)
  if ($TaskLogon -eq 'Password') {
    $sec = Read-Host -AsSecureString "Password of $user (handed to Task Scheduler, which stores it; this script keeps nothing)"
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
    try {
      $plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
      Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $triggers -Settings $settings -User $user -Password $plain -RunLevel Limited -Force | Out-Null
    } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr); $plain = $null }
  } else {
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType S4U -RunLevel Limited
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $triggers -Settings $settings -Principal $principal -Force | Out-Null
  }
  Start-ScheduledTask -TaskName $TaskName
  Start-Sleep -Seconds 5
  $state = (Get-ScheduledTask -TaskName $TaskName).State
  if ($state -ne 'Running') { Fail "the keepalive task '$TaskName' is $state, not Running. Try again with -TaskLogon Password" }
  Say "keepalive task '$TaskName' registered ($TaskLogon) and running"
}

function Main {
  $env:WSL_UTF8 = '1'
  if (-not (Test-Elevated)) { Fail 'run this in an elevated PowerShell (Run as administrator)' }
  $os = Get-CimInstance Win32_OperatingSystem
  $why = Get-WindowsSupport -Build ([int]$os.BuildNumber) -ProductType ([int]$os.ProductType) -Arch (Get-OsArch)
  if ($why) { Fail $why }
  $bad = @(Get-PlaceholderPins $Pins)
  if ($bad.Count -gt 0) { Fail "refusing to run: still a placeholder or empty: $($bad -join ', ')" }
  $totalGB = (Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB
  $mem = Get-SafeMemoryGB -TotalGB $totalGB -Requested $MemoryGB
  $drive = (Split-Path -Qualifier $env:LOCALAPPDATA).TrimEnd(':')
  $freeGB = (Get-PSDrive -Name $drive).Free / 1GB
  if ($freeGB -lt $MinFreeDiskGB) { Fail "drive ${drive}: has $([math]::Round($freeGB, 1)) GB free; at least $MinFreeDiskGB GB are needed (the distro's disk only grows)" }

  $wslconfig = Join-Path $env:USERPROFILE '.wslconfig'
  $wanted = Get-ManagedWslConfig $mem
  $action = Get-WslConfigAction -Path $wslconfig -Wanted $wanted
  if ($action -eq 'foreign') {
    Fail "$wslconfig exists and was not written by this script, so it is left alone. It sets limits for every WSL distro. Merge the [wsl2] values shown in the managed copy (memory=${mem}GB, swap=8GB, vmIdleTimeout=-1, kernelCommandLine=sysctl.vm.compaction_proactiveness=20 sysctl.vm.min_free_kbytes=131072, and autoMemoryReclaim=dropcache under [experimental]) by hand, or move the file away, then run again"
  }

  $enrol = Read-Enrol
  $slug = Get-EnrolSlug $enrol
  if (-not $slug) { Fail 'DEVSRV_ENROL does not hold a valid enrolment (slug, tskey, code). Use the command the console shows' }
  Say "preparing '$slug' on Windows build $($os.BuildNumber), $([math]::Round($totalGB)) GB memory, WSL ceiling ${mem}GB"

  if (-not (Ensure-Wsl)) {
    Register-Resume
    Say 'Windows needs a restart to finish enabling WSL. Restart now. After you sign in again an elevated window opens and asks for the enrolment value once more (nothing secret is kept over the restart; if more than 30 minutes have passed, ask the console for a new command).'
    exit 3010
  }

  if ($action -ne 'same') {
    $running = @((Invoke-Wsl -Arguments @('--list', '--running', '--quiet') -Capture).Out -split "`r?`n" | Where-Object { $_.Trim() })
    Write-WslConfig -Path $wslconfig -Text $wanted
    Say "wrote $wslconfig (memory=${mem}GB, swap=8GB)"
    if ($running.Count -gt 0) { Say 'WSL is already running other distros: the new limits apply at the next `wsl --shutdown`, which this script does not do.' }
  } else { Say "$wslconfig is already the managed copy" }

  if ((Get-DistroNames) -contains $DistroName) { Say "distro '$DistroName' exists" } else { Import-Distro }
  Ensure-DistroConf

  $rc = Invoke-LinuxPrepare -Enrol $enrol
  $enrol = $null
  # 75: the server joined and its updater retries the first release by itself,
  # which it can only do while the distro runs, so the keepalive is still set up.
  if ($rc -ne 0 -and $rc -ne 75) { Fail "prepare-linux.sh in the distro ended with exit $rc; read its output above. Run the console's command again after fixing it (or ask for a new one if the credentials expired)" }

  Register-Keepalive
  if ($rc -eq 75) {
    Say "'$slug' has joined, but its first release did not apply yet; see above. It retries by itself every 15 minutes; nothing needs running again. Check after the next restart of Windows, before anyone signs in, that 'wsl -l -v' shows $DistroName as Running."
    exit 75
  }
  Say "done. '$slug' is prepared; it appears in the console when it first reports. Check after the next restart of Windows, before anyone signs in, that 'wsl -l -v' shows $DistroName as Running."
}

if ($MyInvocation.InvocationName -ne '.') { Main }
