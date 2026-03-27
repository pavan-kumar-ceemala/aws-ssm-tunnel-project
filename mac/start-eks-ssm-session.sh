#!/bin/bash
# Mac / Linux only. For Windows use start-eks-ssm-session.ps1
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR" || exit 1

CONFIG_FILE="../services.yaml"
LAMBDA_FUNCTION="${SSM_LAMBDA:-ssm-pod-manager}"
SESSION_TTL="${SESSION_TTL:-3600}"
POLL_INTERVAL=5
POLL_TIMEOUT=120
SSM_SCRIPT=""
SSM_WIN_ID=""
KEEP_ALIVE_PID=""

# --- Usage / help ---
usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Options:
  --profile  <name>    AWS profile name (from ~/.aws/config)
  --services <list>    Services to tunnel: number(s) e.g. 1,3 or 'a' for all
  --ttl      <secs>    Session TTL in seconds (default: 3600)
  --region   <region>  AWS region (default: from profile or eu-central-1)
  --help               Show this help

Environment variables (override defaults):
  SSM_LAMBDA           Lambda function name (default: ssm-pod-manager)
  SESSION_TTL          Default TTL in seconds
  AWS_REGION           Override region

Examples:
  $(basename "$0") --profile my-devops-profile
  $(basename "$0") --profile my-devops-profile --services a
  $(basename "$0") --profile my-devops-profile --services 1,3 --ttl 7200
EOF
  exit 0
}

echo "=========================================="
echo "  EKS SSM Tunnel — On-Demand Session"
echo "=========================================="

# --- Helper: invoke Lambda (action: create|delete) ---
lambda_invoke() {
  local action=$1
  local payload_file="lambda_payload_$$.json"
  local out_file="lambda_out_$$.json"
  if [ "$action" = "create" ]; then
    printf '{"action":"create","username":"%s","session_ttl":%s,"region":"%s"}' \
      "$USERNAME" "$SESSION_TTL" "$AWS_REGION" > "$payload_file"
  else
    printf '{"action":"delete","username":"%s","region":"%s"}' \
      "$USERNAME" "$AWS_REGION" > "$payload_file"
  fi
  aws lambda invoke --function-name "$LAMBDA_FUNCTION" \
    --payload "fileb://$payload_file" \
    --cli-binary-format raw-in-base64-out \
    --region "$AWS_REGION" "$out_file" >/dev/null 2>&1
  local result
  result=$(cat "$out_file" 2>/dev/null)
  rm -f "$payload_file" "$out_file"
  echo "$result"
}

# --- Parse CLI args ---
CLI_PROFILE="" CLI_SERVICES="" CLI_REGION=""
while [[ $# -gt 0 ]]; do
  case $1 in
    --profile)  CLI_PROFILE="$2";  shift 2 ;;
    --services) CLI_SERVICES="$2"; shift 2 ;;
    --ttl)      SESSION_TTL="$2";  shift 2 ;;
    --region)   CLI_REGION="$2";   shift 2 ;;
    --help|-h)  usage ;;
    --*)
      echo "❌ Unknown option: $1"
      echo ""
      usage
      ;;
    *) shift ;;
  esac
done

# ============================================================
# Gather all inputs upfront before any AWS calls
# ============================================================

# -- Profile --
if [ -z "$CLI_PROFILE" ]; then
  echo ""
  # Show available profiles if any
  if [ -f "$HOME/.aws/config" ]; then
    echo "Available AWS profiles:"
    grep '^\[profile' "$HOME/.aws/config" | sed 's/\[profile //;s/\]//' | nl -ba -nrz -w2 | \
      awk '{printf "  [%s] %s\n", $1, $2}'
    echo ""
  fi
  read -p "Enter AWS profile name: " CLI_PROFILE
  if [ -z "$CLI_PROFILE" ]; then
    echo "❌ Profile is required. Use --profile <name> or enter it when prompted."
    echo "   Run '$(basename "$0") --help' for usage."
    exit 1
  fi
fi

# -- Region --
if [ -z "$CLI_REGION" ]; then
  _PROFILE_REGION=$(aws configure get region --profile "$CLI_PROFILE" 2>/dev/null)
  CLI_REGION="${AWS_REGION:-${_PROFILE_REGION:-eu-central-1}}"
fi
export AWS_REGION="$CLI_REGION"

# -- TTL --
if [[ ! "$SESSION_TTL" =~ ^[0-9]+$ ]]; then
  echo "❌ Invalid TTL '$SESSION_TTL'. Must be a number in seconds."
  exit 1
fi

# ============================================================
# Auth
# ============================================================
export AWS_PROFILE="$CLI_PROFILE"
if ! aws sts get-caller-identity >/dev/null 2>&1; then
  echo "⚠️  SSO session expired. Logging in..."
  aws sso login --profile "$CLI_PROFILE" || { echo "❌ Login failed."; exit 1; }
fi
export AWS_REGION


# --- Resolve username ---
CALLER_ARN=$(aws sts get-caller-identity --query "Arn" --output text 2>/dev/null)
[ -z "$CALLER_ARN" ] && echo "❌ Auth failed." && exit 1
USERNAME=$(echo "${CALLER_ARN##*/}" | tr '.' '-' | tr '[:upper:]' '[:lower:]')
echo "👤 $USERNAME | 🌍 $AWS_REGION"

# --- Service selection ---
ALL_SERVICES=()
while IFS= read -r svc; do [ -n "$svc" ] && ALL_SERVICES+=("$svc"); done \
  < <(yq e '.services | keys | .[]' "$CONFIG_FILE" 2>/dev/null)
[ "${#ALL_SERVICES[@]}" -eq 0 ] && echo "No services in $CONFIG_FILE" && exit 1

if [ -n "$CLI_SERVICES" ]; then
  selection="$CLI_SERVICES"
else
  echo ""; echo "Available services:"
  for i in "${!ALL_SERVICES[@]}"; do
    S="${ALL_SERVICES[$i]}"
    H=$(yq e ".services.\"$S\".hostname" "$CONFIG_FILE")
    R=$(yq e ".services.\"$S\".port"     "$CONFIG_FILE")
    L=$(yq e ".services.\"$S\".local_port" "$CONFIG_FILE")
    SCHEME="https"; [ "$R" != "443" ] && SCHEME="tcp"
    echo "  [$((i+1))] $S -> ${SCHEME}://${H}:${L}"
  done
  echo "  [a] All  [q] Quit"
  read -p "Select: " selection; [ "$selection" = "q" ] && exit 0
fi

SERVICES=()
if [ "$selection" = "a" ] || [ "$selection" = "A" ]; then
  SERVICES=("${ALL_SERVICES[@]}")
else
  IFS=',' read -ra SEL <<< "$selection"
  for n in "${SEL[@]}"; do
    n=$(echo "$n" | tr -d ' ')
    [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le "${#ALL_SERVICES[@]}" ] && \
      SERVICES+=("${ALL_SERVICES[$((n-1))]}")
  done
fi
[ "${#SERVICES[@]}" -eq 0 ] && echo "No services selected." && exit 1
echo "Selected: ${SERVICES[*]}"

# --- Kill existing port processes ---
for S in "${SERVICES[@]}"; do
  P=$(yq e ".services.\"$S\".local_port" "$CONFIG_FILE")
  PIDS=$(lsof -ti tcp:"$P" 2>/dev/null)
  [ -n "$PIDS" ] && echo "Killing processes on port $P..." && echo "$PIDS" | xargs kill -9 2>/dev/null
done

# --- Request pod via Lambda ---
echo ""; echo "🚀 Requesting SSM pod..."
LAMBDA_RESP=$(lambda_invoke create)
INSTANCE_NAME=$(echo "$LAMBDA_RESP" | jq -r '.body.instance_name // empty' 2>/dev/null)
[ -z "$INSTANCE_NAME" ] && INSTANCE_NAME=$(echo "$LAMBDA_RESP" | jq -r '.body' 2>/dev/null | jq -r '.instance_name // empty' 2>/dev/null)
[ -z "$INSTANCE_NAME" ] && echo "❌ Failed to create pod." && exit 1

# --- Wait for pod to register ---
echo "⏳ Waiting for $INSTANCE_NAME..."
ELAPSED=0; JUMPBOX_ID=""
while [ $ELAPSED -lt $POLL_TIMEOUT ]; do
  JUMPBOX_ID=$(aws ssm describe-instance-information \
    --filters "Key=ResourceType,Values=ManagedInstance" \
    --query "InstanceInformationList[?contains(Name,'$INSTANCE_NAME') && PingStatus=='Online'].InstanceId | [0]" \
    --output text --region "$AWS_REGION" 2>/dev/null)
  [ -n "$JUMPBOX_ID" ] && [ "$JUMPBOX_ID" != "None" ] && [ "$JUMPBOX_ID" != "null" ] && echo "✅ Online: $JUMPBOX_ID" && break
  sleep $POLL_INTERVAL; ELAPSED=$((ELAPSED + POLL_INTERVAL))
  echo "  ${ELAPSED}s / ${POLL_TIMEOUT}s..."
done

if [ -z "$JUMPBOX_ID" ] || [ "$JUMPBOX_ID" = "None" ]; then
  echo "❌ Timeout. Cleaning up..."
  lambda_invoke delete >/dev/null
  exit 1
fi

# --- Cleanup on exit ---
session_cleanup() {
  echo ""; echo "🛑 Cleaning up..."
  pkill -f "ssm start-session --target $JUMPBOX_ID" 2>/dev/null || true
  [ -n "$SSM_WIN_ID" ] && \
    osascript -e "tell application \"Terminal\" to close (every window whose id is $SSM_WIN_ID)" 2>/dev/null || true
  [ -n "$SSM_SCRIPT" ] && rm -f "$SSM_SCRIPT"
  for S in "${SERVICES[@]}"; do
    P=$(yq e ".services.\"$S\".local_port" "$CONFIG_FILE")
    lsof -ti tcp:"$P" 2>/dev/null | xargs kill -9 2>/dev/null
  done
  [ -n "$KEEP_ALIVE_PID" ] && kill "$KEEP_ALIVE_PID" 2>/dev/null
  lambda_invoke delete >/dev/null
  echo "✅ Pod terminated. Session ended."
  exit 0
}
trap session_cleanup SIGINT SIGTERM EXIT

# --- Add /etc/hosts entries ---
for S in "${SERVICES[@]}"; do
  H=$(yq e ".services.\"$S\".hostname" "$CONFIG_FILE")
  grep -q "$H" /etc/hosts 2>/dev/null || echo "127.0.0.1 $H" | sudo tee -a /etc/hosts >/dev/null
done

# --- Start tunnels ---
echo ""; echo "🚀 Starting tunnels..."
URLS=()
for S in "${SERVICES[@]}"; do
  H=$(yq e ".services.\"$S\".hostname"   "$CONFIG_FILE")
  R=$(yq e ".services.\"$S\".port"       "$CONFIG_FILE")
  L=$(yq e ".services.\"$S\".local_port" "$CONFIG_FILE")
  [ "$R" -eq 443 ] && URL="https://$H:$L" || URL="http://$H:$L"
  aws ssm start-session --target "$JUMPBOX_ID" \
    --document-name AWS-StartPortForwardingSessionToRemoteHost \
    --parameters "{\"host\":[\"$H\"],\"portNumber\":[\"$R\"],\"localPortNumber\":[\"$L\"]}" \
    --region "$AWS_REGION" >/dev/null 2>&1 &
  URLS+=("$URL")
  echo "  ✅ $S -> $URL"
done

sleep 4
for u in "${URLS[@]}"; do open -a "Google Chrome" "$u" 2>/dev/null || open "$u" 2>/dev/null; done

# --- Open interactive shell on the pod ---
echo ""; echo "🖥️  Opening shell on pod..."
# Use CLI_PROFILE (baked from --profile arg) — don't rely on AWS_PROFILE env var
# which can be overridden when RC files are sourced in the new terminal window
PROFILE_FLAG=""
[ -n "$CLI_PROFILE" ] && PROFILE_FLAG="--profile $CLI_PROFILE"
SHELL_CMD="aws ssm start-session --target $JUMPBOX_ID --region $AWS_REGION $PROFILE_FLAG"

if [[ "$OSTYPE" == "darwin"* ]]; then
  SSM_SCRIPT=$(mktemp /tmp/ssm_shell_XXXXX)
  cat > "$SSM_SCRIPT" <<SSMEOF
#!/bin/bash
export PATH="/usr/local/bin:/opt/homebrew/bin:/opt/homebrew/sbin:\$PATH"
export AWS_PROFILE="$CLI_PROFILE"
export AWS_REGION="$CLI_REGION"

echo "=========================================="
echo "  EKS SSM Pod Shell"
echo "=========================================="
echo "  Pod:     $JUMPBOX_ID"
echo "  Profile: $CLI_PROFILE"
echo "  Region:  $CLI_REGION"
echo "  Command: $SHELL_CMD"
echo "=========================================="
echo ""

$SHELL_CMD
EXIT_CODE=\$?

if [ \$EXIT_CODE -ne 0 ]; then
  echo ""
  echo "Session ended with exit code \$EXIT_CODE"
  echo "Press Enter to close this window..."
  read -r
fi
SSMEOF
  chmod +x "$SSM_SCRIPT"
  open -a Terminal "$SSM_SCRIPT"
  sleep 1
  SSM_WIN_ID=$(osascript -e 'tell application "Terminal" to id of front window' 2>/dev/null || true)
elif command -v gnome-terminal &>/dev/null; then
  gnome-terminal -- bash -c "$SHELL_CMD; exec bash" &
elif command -v xterm &>/dev/null; then
  xterm -title "SSM Pod Shell" -e bash -c "$SHELL_CMD; exec bash" &
else
  echo "  ℹ️  Run manually: $SHELL_CMD"
fi

# --- Keep-alive loop ---
keep_alive() {
  while true; do
    for S in "${SERVICES[@]}"; do
      P=$(yq e ".services.\"$S\".local_port" "$CONFIG_FILE")
      (echo > /dev/tcp/127.0.0.1/"$P") 2>/dev/null || true
    done
    sleep 120
  done
}
keep_alive & KEEP_ALIVE_PID=$!

echo ""
echo "=========================================="
echo "🟢 Tunnels active | $USERNAME | $JUMPBOX_ID"
echo "   TTL: $((SESSION_TTL / 60))min | Ctrl+C to stop"
echo "=========================================="
sleep "$SESSION_TTL"
echo "⏰ TTL reached."
