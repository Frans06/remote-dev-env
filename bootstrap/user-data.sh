#!/bin/bash
# Dev box bootstrap. Runs once as root on first boot (cloud-init user data).
#   Log:     /var/log/devbox-bootstrap.log
#   Status:  /var/lib/devbox/bootstrap-done | bootstrap-failed
#   Re-run:  sudo /usr/local/sbin/devbox-bootstrap   (steps are idempotent)
#
# __PLACEHOLDERS__ are filled in by index.ts from Pulumi config.
set -Eeuo pipefail

DEV_USER="__DEV_USER__"
DEV_HOSTNAME="__DEV_HOSTNAME__"
NODE_VERSION="__NODE_VERSION__"
SWAP_GB="__SWAP_GB__"
TIMEZONE="__TIMEZONE__"
EXTRA_APT_PACKAGES="__EXTRA_APT_PACKAGES__"
NVM_VERSION="v0.40.3"

STATE_DIR=/var/lib/devbox
mkdir -p "$STATE_DIR"
rm -f "$STATE_DIR/bootstrap-done" "$STATE_DIR/bootstrap-failed"
exec > >(tee -a /var/log/devbox-bootstrap.log) 2>&1
trap 'echo "!!! bootstrap FAILED (line $LINENO)"; touch "$STATE_DIR/bootstrap-failed"' ERR

log()  { echo; echo "=== [$(date -u +%H:%M:%S)] $* ==="; }
warn() { echo "WARNING: $*"; }

# Keep a copy so the bootstrap can be re-run later.
if [ "$0" != /usr/local/sbin/devbox-bootstrap ] && [ -f "$0" ]; then
  install -m 0755 "$0" /usr/local/sbin/devbox-bootstrap
fi

export DEBIAN_FRONTEND=noninteractive
APT=(apt-get -y -q -o DPkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
ARCH="$(dpkg --print-architecture)"            # arm64 | amd64
CODENAME="$(. /etc/os-release && echo "$VERSION_CODENAME")"
DEV_HOME="$(getent passwd "$DEV_USER" | cut -d: -f6)"
as_dev() { sudo -u "$DEV_USER" -H bash -c "$1"; }

log "devbox bootstrap starting (arch=$ARCH, ubuntu=$CODENAME, user=$DEV_USER)"

# ---------------------------------------------------------------------------
log "System settings"
hostnamectl set-hostname "$DEV_HOSTNAME" || warn "could not set hostname"
# Stop cloud-init from resetting the hostname on every boot.
echo "preserve_hostname: true" > /etc/cloud/cloud.cfg.d/99-devbox.cfg
timedatectl set-timezone "$TIMEZONE" || warn "could not set timezone $TIMEZONE"

cat > /etc/sysctl.d/99-devbox.conf <<'EOF'
# VS Code file watchers, webpack/vite, cargo watch, etc.
fs.inotify.max_user_watches = 524288
fs.inotify.max_user_instances = 1024
vm.swappiness = 10
EOF
sysctl --system >/dev/null

if [ "$SWAP_GB" -gt 0 ] && [ ! -f /swapfile ]; then
  fallocate -l "${SWAP_GB}G" /swapfile
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

# ---------------------------------------------------------------------------
log "Base packages and build tools"
"${APT[@]}" update
"${APT[@]}" upgrade
# shellcheck disable=SC2086  # EXTRA_APT_PACKAGES is an intentional word list
"${APT[@]}" install \
  build-essential pkg-config cmake clang lld gdb \
  libssl-dev zlib1g-dev libsqlite3-dev \
  git git-lfs curl wget ca-certificates gnupg unzip zip xz-utils \
  jq tree htop tmux ncdu ripgrep fd-find fzf direnv shellcheck sqlite3 \
  python3 python3-pip python3-venv pipx \
  dnsutils net-tools \
  qemu-user-static \
  $EXTRA_APT_PACKAGES

# Ubuntu names fd as fdfind; expose the usual name.
[ -e /usr/local/bin/fd ] || ln -s "$(command -v fdfind)" /usr/local/bin/fd

install -m 0755 -d /etc/apt/keyrings

# ---------------------------------------------------------------------------
log "Docker Engine + Buildx + Compose"
if [ ! -f /etc/apt/sources.list.d/docker.list ]; then
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  echo "deb [arch=$ARCH signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $CODENAME stable" \
    > /etc/apt/sources.list.d/docker.list
fi
"${APT[@]}" update
"${APT[@]}" install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
mkdir -p /etc/docker
if [ ! -f /etc/docker/daemon.json ]; then
  cat > /etc/docker/daemon.json <<'EOF'
{
  "log-driver": "json-file",
  "log-opts": { "max-size": "10m", "max-file": "3" },
  "features": { "buildkit": true }
}
EOF
fi
systemctl enable --now docker
systemctl restart docker
usermod -aG docker "$DEV_USER"

# ---------------------------------------------------------------------------
log "GitHub CLI"
if [ ! -f /etc/apt/sources.list.d/github-cli.list ]; then
  curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
    -o /etc/apt/keyrings/githubcli-archive-keyring.gpg
  chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg
  echo "deb [arch=$ARCH signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
    > /etc/apt/sources.list.d/github-cli.list
fi
"${APT[@]}" update
"${APT[@]}" install gh

# ---------------------------------------------------------------------------
log "AWS CLI v2"
if [ "$ARCH" = "arm64" ]; then AWSCLI_ARCH=aarch64; else AWSCLI_ARCH=x86_64; fi
tmp="$(mktemp -d)"
curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-${AWSCLI_ARCH}.zip" -o "$tmp/awscliv2.zip"
unzip -q "$tmp/awscliv2.zip" -d "$tmp"
"$tmp/aws/install" --update
rm -rf "$tmp"

# ---------------------------------------------------------------------------
log "Node.js ($NODE_VERSION via nvm $NVM_VERSION) + corepack (pnpm/yarn)"
as_dev "
  set -euo pipefail
  export NVM_DIR=\"\$HOME/.nvm\"
  if [ ! -s \"\$NVM_DIR/nvm.sh\" ]; then
    curl -fsSL https://raw.githubusercontent.com/nvm-sh/nvm/$NVM_VERSION/install.sh | PROFILE=\"\$HOME/.bashrc\" bash
  fi
  # nvm is not compatible with 'set -eu'; check each step explicitly instead.
  set +eu
  . \"\$NVM_DIR/nvm.sh\"
  nvm install '$NODE_VERSION' || exit 1
  nvm alias default '$NODE_VERSION' || exit 1
  # Newer Node releases no longer bundle corepack; install it if missing.
  command -v corepack >/dev/null || npm install -g corepack || exit 1
  corepack enable || exit 1
"

# ---------------------------------------------------------------------------
log "Rust (rustup stable + clippy, rustfmt, rust-analyzer, rust-src)"
as_dev "
  set -euo pipefail
  if [ ! -x \"\$HOME/.cargo/bin/rustup\" ]; then
    curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \
      | sh -s -- -y --profile default --default-toolchain stable
  fi
  . \"\$HOME/.cargo/env\"
  rustup update stable
  rustup component add rust-analyzer rust-src clippy rustfmt
"
# cargo-binstall installs prebuilt cargo tools quickly (optional, non-fatal).
as_dev "
  . \"\$HOME/.cargo/env\"
  command -v cargo-binstall >/dev/null || \
    curl -L --proto '=https' --tlsv1.2 -sSf \
      https://raw.githubusercontent.com/cargo-bins/cargo-binstall/main/install-from-binstall-release.sh | bash
" || warn "cargo-binstall install failed (optional)"

# ---------------------------------------------------------------------------
log "Shell environment for $DEV_USER"
# Make nvm + cargo available to login shells too (VS Code server, tasks, ssh cmd).
if ! grep -q '# >>> devbox env >>>' "$DEV_HOME/.profile" 2>/dev/null; then
  cat >> "$DEV_HOME/.profile" <<'EOF'

# >>> devbox env >>>
export NVM_DIR="$HOME/.nvm"
[ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"
[ -f "$HOME/.cargo/env" ] && . "$HOME/.cargo/env"
export COREPACK_ENABLE_DOWNLOAD_PROMPT=0
# <<< devbox env <<<
EOF
fi
if ! grep -q '# >>> devbox interactive >>>' "$DEV_HOME/.bashrc" 2>/dev/null; then
  cat >> "$DEV_HOME/.bashrc" <<'EOF'

# >>> devbox interactive >>>
export COREPACK_ENABLE_DOWNLOAD_PROMPT=0
command -v direnv >/dev/null && eval "$(direnv hook bash)"
[ -f /usr/share/doc/fzf/examples/key-bindings.bash ] && . /usr/share/doc/fzf/examples/key-bindings.bash
alias ll='ls -alF'
alias dc='docker compose'
# <<< devbox interactive <<<
EOF
fi
chown "$DEV_USER:$DEV_USER" "$DEV_HOME/.profile" "$DEV_HOME/.bashrc"
as_dev "git config --global init.defaultBranch main; mkdir -p \"\$HOME/code\""

# ---------------------------------------------------------------------------
log "Installing devbox-doctor"
cat > /usr/local/bin/devbox-doctor <<'EOF'
#!/bin/bash
# Prints the bootstrap status and the versions of the installed toolchain.
export NVM_DIR="$HOME/.nvm"
# shellcheck disable=SC1091
[ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"
# shellcheck disable=SC1091
[ -f "$HOME/.cargo/env" ] && . "$HOME/.cargo/env"
export COREPACK_ENABLE_DOWNLOAD_PROMPT=0

if   [ -f /var/lib/devbox/bootstrap-done ];   then status="done"
elif [ -f /var/lib/devbox/bootstrap-failed ]; then status="FAILED (see /var/log/devbox-bootstrap.log)"
else status="running... (tail -f /var/log/devbox-bootstrap.log)"; fi
echo "Bootstrap: $status"
echo "Host:      $(hostname) | $(uname -m) | $(. /etc/os-release && echo "$PRETTY_NAME")"
echo "Disk /:    $(df -h / | awk 'NR==2 {print $3 " used of " $2}')"
echo "Memory:    $(free -h | awk '/Mem:/ {print $2}') RAM, $(free -h | awk '/Swap:/ {print $2}') swap"
echo
fail=0
check() {
  local label="$1"; shift
  local out
  if out="$("$@" 2>&1 | head -n1)" && [ -n "$out" ]; then
    printf '  %-15s %s\n' "$label" "$out"
  else
    printf '  %-15s MISSING (%s)\n' "$label" "$out"; fail=1
  fi
}
check git          git --version
check docker       docker --version
check "docker access" docker info --format 'daemon {{.ServerVersion}} OK'
check compose      docker compose version
check buildx       docker buildx version
check node         node --version
check npm          npm --version
check pnpm         pnpm --version
check yarn         yarn --version
check rustc        rustc --version
check cargo        cargo --version
check clippy       cargo clippy --version
check rust-analyzer rust-analyzer --version
check aws          aws --version
check gh           gh --version
check python3      python3 --version
echo
if [ "$fail" -ne 0 ]; then
  echo "Some checks failed. If only 'docker access' failed, log out and back in"
  echo "(or reconnect VS Code) so your session picks up the docker group."
  exit 1
fi
echo "All good."
EOF
chmod 0755 /usr/local/bin/devbox-doctor

# ---------------------------------------------------------------------------
"${APT[@]}" autoremove
touch "$STATE_DIR/bootstrap-done"
log "devbox bootstrap complete"
