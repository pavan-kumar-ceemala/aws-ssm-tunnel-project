# EKS SSM Tunnel — Open Source Project

This project provides a secure, on-demand, and ephemeral way to tunnel into private AWS and EKS services using AWS Systems Manager (SSM) and Kubernetes.

## 🏗 Project Structure

The project is divided into platform-specific tools and common infrastructure:

```bash
.
├── mac/                    # macOS & Linux tools (install.sh, session.sh)
├── windows/                # Windows PowerShell tools (install.ps1, session.ps1)
├── docker/                 # SSM Agent container image (Infrastructure)
├── services.yaml           # Common service & port definitions
└── ssm_pod_manager.py      # AWS Lambda function for pod management
```

## 🛠 Infrastructure Setup (Admins Only)

Before users can use the tunnel, the following backend components must be deployed:

1. **SSM Agent Image**: Build and push the image in `docker/` to your Private ECR.
2. **Lambda Function**: Deploy `ssm_pod_manager.py` as an AWS Lambda function.
3. **IAM Roles**:
   - **Pod Role**: `SSMServiceRoleForPods` (allows pods to register with SSM).
   - **User Policy**: `EKSSSMTunnelDeveloperPolicy` (allows users to invoke the Lambda and start SSM sessions).

## 🚀 User Guides

Refer to the platform-specific guides to get started:

- [**macOS & Linux Guide**](./mac/README.md)
- [**Windows Guide**](./windows/README.md)

## 📖 Signaling & Significance

This project solves the "Jumpbox problem" by replacing persistent, high-maintenance bastion hosts with **ephemeral Kubernetes pods**. 

- **Secure**: No open ingress ports; all traffic is over encrypted SSM tunnels.
- **Cost-Effective**: Pods are created on-demand and auto-delete after the session TTL.
- **Audit-able**: Every session is logged via AWS Systems Manager Session Manager.
- **Cross-Platform**: Parity between Mac, Linux, and Windows for a consistent developer experience.

## 📄 License

This project is licensed under the Apache 2.0 License - see the [LICENSE](LICENSE) file for details.
