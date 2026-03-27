# EKS SSM Tunnel — Windows User Guide

This directory contains the tools for Windows users to set up and run the EKS SSM tunnel using PowerShell.

## 🚀 Quick Start

### 1. Execution Policy
Before running the scripts, you may need to allow local PowerShell script execution:

```powershell
Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy Bypass
```

### 2. Installation
Right-click on `install.ps1` and select **"Run with PowerShell"** or execute from a terminal:

```powershell
.\install.ps1
```

The installer will set up dependencies (AWS CLI, Plugin, `yq`, `jq`) via `winget` or `Chocolatey` and configure your AWS SSO profiles.

### 3. Start a Session
Run the session script to provision an ephemeral SSM pod in EKS and start port-forwarding:

```powershell
.\start-eks-ssm-session.ps1 --profile <your-profile>
```

### 4. Cleanup
To remove the tools and clear your AWS SSO config:

```powershell
.\uninstall.ps1
```

## 📖 Features
- **Interactive Service Selection**: Choose services from the common `..\services.yaml`.
- **Automatic SSO Login**: Refreshes your session if it expires.
- **Port-Forwarding**: Securely access private EKS/AWS services via local ports.
