# MiniCluster one-line installer - Windows
# Run as Administrator. Works in Windows PowerShell 5.1 and PowerShell 7.
#
# PowerShell:
#   irm https://raw.githubusercontent.com/innovatekswd/mini-cluster/main/install.ps1 | iex
#
# Command Prompt (cmd.exe), or double-click install.bat:
#   install.bat
#
# Options (environment variables for the one-liner, parameters with -File):
#   $env:MINICLUSTER_VERSION = "1.24.1"   # default: latest release
#   $env:MINICLUSTER_PORT    = "2016"
#   powershell -ExecutionPolicy Bypass -File install.ps1 -Port 9000 -Version 1.24.1
#   powershell -ExecutionPolicy Bypass -File install.ps1 -Uninstall
#
# This file is ASCII on purpose: Windows PowerShell 5.1 reads a script without
# a BOM as ANSI, and non-ASCII characters can turn into stray quote marks.

param(
    [string]$Version    = $env:MINICLUSTER_VERSION,
    [string]$InstallDir = "$env:ProgramFiles\MiniCluster",
    [string]$DataDir    = "$env:ProgramData\MiniCluster",
    [int]   $Port       = 0,
    # Domain,Private | Any | None. Default: Any on Windows Server, Domain,Private elsewhere.
    [string]$FirewallProfile = $env:MINICLUSTER_FIREWALL_PROFILE,
    [switch]$Uninstall
)

# Captured here: inside the script block below $PSBoundParameters is its own.
$PortExplicit = $PSBoundParameters.ContainsKey('Port') -or [bool]$env:MINICLUSTER_PORT

# Everything runs inside a script block so that a failure under `irm | iex`
# ends the install, not the user's PowerShell window (exit would close it).
& {
$ErrorActionPreference = 'Stop'
$GithubRepo  = "innovatekswd/mini-cluster"
$ServiceName = "MiniCluster"
$BinaryName  = "minicluster-api.exe"

if ($Port -le 0) {
    if ($env:MINICLUSTER_PORT) { $Port = [int]$env:MINICLUSTER_PORT } else { $Port = 2016 }
}
if (-not $Uninstall -and $env:MINICLUSTER_UNINSTALL) { $Uninstall = $true }

# Windows Server 2016 / older Windows 10 default to TLS 1.0, which GitHub refuses.
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw "Run this as Administrator (right-click PowerShell or install.bat -> Run as administrator)."
}

# Copy-Item that retries for a while: right after the old process exits, its
# exe can stay locked for a few seconds (image unmapping, antivirus scan).
# Which firewall profiles the inbound rule covers. A server exists to be
# reached, and outside a domain its network is usually "Public", which a
# Domain/Private rule does not cover; a workstation keeps the narrower default.
function Resolve-FirewallProfile([string]$Requested) {
    if ($Requested) { return $Requested }
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
    if ($os -and $os.ProductType -ne 1) { return 'Any' }
    return 'Domain,Private'
}

function Copy-Retry([string]$From, [string]$To) {
    for ($i = 1; ; $i++) {
        try { Copy-Item -Path $From -Destination $To -Force; return }
        catch {
            if ($i -ge 30) { throw }
            Start-Sleep -Seconds 1
        }
    }
}

function Stop-MiniCluster {
    $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if ($svc -and $svc.Status -ne 'Stopped') {
        Stop-Service -Name $ServiceName -Force
        $svc.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(90))
        Write-Host "  - Stopped running service"
    }
    # Releases before 1.25 report Stopped while still flushing; the binary
    # stays locked until the process is gone.
    $exe = Join-Path $InstallDir $BinaryName
    Get-Process -Name 'minicluster-api' -ErrorAction SilentlyContinue |
        Where-Object { $_.Path -eq $exe } |
        ForEach-Object { $_ | Wait-Process -Timeout 60 -ErrorAction SilentlyContinue }
}

# -- Uninstall -----------------------------------------------------------------
if ($Uninstall) {
    Write-Host "Uninstalling MiniCluster..." -ForegroundColor Yellow
    Stop-MiniCluster
    if (Get-Service -Name $ServiceName -ErrorAction SilentlyContinue) {
        sc.exe delete $ServiceName | Out-Null
        Write-Host "  - Service removed"
    }
    $path = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    [Environment]::SetEnvironmentVariable('Path', (($path.Split(';') | Where-Object { $_ -and $_ -ne $InstallDir }) -join ';'), 'Machine')
    Get-NetFirewallRule -DisplayName 'MiniCluster API' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
    if (Test-Path $InstallDir) { Remove-Item $InstallDir -Recurse -Force; Write-Host "  - Files removed: $InstallDir" }
    Write-Host "Done. Data kept at: $DataDir" -ForegroundColor Green
    return
}

# -- Resolve version -----------------------------------------------------------
# Deliberately not api.github.com/repos/.../releases/latest: that endpoint
# shares GitHub's unauthenticated API rate limit (60 req/hour) across every
# installer run from the same IP, so one busy office/VPN egress starves
# everyone behind it with a 403. The releases page redirect isn't API traffic
# and isn't subject to that limit.
if (-not $Version) {
    Write-Host "  - Resolving latest version..."
    $resp = Invoke-WebRequest -Uri "https://github.com/$GithubRepo/releases/latest" -MaximumRedirection 5 -UseBasicParsing
    $final = $null
    if ($resp.BaseResponse.ResponseUri) { $final = $resp.BaseResponse.ResponseUri.AbsoluteUri }             # Windows PowerShell 5.1
    elseif ($resp.BaseResponse.RequestMessage) { $final = $resp.BaseResponse.RequestMessage.RequestUri.AbsoluteUri } # PowerShell 7
    $Version = $final -replace '^.*/releases/tag/v?', ''
    if (-not $Version -or $Version -eq $final) { throw "Could not resolve the latest version from GitHub." }
}
$Version = $Version.TrimStart('v')

# An upgrade keeps the existing config; report the port it really uses.
$existingConfig = Join-Path $InstallDir "config.yaml"
if (-not $PortExplicit -and (Test-Path $existingConfig)) {
    $m = Select-String -Path $existingConfig -Pattern '^port: (\d+)' | Select-Object -First 1
    if ($m) { $Port = [int]$m.Matches[0].Groups[1].Value }
}

Write-Host ""
Write-Host "  MiniCluster installer" -ForegroundColor Cyan
Write-Host "  ---------------------" -ForegroundColor Cyan
Write-Host "  Version    : $Version"
Write-Host "  Install to : $InstallDir"
Write-Host "  Data dir   : $DataDir"
Write-Host "  Port       : $Port"
Write-Host ""

# -- Download ------------------------------------------------------------------
$zipName = "minicluster-${Version}-windows-amd64.zip"
$urls = @(
    "https://github.com/$GithubRepo/releases/download/v${Version}/${zipName}",
    "https://raw.githubusercontent.com/$GithubRepo/main/releases/v${Version}/${zipName}"
)
$tmpDir = Join-Path $env:TEMP "minicluster-install-$([System.Guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $tmpDir | Out-Null
try {
    $zipPath = Join-Path $tmpDir $zipName
    $downloaded = $false
    foreach ($u in $urls) {
        try {
            Write-Host "  - Downloading $u"
            $ProgressPreference = 'SilentlyContinue'  # the progress bar makes 5.1 downloads ~10x slower
            Invoke-WebRequest -Uri $u -OutFile $zipPath -UseBasicParsing
            $downloaded = $true
            break
        } catch {
            Write-Host "    not available there: $($_.Exception.Message)" -ForegroundColor DarkYellow
        }
    }
    if (-not $downloaded) { throw "Could not download $zipName." }

    Write-Host "  - Extracting"
    Expand-Archive -Path $zipPath -DestinationPath $tmpDir -Force
    $stage = Get-ChildItem $tmpDir -Directory | Select-Object -First 1

    # -- Install ---------------------------------------------------------------
    Stop-MiniCluster
    New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
    New-Item -ItemType Directory -Force -Path $DataDir    | Out-Null

    Copy-Retry "$($stage.FullName)\$BinaryName" "$InstallDir\$BinaryName"
    Write-Host "  - API installed: $InstallDir\$BinaryName" -ForegroundColor Green
    if (Test-Path "$($stage.FullName)\mc.exe") {
        Copy-Retry "$($stage.FullName)\mc.exe" "$InstallDir\mc.exe"
        Write-Host "  - CLI installed: $InstallDir\mc.exe" -ForegroundColor Green
    }

    $configDest = Join-Path $InstallDir "config.yaml"
    if (-not (Test-Path $configDest) -and (Test-Path "$($stage.FullName)\config.yaml")) {
        (Get-Content "$($stage.FullName)\config.yaml") `
            -replace '^port: \d+', "port: $Port" `
            -replace 'data_dir: ""', "data_dir: `"$($DataDir.Replace('\','\\'))`"" |
            Set-Content $configDest
        Write-Host "  - Config written: $configDest" -ForegroundColor Green
    } elseif ($PortExplicit) {
        (Get-Content $configDest) -replace '^port: \d+', "port: $Port" | Set-Content $configDest
        Write-Host "  - Config port set to $Port" -ForegroundColor Green
    } else {
        $m = Select-String -Path $configDest -Pattern '^port: (\d+)' | Select-Object -First 1
        if ($m) { $Port = [int]$m.Matches[0].Groups[1].Value }
        Write-Host "  - Config kept (port $Port): $configDest"
    }
} finally {
    Remove-Item $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
}

# -- PATH ----------------------------------------------------------------------
$syspath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
if (($syspath.Split(';')) -notcontains $InstallDir) {
    [Environment]::SetEnvironmentVariable('Path', "$syspath;$InstallDir", 'Machine')
    Write-Host "  - Added to PATH: $InstallDir" -ForegroundColor Green
}

# -- Windows Service -----------------------------------------------------------
$bin = "`"$InstallDir\$BinaryName`""
if (Get-Service -Name $ServiceName -ErrorAction SilentlyContinue) {
    sc.exe config $ServiceName binpath= $bin | Out-Null
} else {
    sc.exe create $ServiceName binpath= $bin start= auto obj= LocalSystem DisplayName= "MiniCluster API" | Out-Null
    sc.exe description $ServiceName "MiniCluster lightweight process management platform" | Out-Null
    Write-Host "  - Service registered: $ServiceName" -ForegroundColor Green
}
# Restart on crash: 5 s, 5 s, then 30 s; the failure count resets daily.
sc.exe failure $ServiceName reset= 86400 actions= restart/5000/restart/5000/restart/30000 | Out-Null
sc.exe failureflag $ServiceName 1 | Out-Null

$fwProfile = Resolve-FirewallProfile $FirewallProfile
if ($fwProfile -eq 'None') {
    Write-Host "  - Firewall rule skipped (-FirewallProfile None)"
} else {
    $profiles = $fwProfile -split ','
    $rule = Get-NetFirewallRule -DisplayName 'MiniCluster API' -ErrorAction SilentlyContinue
    if (-not $rule) {
        New-NetFirewallRule -DisplayName 'MiniCluster API' -Direction Inbound -Protocol TCP `
            -LocalPort $Port -Action Allow -Profile $profiles | Out-Null
        Write-Host "  - Firewall rule added: TCP $Port ($fwProfile)" -ForegroundColor Green
    } else {
        # Keep the rule on the port and profiles actually configured.
        $rule | Set-NetFirewallRule -Profile $profiles
        $rule | Get-NetFirewallPortFilter | Set-NetFirewallPortFilter -LocalPort $Port
    }
    if ($fwProfile -ne 'Any') {
        $public = Get-NetConnectionProfile -ErrorAction SilentlyContinue | Where-Object { $_.NetworkCategory -eq 'Public' }
        if ($public) {
            Write-Host "  - Note: this machine's network is 'Public', which the rule does not cover." -ForegroundColor Yellow
            Write-Host "  -       For access from other machines re-run with -FirewallProfile Any" -ForegroundColor Yellow
        }
    }
}

Start-Service -Name $ServiceName
Write-Host "  - Service started" -ForegroundColor Green

Write-Host ""
Write-Host "  MiniCluster installed." -ForegroundColor Green
Write-Host "  Open      : http://localhost:$Port   (new install: sign in as admin / admin)"
Write-Host "  CLI       : mc login --server http://localhost:$Port"
Write-Host "  Logs      : Get-Content '$DataDir\logs\minicluster-api.log' -Tail 50 -Wait"
Write-Host "  Service   : Get-Service $ServiceName | Start-Service | Stop-Service"
Write-Host "  Uninstall : install.bat -Uninstall   (or `$env:MINICLUSTER_UNINSTALL=1 before the one-liner)"
Write-Host ""
}
