# =============================================================================
# EKS SSM Tunnel - One-Click Windows Setup
# Run: Right-click -> "Run with PowerShell" OR:
#      powershell -ExecutionPolicy Bypass -File install.ps1
# =============================================================================

# Self-elevate on Windows only
if ($IsWindows -and
    -not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Start-Process powershell "-ExecutionPolicy Bypass -File `"$PSCommandPath`"" -Verb RunAs
    exit
}

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $ScriptDir

# On Mac/Linux, pwsh doesn't inherit the shell PATH -- add Homebrew locations
if (-not $IsWindows) {
    $env:PATH = "/usr/local/bin:/opt/homebrew/bin:/opt/homebrew/sbin:" + $env:PATH
}

# $env:USERPROFILE is Windows-only; use $HOME on Mac/Linux
$HomeDir = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }

function ok($msg)   { Write-Host "  OK  $msg" -ForegroundColor Green }
function warn($msg) { Write-Host "  W   $msg" -ForegroundColor Yellow }
function info($msg) { Write-Host "  ->  $msg" -ForegroundColor Cyan }
function hdr($msg)  { Write-Host "`n$msg" -ForegroundColor White }
function err($msg)  { Write-Host "  ERR $msg" -ForegroundColor Red; Read-Host "Press Enter to exit"; exit 1 }

Write-Host ""
Write-Host "==========================================" -ForegroundColor Cyan
Write-Host "  EKS SSM Tunnel -- Windows Setup         " -ForegroundColor Cyan
Write-Host "==========================================" -ForegroundColor Cyan
Write-Host ""

# --- 1. Check winget ---
hdr "1/5  Checking package manager..."
$hasWinget = $null -ne (Get-Command winget -ErrorAction SilentlyContinue)
$hasChoco  = $null -ne (Get-Command choco  -ErrorAction SilentlyContinue)

if ($IsWindows) {
    if ($hasWinget) { ok "winget available" }
    elseif ($hasChoco) { ok "Chocolatey available" }
    else {
        warn "Neither winget nor Chocolatey found."
        warn "Install winget (App Installer from Microsoft Store) or Chocolatey (https://chocolatey.org)"
        Read-Host "Press Enter after installing a package manager, then re-run this script"
        exit 1
    }
} else {
    warn "Not running on Windows -- skipping package manager check"
}

# --- 2. Install dependencies ---
hdr "2/5  Installing dependencies..."

function Install-Tool($name, $wingetId, $chocoId) {
    if (Get-Command $name -ErrorAction SilentlyContinue) {
        ok "$name already installed"
        return
    }
    info "Installing $name..."
    if ($hasWinget) {
        winget install --id $wingetId --silent --accept-package-agreements --accept-source-agreements 2>$null | Out-Null
    } elseif ($hasChoco) {
        choco install $chocoId -y 2>$null | Out-Null
    }
    if (Get-Command $name -ErrorAction SilentlyContinue) { ok "$name installed" }
    else { warn "$name could not be installed automatically -- install it manually" }
}

Install-Tool "aws"                     "Amazon.AWSCLI"          "awscli"
Install-Tool "yq"                      "MikeFarah.yq"           "yq"
Install-Tool "jq"                      "jqlang.jq"              "jq"

# Session Manager Plugin — MSI-based, install directly
if (-not (Get-Command session-manager-plugin -ErrorAction SilentlyContinue)) {
    info "Installing AWS Session Manager Plugin..."
    $smpUrl = "https://s3.amazonaws.com/session-manager-downloads/plugin/latest/windows/SessionManagerPluginSetup.exe"
    $smpPath = "$env:TEMP\SessionManagerPluginSetup.exe"

    # Use bundled installer if present in repo
    $bundled = Join-Path $ScriptDir "..\windows\SessionManagerPluginSetup.exe"
    if (Test-Path $bundled) {
        $smpPath = $bundled
        info "Using bundled installer..."
    } else {
        info "Downloading from AWS..."
        Invoke-WebRequest -Uri $smpUrl -OutFile $smpPath -UseBasicParsing
    }
    Start-Process -FilePath $smpPath -ArgumentList "/S" -Wait
    if (Get-Command session-manager-plugin -ErrorAction SilentlyContinue) { ok "Session Manager Plugin installed" }
    else { warn "Session Manager Plugin install may need a PATH refresh — restart terminal if issues occur" }
}

# Refresh PATH so newly installed tools are visible
$env:PATH = [System.Environment]::GetEnvironmentVariable('PATH', 'Machine') + ";" +
            [System.Environment]::GetEnvironmentVariable('PATH', 'User')

# Verify
$missing = $false
foreach ($bin in @("aws","yq","jq","session-manager-plugin")) {
    if (Get-Command $bin -ErrorAction SilentlyContinue) {
        ok "$bin found"
    } else {
        warn "$bin not found on PATH — you may need to restart your terminal"
        $missing = $true
    }
}

# --- 3. AWS SSO Setup ---
hdr "3/5  AWS SSO setup..."
$awsConfig = Join-Path $HomeDir ".aws/config"
New-Item -ItemType Directory -Path (Join-Path $HomeDir ".aws") -Force | Out-Null
$ssoSessionName = "my-sso-session"

$configContent = if (Test-Path $awsConfig) { Get-Content $awsConfig -Raw } else { "" }

if ($configContent -match [regex]::Escape("[sso-session $ssoSessionName]")) {
    ok "SSO session '$ssoSessionName' already configured"
    info "Refreshing SSO login..."
    aws sso login --sso-session $ssoSessionName 2>$null
} else {
    $ssoUrl    = Read-Host "  SSO Start URL [e.g. https://d-xxxxxxxxxx.awsapps.com/start]"
    $ssoUrl    = if ($ssoUrl) { $ssoUrl } else { "https://d-xxxxxxxxxx.awsapps.com/start" }
    $ssoRegion = Read-Host "  SSO Region [eu-central-1]"
    $ssoRegion = if ($ssoRegion) { $ssoRegion } else { "eu-central-1" }
    $defRegion = Read-Host "  Default profile region [eu-central-1]"
    $defRegion = if ($defRegion) { $defRegion } else { "eu-central-1" }

    Add-Content $awsConfig @"

[sso-session $ssoSessionName]
sso_start_url = $ssoUrl
sso_region = $ssoRegion
sso_registration_scopes = sso:account:access
"@
    ok "SSO session configured"
    info "Logging in via browser..."
    aws sso login --sso-session $ssoSessionName
}

# --- 4. Auto-generate AWS profiles ---
hdr "4/5  Generating AWS profiles from accessible accounts..."

$token = $null
$cacheDir = Join-Path $HomeDir ".aws/sso/cache"
if (Test-Path $cacheDir) {
    foreach ($f in (Get-ChildItem $cacheDir -Filter "*.json" | Sort-Object LastWriteTime -Descending)) {
        $t = (Get-Content $f.FullName -Raw | ConvertFrom-Json -ErrorAction SilentlyContinue).accessToken
        if ($t) { $token = $t; break }
    }
}

if (-not $token) {
    warn "Could not read SSO token -- skipping auto-profile generation"
    warn "Run: aws sso login --sso-session $ssoSessionName"
} else {
    $ssoRegionCfg = (Select-String "sso_region\s*=\s*(.+)" $awsConfig | Select-Object -First 1).Matches.Groups[1].Value.Trim()
    $accountsJson = aws sso list-accounts --access-token $token --region $ssoRegionCfg --output json | ConvertFrom-Json
    $count = 0
    foreach ($acct in $accountsJson.accountList) {
        $acctName = ($acct.accountName -replace ' ', '-').ToLower()
        $roles = (aws sso list-account-roles --account-id $acct.accountId --access-token $token --region $ssoRegionCfg --output json | ConvertFrom-Json).roleList
        foreach ($role in $roles) {
            $profileName = "$acctName-$($role.roleName)"
            if ($configContent -notmatch [regex]::Escape("[profile $profileName]")) {
                Add-Content $awsConfig @"

[profile $profileName]
sso_session = $ssoSessionName
sso_account_id = $($acct.accountId)
sso_role_name = $($role.roleName)
region = $defRegion
output = json
"@
                info "Created profile: $profileName"
                $count++
            }
        }
    }
    ok "$count new AWS profiles created"
}

# --- 5. Verify access (user picks profile) ---
hdr "5/5  Verifying EKS SSM tunnel access..."

$allProfiles = (Select-String "^\[profile (.+)\]" $awsConfig | ForEach-Object { $_.Matches.Groups[1].Value })

if ($allProfiles.Count -eq 0) {
    warn "No profiles found -- skipping access check"
} else {
    Write-Host ""
    Write-Host "  Available AWS profiles:"
    for ($i = 0; $i -lt $allProfiles.Count; $i++) {
        Write-Host "    [$($i+1)] $($allProfiles[$i])"
    }
    Write-Host "    [s] Skip"
    Write-Host ""
    $sel = Read-Host "  Select the profile for the tunnel (devops account)"

    if ($sel -match '^\d+$' -and [int]$sel -ge 1 -and [int]$sel -le $allProfiles.Count) {
        $chosenProfile = $allProfiles[[int]$sel - 1]
        info "Using profile: $chosenProfile"
        $lambdaCheck = aws lambda get-function --function-name ssm-pod-manager --profile $chosenProfile --region eu-central-1 2>&1
        if ($lambdaCheck -match "Configuration") {
            ok "EKSSSMTunnelDeveloperPolicy: access confirmed"
        } elseif ($lambdaCheck -match "AccessDenied|not authorized") {
            warn "EKSSSMTunnelDeveloperPolicy not attached -- contact DevOps"
        } else {
            warn "Could not verify -- SSO session may be expired"
            warn "Run: aws sso login --profile $chosenProfile"
        }
    } else {
        warn "Skipping access check"
        $chosenProfile = "<your-devops-profile>"
    }
}

# --- Done ---
Write-Host ""
Write-Host "==========================================" -ForegroundColor Green
Write-Host "  Setup complete!                         " -ForegroundColor Green
Write-Host "==========================================" -ForegroundColor Green
Write-Host ""
Write-Host "  Start the EKS SSM tunnel with:"
Write-Host "  powershell -ExecutionPolicy Bypass -File start-eks-ssm-session.ps1 -Profile $chosenProfile" -ForegroundColor White
Write-Host ""
Read-Host "Press Enter to close"
