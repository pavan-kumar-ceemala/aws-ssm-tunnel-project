#!/bin/bash
set -e

AWS_REGION="${AWS_REGION:-$(curl -s http://169.254.169.254/latest/meta-data/placement/region)}"
INSTANCE_NAME="${INSTANCE_NAME:-EKS-Jumpbox-$(hostname)}"
SSM_ROLE="${SSM_ROLE:-SSMServiceRoleForPods}"

cleanup() {
  echo "Cleaning up SSM registration..."
  if [ -f /var/lib/amazon/ssm/registration ]; then
    MANAGED_ID=$(jq -r '.ManagedInstanceID' /var/lib/amazon/ssm/registration 2>/dev/null || true)
    if [ -n "$MANAGED_ID" ] && [ "$MANAGED_ID" != "null" ]; then
      aws ssm deregister-managed-instance --instance-id "$MANAGED_ID" --region "$AWS_REGION" 2>/dev/null || true
    fi
  fi
  if [ -n "$ACTIVATION_ID" ]; then
    aws ssm delete-activation --activation-id "$ACTIVATION_ID" --region "$AWS_REGION" 2>/dev/null || true
  fi
  echo "Cleanup complete."
}
trap cleanup EXIT SIGTERM SIGINT

ACTIVATION=$(aws ssm create-activation \
  --default-instance-name "$INSTANCE_NAME" \
  --iam-role "$SSM_ROLE" \
  --registration-limit 1 \
  --region "$AWS_REGION" \
  --output json)

SSM_CODE=$(echo "$ACTIVATION" | jq -r '.ActivationCode')
ACTIVATION_ID=$(echo "$ACTIVATION" | jq -r '.ActivationId')

amazon-ssm-agent -register -code "$SSM_CODE" -id "$ACTIVATION_ID" -region "$AWS_REGION"
amazon-ssm-agent
