#!/usr/bin/env bash
# Day-to-day helper for the dev box. Run via npm (e.g. `npm run status`) or
# directly: bash scripts/devbox.sh <command>
#
# Uses the currently selected Pulumi stack; set DEVBOX_STACK=<name> to override.
# Honors AWS_PROFILE for all AWS calls. Works on macOS (bash 3.2), Linux, and
# Windows via Git Bash (it then uses the Windows OpenSSH client, like VS Code).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
export AWS_PAGER=""
export PATH="$PATH:/usr/local/sessionmanagerplugin/bin"

IS_WINDOWS=0
SSH=ssh
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*)
    IS_WINDOWS=1
    # Don't let Git Bash rewrite remote paths like /var/log/... into C:/Program Files/Git/...
    export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL="*"
    # Use the same ssh.exe as VS Code so both read the same config the same way.
    win_ssh="$(cygpath -u "${SYSTEMROOT:-C:\\Windows}")/System32/OpenSSH/ssh.exe"
    [ -x "$win_ssh" ] && SSH="$win_ssh"
    ;;
esac

STACK_FLAG=""
[ -n "${DEVBOX_STACK:-}" ] && STACK_FLAG="--stack $DEVBOX_STACK"

say()  { printf '\033[1;34m[devbox]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[devbox]\033[0m %s\n' "$*" >&2; exit 1; }

# shellcheck disable=SC2086
output() { pulumi stack output $STACK_FLAG "$1" 2>/dev/null || true; }

load_outputs() {
  INSTANCE_ID="$(output instanceId)"
  REGION="$(output awsRegion)"
  ALIAS="$(output hostAlias)"
  SSH_USER="$(output sshUser)"
  [ -n "$INSTANCE_ID" ] || die "No stack outputs found. Run 'npm run up' first (and check 'pulumi stack ls')."
  export AWS_REGION="$REGION"
}

instance_state() {
  aws ec2 describe-instances --instance-ids "$INSTANCE_ID" \
    --query 'Reservations[0].Instances[0].State.Name' --output text
}

private_key_path() {
  if [ -n "${DEVBOX_SSH_KEY:-}" ]; then echo "$DEVBOX_SSH_KEY"; return; fi
  local pub
  # shellcheck disable=SC2086
  pub="$(pulumi config get $STACK_FLAG sshPublicKeyPath 2>/dev/null || echo "$HOME/.ssh/id_ed25519.pub")"
  echo "${pub%.pub}"
}

cmd_check() {
  local ok=1
  local tools="pulumi aws session-manager-plugin node ssh"
  [ "$IS_WINDOWS" -eq 1 ] && tools="$tools powershell.exe"
  for tool in $tools; do
    if command -v "$tool" >/dev/null 2>&1; then
      say "found $tool"
    else
      printf '\033[1;31m[devbox]\033[0m missing: %s\n' "$tool"; ok=0
    fi
  done
  local key; key="$(private_key_path)"; key="${key/#\~/$HOME}"
  if [ -f "$key" ] && [ -f "$key.pub" ]; then say "found SSH key $key"; else
    printf '\033[1;31m[devbox]\033[0m missing SSH key %s (ssh-keygen -t ed25519 -f %s)\n' "$key" "$key"; ok=0
  fi
  if [ "$IS_WINDOWS" -eq 1 ]; then
    if [ "$SSH" = "ssh" ]; then
      printf '\033[1;31m[devbox]\033[0m Windows OpenSSH client not found (Settings > System > Optional features > OpenSSH Client)\n'; ok=0
    else
      say "found Windows OpenSSH ($SSH)"
    fi
  fi
  if aws sts get-caller-identity --query Arn --output text >/dev/null 2>&1; then
    say "AWS credentials OK (${AWS_PROFILE:-default profile})"
  else
    printf '\033[1;31m[devbox]\033[0m AWS credentials not working (try: aws sso login --profile <name>)\n'; ok=0
  fi
  if [ "$ok" -eq 1 ]; then say "All prerequisites look good."; else die "Fix the items above, then re-run 'npm run check'."; fi
}

# Path for ssh config: "~/..." when under $HOME (works for every ssh client,
# including Windows OpenSSH), otherwise a native path.
ssh_config_path() {
  local p="${1/#\~/$HOME}"
  # shellcheck disable=SC2088  # a literal ~ is intended in ssh config
  case "$p" in
    "$HOME"/*) echo "~/${p#"$HOME"/}" ;;
    *) if [ "$IS_WINDOWS" -eq 1 ]; then cygpath -m "$p"; else echo "$p"; fi ;;
  esac
}

proxy_command() {
  if [ "$IS_WINDOWS" -eq 1 ]; then
    echo "powershell.exe -NoProfile -ExecutionPolicy Bypass -File \"$(cygpath -m "$ROOT/scripts/ssm-proxy.ps1")\" %h %p $REGION ${AWS_PROFILE:-}"
  else
    echo "bash \"$ROOT/scripts/ssm-proxy.sh\" %h %p $REGION ${AWS_PROFILE:-}"
  fi
}

cmd_ssh_config() {
  load_outputs
  local key dir conf include_line cfg
  key="$(ssh_config_path "$(private_key_path)")"
  dir="$HOME/.ssh/devbox.d"
  conf="$dir/$ALIAS.conf"
  cfg="$HOME/.ssh/config"
  include_line="Include ~/.ssh/devbox.d/*.conf"

  mkdir -p "$dir"; chmod 700 "$HOME/.ssh" "$dir"
  cat > "$conf" <<EOF
# Managed by remote-dev-env ($ROOT). Regenerate with: npm run ssh-config
Host $ALIAS
  HostName $INSTANCE_ID
  User $SSH_USER
  IdentityFile $key
  IdentitiesOnly yes
  ProxyCommand $(proxy_command)
  StrictHostKeyChecking accept-new
  ServerAliveInterval 30
  ServerAliveCountMax 6
  ConnectTimeout 180
EOF
  chmod 600 "$conf"

  # The Include must sit at the very top of ~/.ssh/config to apply globally.
  touch "$cfg"; chmod 600 "$cfg"
  if ! grep -qxF "$include_line" "$cfg"; then
    cp "$cfg" "$cfg.bak-devbox"
    { echo "$include_line"; echo; cat "$cfg.bak-devbox"; } > "$cfg"
    say "Added '$include_line' to the top of ~/.ssh/config (backup: ~/.ssh/config.bak-devbox)"
  fi
  say "Wrote $conf"
  say "Connect with: ssh $ALIAS   |   VS Code: Remote-SSH: Connect to Host... -> $ALIAS"
}

cmd_status() {
  load_outputs
  say "stack:    $(pulumi stack --show-name 2>/dev/null) | instance $INSTANCE_ID ($REGION)"
  say "state:    $(instance_state)"
  aws ec2 describe-instances --instance-ids "$INSTANCE_ID" --output table \
    --query 'Reservations[0].Instances[0].{Type:InstanceType,AZ:Placement.AvailabilityZone,Launched:LaunchTime,PublicIP:PublicIpAddress}'
}

wait_ssm() {
  say "Waiting for SSM agent..."
  for _ in $(seq 1 60); do
    if [ "$(aws ssm describe-instance-information --filters "Key=InstanceIds,Values=$INSTANCE_ID" \
          --query 'InstanceInformationList[0].PingStatus' --output text 2>/dev/null)" = "Online" ]; then
      say "SSM online."; return 0
    fi
    sleep 5
  done
  die "SSM agent did not come online. Check the instance in the EC2 console."
}

cmd_start() {
  load_outputs
  local s; s="$(instance_state)"
  if [ "$s" = "stopping" ]; then
    say "Instance is stopping; waiting..."
    aws ec2 wait instance-stopped --instance-ids "$INSTANCE_ID"; s=stopped
  fi
  if [ "$s" = "stopped" ]; then
    aws ec2 start-instances --instance-ids "$INSTANCE_ID" >/dev/null
    say "Starting..."
  fi
  aws ec2 wait instance-running --instance-ids "$INSTANCE_ID"
  say "Running."
  wait_ssm
}

cmd_stop() {
  load_outputs
  aws ec2 stop-instances --instance-ids "$INSTANCE_ID" >/dev/null
  say "Stopping $INSTANCE_ID (your disk and files are kept)."
}

cmd_wait() {
  load_outputs
  say "Waiting for the bootstrap to finish (first boot takes ~5-10 minutes)..."
  local i
  for i in $(seq 1 90); do
    local r
    r="$("$SSH" -o BatchMode=yes "$ALIAS" \
          'if [ -f /var/lib/devbox/bootstrap-done ]; then echo done;
           elif [ -f /var/lib/devbox/bootstrap-failed ]; then echo failed;
           else echo running; fi' 2>/dev/null || echo unreachable)"
    case "$r" in
      done)   say "Bootstrap complete."; "$SSH" "$ALIAS" devbox-doctor || true; return 0 ;;
      failed) "$SSH" "$ALIAS" 'tail -n 40 /var/log/devbox-bootstrap.log' || true
              die "Bootstrap failed. Full log: npm run devbox -- logs" ;;
      *)      [ $((i % 4)) -eq 1 ] && say "...$r"; sleep 15 ;;
    esac
  done
  die "Timed out. Check progress with: npm run devbox -- logs"
}

cmd_logs()   { load_outputs; "$SSH" "$ALIAS" 'tail -n 100 -f /var/log/devbox-bootstrap.log'; }
cmd_doctor() { load_outputs; "$SSH" "$ALIAS" devbox-doctor; }
cmd_ssh()    { load_outputs; "$SSH" "$ALIAS" "$@"; }

cmd_code() {
  load_outputs
  command -v code >/dev/null || die "'code' CLI not found. macOS: in VS Code run 'Shell Command: Install code command in PATH'. Windows/Linux: reinstall VS Code with 'Add to PATH'."
  local dir="${1:-/home/$SSH_USER/code}"
  code --remote "ssh-remote+$ALIAS" "$dir"
}

usage() {
  cat <<EOF
Usage: bash scripts/devbox.sh <command>

  check        Verify local prerequisites and AWS credentials
  ssh-config   Write the SSH host entry (~/.ssh/devbox.d/<alias>.conf)
  wait         Wait for the first-boot bootstrap, then run devbox-doctor
  status       Show instance state
  start        Start the instance and wait until SSM is online
  stop         Stop the instance (disk is kept; you pay only for storage)
  ssh [cmd]    SSH into the box (or run a command)
  logs         Follow the bootstrap log
  doctor       Print toolchain versions on the box
  code [dir]   Open VS Code connected to the box (default ~/code)
EOF
}

command="${1:-help}"; shift || true
case "$command" in
  check)      cmd_check ;;
  ssh-config) cmd_ssh_config ;;
  wait)       cmd_wait ;;
  status)     cmd_status ;;
  start)      cmd_start ;;
  stop)       cmd_stop ;;
  ssh)        cmd_ssh "$@" ;;
  logs)       cmd_logs ;;
  doctor)     cmd_doctor ;;
  code)       cmd_code "$@" ;;
  help|-h|--help) usage ;;
  *) usage; exit 1 ;;
esac
