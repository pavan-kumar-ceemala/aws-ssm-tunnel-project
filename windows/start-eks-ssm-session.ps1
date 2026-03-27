# Windows only. For Mac/Linux use start-eks-ssm-session.sh
# Requires: AWS CLI v2, Session Manager Plugin, jq, yq (winget/choco)
# Run: powershell -ExecutionPolicy Bypass -File start-eks-ssm-session.ps1 [-Profile <name>] [-Services <list>] [-Ttl <secs>]

param(
    [string]$Profile  = "",
    [string]$Services = "",
    [int]   $Ttl      = 0,
    [string]$Region   = "",
    [switch]$Help
)

$ScriptDir      = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $ScriptDir

$ConfigFile     = "..\services.yaml"
$LambdaFunction = if ($env:SSM_LAMBDA)  { $env:SSM_LAMBDA }  else { "ssm-pod-manager" }
$SessionTTL     = if ($Ttl -gt 0)       { $Ttl }             elseif ($env:SESSION_TTL) { [int]$env:SESSION_TTL } else { 3600 }
$PollInterval   = 5
$PollTimeout    = 120
$HostsFile      = "C:\Windows\System32\drivers\etc\hosts"

# --- Usage / help ---
function Show-Usage {
    Write-Host ""
    Write-Host "Usage: start-eks-ssm-session.ps1 [OPTIONS]" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "Options:"
    Write-Host "  -Profile  <name>    AWS profile name (from ~/.aws/config)"
    Write-Host "  -Services <list>    Services: number(s) e.g. 1,3 or 'a' for all"
    Write-Host "  -Ttl      <secs>    Session TTL in seconds (default: 3600)"
    Write-Host "  -Region   <region>  AWS region (default: from profile or eu-central-1)"
    Write-Host "  -Help               Show this help"
    Write-Host ""
    Write-Host "Environment variables:"
    Write-Host "  SSM_LAMBDA    Lambda function name (default: ssm-pod-manager)"
    Write-Host "  SESSION_TTL   Default TTL in seconds"
    Write-Host "  AWS_REGION    Override region"
    Write-Host ""
    Write-Host "Examples:"
    Write-Host "  .\start-eks-ssm-session.ps1 -Profile my-devops-profile"
    Write-Host "  .\start-eks-ssm-session.ps1 -Profile my-devops-profile -Services a"
    Write-Host "  .\start-eks-ssm-session.ps1 -Profile my-devops-profile -Services 1,3 -Ttl 7200"
    Write-Host ""
    exit 0
}

if ($Help) { Show-Usage }

Write-Host "==========================================" -ForegroundColor Cyan
Write-Host "  EKS SSM Tunnel — On-Demand Session"      -ForegroundColor Cyan
Write-Host "==========================================" -ForegroundColor Cyan

# --- Helpers ---
function Kill-Port($port) {
    $pids = (netstat -ano 2>$null | Select-String ":$port\s" | Select-String "LISTENING") |
        ForEach-Object { ($_ -split '\s+')[-1] } | Sort-Object -Unique
    foreach ($p in $pids) {
        if ($p -and $p -ne "0") { taskkill /F /PID $p 2>$null | Out-Null }
    }
}

function Add-HostEntry($hostname) {
    $content = Get-Content $HostsFile -ErrorAction SilentlyContinue
    if ($content -match [regex]::Escape($hostname)) { return }
    try {
        Add-Content -Path $HostsFile -Value "127.0.0.1 $hostname" -ErrorAction Stop
    } catch {
        Write-Warning "Run as Administrator to add '$hostname' to hosts file."
    }
}

function Invoke-Lambda($action) {
    $payload = @{ action = $action; username = $Username; region = $AwsRegion }
    if ($action -eq "create") { $payload.session_ttl = $SessionTTL }
    $payloadJson = $payload | ConvertTo-Json -Compress
    $payloadFile = "lambda_payload_$PID.json"
    $outFile     = "lambda_out_$PID.json"
    $payloadJson | Set-Content -Path $payloadFile -Encoding UTF8
    aws lambda invoke --function-name $LambdaFunction `
        --payload "fileb://$payloadFile" `
        --cli-binary-format raw-in-base64-out `
        --region $AwsRegion $outFile 2>$null | Out-Null
    $result = if (Test-Path $outFile) { Get-Content $outFile -Raw } else { $null }
    Remove-Item $payloadFile, $outFile -Force -ErrorAction SilentlyContinue
    return $result
}

# ============================================================
# Gather all inputs upfront before any AWS calls
# ============================================================

# -- Profile --
if (-not $Profile) {
    Write-Host ""
    # Show available profiles from ~/.aws/config
    $awsConfig = Join-Path $env:USERPROFILE ".aws\config"
    if (Test-Path $awsConfig) {
        Write-Host "Available AWS profiles:" -ForegroundColor Yellow
        $i = 1
        Get-Content $awsConfig | Where-Object { $_ -match '^\[profile ' } | ForEach-Object {
            $name = $_ -replace '^\[profile ', '' -replace '\]', ''
            Write-Host "  [$i] $name"
            $i++
        }
        Write-Host ""
    }
    $Profile = Read-Host "Enter AWS profile name"
    if (-not $Profile) {
        Write-Host "❌ Profile is required. Use -Profile <name> or enter it when prompted." -ForegroundColor Red
        Write-Host "   Run '.\start-eks-ssm-session.ps1 -Help' for usage."
        exit 1
    }
}

# -- Region --
if (-not $Region) {
    $Region = if ($env:AWS_REGION) { $env:AWS_REGION } else {
        $r = aws configure get region --profile $Profile 2>$null
        if ($r) { $r } else { "eu-central-1" }
    }
}
$AwsRegion = $Region
$env:AWS_REGION = $AwsRegion

# -- TTL validation --
if ($SessionTTL -le 0) {
    Write-Host "❌ Invalid TTL. Must be a positive number in seconds." -ForegroundColor Red; exit 1
}

# ============================================================
# Auth
# ============================================================
$env:AWS_PROFILE = $Profile
aws sts get-caller-identity 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) {
    Write-Host "⚠️  SSO session expired. Logging in..." -ForegroundColor Yellow
    aws sso login --profile $Profile
    if ($LASTEXITCODE -ne 0) { Write-Host "❌ Login failed." -ForegroundColor Red; exit 1 }
}

# --- Resolve username ---
$CallerArn = aws sts get-caller-identity --query "Arn" --output text 2>$null
if (-not $CallerArn) { Write-Host "❌ Auth failed." -ForegroundColor Red; exit 1 }
$Username = ($CallerArn -split "/")[-1] -replace '\.', '-' | ForEach-Object { $_.ToLower() }
Write-Host "👤 $Username | 🌍 $AwsRegion" -ForegroundColor Green

# --- Service selection ---
$AllServices = (yq e '.services | keys | .[]' $ConfigFile 2>$null) | Where-Object { $_ }
if (-not $AllServices) { Write-Host "No services in $ConfigFile"; exit 1 }

if ($Services) {
    $selection = $Services
} else {
    Write-Host ""
    Write-Host "Available services:" -ForegroundColor Yellow
    for ($i = 0; $i -lt $AllServices.Count; $i++) {
        $S = $AllServices[$i]
        $H = yq e ".services.`"$S`".hostname"   $ConfigFile
        $R = yq e ".services.`"$S`".port"        $ConfigFile
        $L = yq e ".services.`"$S`".local_port"  $ConfigFile
        $scheme = if ($R -eq "443") { "https" } else { "tcp" }
        Write-Host "  [$($i+1)] $S -> ${scheme}://${H}:${L}"
    }
    Write-Host "  [a] All  [q] Quit"
    $selection = Read-Host "Select"
    if ($selection -eq "q") { exit 0 }
}

$SelectedServices = @()
if ($selection -eq "a" -or $selection -eq "A") {
    $SelectedServices = $AllServices
} else {
    foreach ($n in ($selection -split ",")) {
        $n = $n.Trim()
        if ($n -match "^\d+$") {
            $idx = [int]$n - 1
            if ($idx -ge 0 -and $idx -lt $AllServices.Count) {
                $SelectedServices += $AllServices[$idx]
            }
        }
    }
}
if ($SelectedServices.Count -eq 0) { Write-Host "No services selected."; exit 1 }
Write-Host "Selected: $($SelectedServices -join ', ')"

# --- Kill existing port processes ---
foreach ($S in $SelectedServices) {
    $P = yq e ".services.`"$S`".local_port" $ConfigFile
    Kill-Port $P
}

# --- Request pod via Lambda ---
Write-Host ""
Write-Host "🚀 Requesting SSM pod..." -ForegroundColor Cyan
$lambdaResponse = Invoke-Lambda "create"
$instanceName = ($lambdaResponse | ConvertFrom-Json -ErrorAction SilentlyContinue).body.instance_name
if (-not $instanceName) {
    try { $instanceName = ($lambdaResponse | ConvertFrom-Json).body | ConvertFrom-Json | Select-Object -ExpandProperty instance_name } catch {}
}
if (-not $instanceName) { Write-Host "❌ Failed to create pod." -ForegroundColor Red; exit 1 }

# --- Wait for pod to register ---
Write-Host "⏳ Waiting for $instanceName..."
$elapsed = 0; $jumpboxId = $null
while ($elapsed -lt $PollTimeout) {
    $jumpboxId = aws ssm describe-instance-information `
        --filters "Key=ResourceType,Values=ManagedInstance" `
        --query "InstanceInformationList[?contains(Name,'$instanceName') && PingStatus=='Online'].InstanceId | [0]" `
        --output text --region $AwsRegion 2>$null
    if ($jumpboxId -and $jumpboxId -ne "None" -and $jumpboxId -ne "null") {
        Write-Host "✅ Online: $jumpboxId" -ForegroundColor Green; break
    }
    Start-Sleep $PollInterval; $elapsed += $PollInterval
    Write-Host "  ${elapsed}s / ${PollTimeout}s..."
}
if (-not $jumpboxId -or $jumpboxId -eq "None") {
    Write-Host "❌ Timeout. Cleaning up..." -ForegroundColor Red
    Invoke-Lambda "delete" | Out-Null; exit 1
}

# --- Cleanup on Ctrl+C / exit ---
$cleanupBlock = {
    Write-Host ""
    Write-Host "🛑 Cleaning up..." -ForegroundColor Yellow
    # Close the pod shell window
    if ($script:shellProcess -and -not $script:shellProcess.HasExited) {
        Stop-Process -Id $script:shellProcess.Id -Force -ErrorAction SilentlyContinue
    }
    foreach ($S in $SelectedServices) {
        $P = yq e ".services.`"$S`".local_port" $ConfigFile
        Kill-Port $P
    }
    Invoke-Lambda "delete" | Out-Null
    Write-Host "✅ Pod terminated. Session ended." -ForegroundColor Green
}
$null = Register-EngineEvent -SourceIdentifier PowerShell.Exiting -Action $cleanupBlock

# --- Add /etc/hosts entries ---
foreach ($S in $SelectedServices) {
    $H = yq e ".services.`"$S`".hostname" $ConfigFile
    Add-HostEntry $H
}

# --- Start tunnels ---
Write-Host ""
Write-Host "🚀 Starting tunnels..." -ForegroundColor Cyan
$urls = @()
$tunnelJobs = @()
foreach ($S in $SelectedServices) {
    $H = yq e ".services.`"$S`".hostname"   $ConfigFile
    $R = yq e ".services.`"$S`".port"        $ConfigFile
    $L = yq e ".services.`"$S`".local_port"  $ConfigFile
    $params = "{`"host`":[`"$H`"],`"portNumber`":[`"$R`"],`"localPortNumber`":[`"$L`"]}"
    $job = Start-Job -ScriptBlock {
        param($jid, $params, $region, $profile)
        $env:AWS_PROFILE = $profile
        aws ssm start-session --target $jid `
            --document-name AWS-StartPortForwardingSessionToRemoteHost `
            --parameters $params --region $region 2>$null
    } -ArgumentList $jumpboxId, $params, $AwsRegion, $Profile
    $tunnelJobs += $job
    $scheme = if ($R -eq "443") { "https" } else { "http" }
    $url = "${scheme}://${H}:${L}"
    $urls += $url
    Write-Host "  ✅ $S -> $url" -ForegroundColor Green
}

Start-Sleep 4
foreach ($u in $urls) { Start-Process $u 2>$null }

# --- Open interactive shell on the pod ---
Write-Host ""
Write-Host "🖥️  Opening shell on pod..." -ForegroundColor Cyan
# Use explicit --profile flag — env var can be overridden by Windows profile scripts
$shellCmd = "aws ssm start-session --target $jumpboxId --region $AwsRegion --profile $Profile"
$shellHeader = @"
echo ==========================================
echo   EKS SSM Pod Shell
echo ==========================================
echo   Pod:     $jumpboxId
echo   Profile: $Profile
echo   Region:  $AwsRegion
echo ==========================================
echo.
$shellCmd
if ERRORLEVEL 1 (
    echo.
    echo Session ended with an error. Press any key to close...
    pause
)
"@
$shellScriptPath = "$env:TEMP\ssm_shell_$PID.cmd"
$shellHeader | Set-Content -Path $shellScriptPath -Encoding ASCII
$script:shellProcess = Start-Process -FilePath "cmd.exe" `
    -ArgumentList "/k `"$shellScriptPath`"" `
    -WindowStyle Normal `
    -PassThru

# --- Keep-alive loop ---
$keepAliveJob = Start-Job -ScriptBlock {
    param($services, $config)
    while ($true) {
        foreach ($S in $services) {
            $P = yq e ".services.`"$S`".local_port" $config
            try {
                $c = [System.Net.Sockets.TcpClient]::new("127.0.0.1", [int]$P)
                $c.Close()
            } catch {}
        }
        Start-Sleep 120
    }
} -ArgumentList $SelectedServices, $ConfigFile

Write-Host ""
Write-Host "==========================================" -ForegroundColor Cyan
Write-Host "🟢 Tunnels active | $Username | $jumpboxId" -ForegroundColor Green
Write-Host "   TTL: $([int]($SessionTTL/60))min | Press Ctrl+C to stop" -ForegroundColor Green
Write-Host "==========================================" -ForegroundColor Cyan

try {
    Start-Sleep $SessionTTL
} finally {
    & $cleanupBlock
    Stop-Job  $keepAliveJob, $tunnelJobs -ErrorAction SilentlyContinue
    Remove-Job $keepAliveJob, $tunnelJobs -ErrorAction SilentlyContinue
    if (Test-Path $shellScriptPath) { Remove-Item $shellScriptPath -Force -ErrorAction SilentlyContinue }
}
Write-Host "⏰ TTL reached."
