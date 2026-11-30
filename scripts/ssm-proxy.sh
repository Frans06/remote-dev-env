#!/usr/bin/env bash
# SSH ProxyCommand: tunnels SSH through AWS SSM Session Manager and starts the
# instance first if it is stopped (e.g. after the idle auto-stop).
#
# Usage (from ~/.ssh/config, written by `npm run ssh-config`):
#   ProxyCommand bash /path/to/ssm-proxy.sh %h %p <region> [aws-profile]
#
# stdout is the SSH data stream, so every message here goes to stderr.
set -euo pipefail

INSTANCE_ID="${1:?instance id}"
PORT="${2:-22}"
REGION="${3:?region}"
PROFILE="${4:-}"

[ -n "$PROFILE" ] && export AWS_PROFILE="$PROFILE"
export AWS_REGION="$REGION" AWS_PAGER=""

# GUI apps on macOS (VS Code) don't always inherit the shell PATH.
export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:/usr/local/sessionmanagerplugin/bin"

say() { echo "[devbox] $*" >&2; }

state() {
  aws ec2 describe-instances --instance-ids "$INSTANCE_ID" \
    --query 'Reservations[0].Instances[0].State.Name' --output text
}

ssm_online() {
  [ "$(aws ssm describe-instance-information \
        --filters "Key=InstanceIds,Values=$INSTANCE_ID" \
        --query 'InstanceInformationList[0].PingStatus' --output text 2>/dev/null)" = "Online" ]
}

if ! current="$(state 2>&1)"; then
  say "Could not query instance $INSTANCE_ID: $current"
  say "Are your AWS credentials valid? (e.g. aws sso login${PROFILE:+ --profile $PROFILE})"
  exit 1
fi

case "$current" in
  running) ;;
  stopping)
    say "Instance is stopping; waiting so it can be started again..."
    aws ec2 wait instance-stopped --instance-ids "$INSTANCE_ID"
    current=stopped ;;
  pending) ;;
  stopped) ;;
  *) say "Instance is '$current'; cannot connect."; exit 1 ;;
esac

if [ "$current" = "stopped" ]; then
  say "Starting $INSTANCE_ID..."
  aws ec2 start-instances --instance-ids "$INSTANCE_ID" >/dev/null
fi

if [ "$current" != "running" ]; then
  aws ec2 wait instance-running --instance-ids "$INSTANCE_ID"
  say "Instance running; waiting for SSM agent..."
fi

for _ in $(seq 1 60); do
  ssm_online && break
  sleep 3
done

exec aws ssm start-session \
  --target "$INSTANCE_ID" \
  --document-name AWS-StartSSHSession \
  --parameters "portNumber=$PORT"
