#!/bin/bash
# =============================================================================
# EKS SSM Tunnel - One-Command Mac/Linux Setup
# Usage: curl -fsSL <url>/install.sh | bash
#   OR:  ./install.sh
# =============================================================================
set -e

BOLD='\033[1m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
CYAN='\033[0;36m'
NC='\033[0m' # No Color

ok()   { echo -e "${GREEN}  ✅ $1${NC}"; }
warn() { echo -e "${YELLOW}  ⚠️  $1${NC}"; }
err()  { echo -e "${RED}  ❌ $1${NC}"; exit 1; }
info() { echo -e "${CYAN}  ➜  $1${NC}"; }
hdr()  { echo -e "\n${BOLD}$1${NC}"; }

echo ""
echo -e "${BOLD}${CYAN}==========================================${NC}"
echo -e "${BOLD}${CYAN}  EKS SSM Tunnel — Mac/Linux Setup       ${NC}"
echo -e "${BOLD}${CYAN}==========================================${NC}"
echo ""

# --- 1. OS Check ---
hdr "1/5  Checking operating system..."
OS="$(uname -s)"
case "$OS" in
  Darwin)  ok "macOS detected" ;;
  Linux)   ok "Linux detected" ;;
  *)       err "Unsupported OS: $OS. Use start-eks-ssm-session.ps1 on Windows." ;;
esac

# --- 2. Dependencies ---
hdr "2/5  Installing dependencies..."

if [[ "$OS" == "Darwin" ]]; then
  if ! command -v brew &>/dev/null; then
    warn "Homebrew not found. Installing..."
    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  fi

  info "Installing AWS CLI, Session Manager Plugin, yq, jq via Homebrew..."
  brew install awscli yq jq 2>/dev/null || true
  # Session Manager Plugin needs cask
  brew install --cask session-manager-plugin 2>/dev/null || \
    brew install session-manager-plugin 2>/dev/null || true

elif [[ "$OS" == "Linux" ]]; then
  info "Installing yq..."
  YQ_VERSION="v4.44.2"
  YQ_BINARY="yq_linux_amd64"
  curl -fsSL "https://github.com/mikefarah/yq/releases/download/${YQ_VERSION}/${YQ_BINARY}" \
    -o /tmp/yq && chmod +x /tmp/yq && sudo mv /tmp/yq /usr/local/bin/yq

  info "Installing jq via package manager..."
  if command -v apt-get &>/dev/null; then
    sudo apt-get install -y jq curl unzip &>/dev/null
  elif command -v yum &>/dev/null; then
    sudo yum install -y jq curl unzip &>/dev/null
  fi

  if ! command -v aws &>/dev/null; then
    info "Installing AWS CLI v2..."
    curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o /tmp/awscliv2.zip
    unzip -q /tmp/awscliv2.zip -d /tmp && sudo /tmp/aws/install
    rm -rf /tmp/awscliv2.zip /tmp/aws
  fi

  if ! command -v session-manager-plugin &>/dev/null; then
    info "Installing Session Manager Plugin..."
    curl -fsSL "https://s3.amazonaws.com/session-manager-downloads/plugin/latest/ubuntu_64bit/session-manager-plugin.deb" \
      -o /tmp/smp.deb
    sudo dpkg -i /tmp/smp.deb &>/dev/null || \
      sudo rpm -i "https://s3.amazonaws.com/session-manager-downloads/plugin/latest/linux_64bit/session-manager-plugin.rpm" &>/dev/null || true
    rm -f /tmp/smp.deb
  fi
fi

# --- Verify ---
MISSING=0
for BIN in aws session-manager-plugin yq jq; do
  if command -v "$BIN" &>/dev/null; then
    ok "$BIN $(${BIN} --version 2>/dev/null | head -1 || echo '')"
  else
    warn "$BIN not found — please install manually"
    MISSING=1
  fi
done
[ "$MISSING" -eq 1 ] && err "Some dependencies missing. Please install them and re-run."

# --- 3. AWS SSO Setup ---
hdr "3/5  AWS SSO setup..."
AWS_CONFIG="$HOME/.aws/config"
mkdir -p "$HOME/.aws"

SSO_SESSION_NAME="my-sso-session"

if grep -q "^\[sso-session ${SSO_SESSION_NAME}\]" "$AWS_CONFIG" 2>/dev/null; then
  ok "SSO session '${SSO_SESSION_NAME}' already configured"
  info "Refreshing SSO login..."
  aws sso login --sso-session "$SSO_SESSION_NAME" 2>/dev/null || true
else
  echo ""
  read -p "  SSO Start URL [e.g. https://d-xxxxxxxxxx.awsapps.com/start]: " SSO_START_URL
  SSO_START_URL="${SSO_START_URL:-https://d-xxxxxxxxxx.awsapps.com/start}"

  read -p "  SSO Region [eu-central-1]: " SSO_REGION
  SSO_REGION="${SSO_REGION:-eu-central-1}"

  read -p "  Default AWS region for profiles [eu-central-1]: " DEFAULT_REGION
  DEFAULT_REGION="${DEFAULT_REGION:-eu-central-1}"

  cat >> "$AWS_CONFIG" <<EOF

[sso-session ${SSO_SESSION_NAME}]
sso_start_url = $SSO_START_URL
sso_region = $SSO_REGION
sso_registration_scopes = sso:account:access
EOF
  ok "SSO session configured"
  info "Logging in via browser..."
  aws sso login --sso-session "$SSO_SESSION_NAME"
fi

# --- 4. Auto-create AWS profiles ---
hdr "4/5  Generating AWS profiles from your accessible accounts..."

TOKEN=""
for f in $(ls -t ~/.aws/sso/cache/*.json 2>/dev/null); do
  t=$(jq -r '.accessToken // empty' "$f" 2>/dev/null || true)
  if [ -n "$t" ]; then TOKEN="$t"; break; fi
done

if [ -z "$TOKEN" ]; then
  warn "Could not read SSO token — skipping auto-profile generation"
  warn "Run 'aws sso login --sso-session ${SSO_SESSION_NAME}' then re-run this script"
else
  SSO_REGION=$(grep -A3 "\[sso-session ${SSO_SESSION_NAME}\]" "$AWS_CONFIG" | grep sso_region | awk '{print $3}')
  DEFAULT_REGION="${DEFAULT_REGION:-eu-central-1}"
  ACCOUNTS_JSON=$(aws sso list-accounts --access-token "$TOKEN" --region "$SSO_REGION" --output json)
  COUNT=0
  for ACCOUNT_ID in $(echo "$ACCOUNTS_JSON" | jq -r '.accountList[].accountId'); do
    ACCOUNT_NAME=$(echo "$ACCOUNTS_JSON" | jq -r ".accountList[] | select(.accountId==\"$ACCOUNT_ID\") | .accountName" \
      | tr ' ' '-' | tr '[:upper:]' '[:lower:]')
    ROLES=$(aws sso list-account-roles --account-id "$ACCOUNT_ID" \
      --access-token "$TOKEN" --region "$SSO_REGION" --output json | jq -r '.roleList[].roleName')
    for ROLE in $ROLES; do
      PROFILE_NAME="${ACCOUNT_NAME}-${ROLE}"
      if ! grep -q "^\[profile ${PROFILE_NAME}\]" "$AWS_CONFIG" 2>/dev/null; then
        cat >> "$AWS_CONFIG" <<EOF

[profile ${PROFILE_NAME}]
sso_session = ${SSO_SESSION_NAME}
sso_account_id = ${ACCOUNT_ID}
sso_role_name = ${ROLE}
region = ${DEFAULT_REGION}
output = json
EOF
        info "Created profile: ${PROFILE_NAME}"
        ((COUNT++))
      fi
    done
  done
  ok "$COUNT new AWS profiles created in $AWS_CONFIG"
fi

# --- 5. Verify EKSSSMTunnelDeveloperPolicy ---
hdr "5/5  Verifying EKS SSM tunnel access..."

# List all profiles so the user can choose
ALL_PROFILES=($(grep '^\[profile' "$AWS_CONFIG" 2>/dev/null | sed 's/\[profile //;s/\]//'))

if [ "${#ALL_PROFILES[@]}" -eq 0 ]; then
  warn "No profiles found in $AWS_CONFIG — skipping access check"
else
  echo ""
  echo "  Available AWS profiles:"
  for i in "${!ALL_PROFILES[@]}"; do
    echo "    [$((i+1))] ${ALL_PROFILES[$i]}"
  done
  echo "    [s] Skip this check"
  echo ""
  read -p "  Select the profile to use for the tunnel (e.g. the 'devops' account): " PROFILE_SEL

  if [[ "$PROFILE_SEL" =~ ^[Ss]$ ]] || [ -z "$PROFILE_SEL" ]; then
    warn "Access check skipped"
    CHOSEN_PROFILE=""
  elif [[ "$PROFILE_SEL" =~ ^[0-9]+$ ]] && [ "$PROFILE_SEL" -ge 1 ] && [ "$PROFILE_SEL" -le "${#ALL_PROFILES[@]}" ]; then
    CHOSEN_PROFILE="${ALL_PROFILES[$((PROFILE_SEL-1))]}"
    info "Using profile: $CHOSEN_PROFILE"
    LAMBDA_CHECK=$(aws lambda get-function --function-name ssm-pod-manager \
      --profile "$CHOSEN_PROFILE" --region eu-central-1 2>&1 || true)
    if echo "$LAMBDA_CHECK" | grep -q "Configuration"; then
      ok "EKSSSMTunnelDeveloperPolicy: access confirmed (Lambda reachable)"
    elif echo "$LAMBDA_CHECK" | grep -q "AccessDenied\|not authorized"; then
      warn "EKSSSMTunnelDeveloperPolicy not attached to your role in $CHOSEN_PROFILE"
      warn "Contact your DevOps team to attach EKSSSMTunnelDeveloperPolicy to your role"
    else
      warn "Could not verify Lambda access — SSO session may have expired"
      warn "Run: aws sso login --profile $CHOSEN_PROFILE"
    fi
  else
    warn "Invalid selection — skipping access check"
    CHOSEN_PROFILE=""
  fi
fi

# --- Done ---
echo ""
echo -e "${GREEN}${BOLD}==========================================${NC}"
echo -e "${GREEN}${BOLD}  ✅ Setup complete!                      ${NC}"
echo -e "${GREEN}${BOLD}==========================================${NC}"
echo ""
echo -e "  Start the EKS SSM tunnel with:"
echo -e "  ${BOLD}cd eks-ssm && ./start-eks-ssm-session.sh --profile ${CHOSEN_PROFILE:-<your-devops-profile>}${NC}"
echo ""
echo -e "  Or select services interactively:"
echo -e "  ${BOLD}./start-eks-ssm-session.sh --profile ${CHOSEN_PROFILE:-<your-devops-profile>} --services a${NC}"
echo ""

