# EKS SSM Tunnel — Mac & Linux User Guide

This directory contains the tools for macOS and Linux users to set up and run the EKS SSM tunnel.

## 🚀 Quick Start

### 1. Installation
Run the one-button installer to set up dependencies (AWS CLI, Session Manager Plugin, `yq`, `jq`) and configure your AWS SSO profiles:

```bash
./install.sh
```

### 2. Start a Session
Run the session script to provision an ephemeral SSM pod in EKS and start port-forwarding:

```bash
./start-eks-ssm-session.sh --profile <your-profile>
```

### 3. Cleanup
To remove the tools and clear your AWS SSO cache/config:

```bash
./uninstall.sh
```

## 🛠 Prerequisites
- **Homebrew** (on macOS) is recommended for automatic dependency installation.
- On Linux, the script will attempt to install dependencies via `apt` or `yum`.

## 📖 Features
- **Interactive Service Selection**: Choose specific services from `../services.yaml`.
- **Automatic SSO Login**: Refreshes your session if it expires.
- **Port-Forwarding**: Securely access private EKS/AWS services via local ports.
