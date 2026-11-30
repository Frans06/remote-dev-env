# remote-dev-env

A personal remote development server on AWS, defined with **Pulumi (TypeScript)**.
Connect to it from **VS Code Remote-SSH**. The connection runs through **AWS SSM Session Manager**, so the server has **no open inbound ports**.

The server comes ready to work with:

| Area | Installed |
| --- | --- |
| OS | Ubuntu 24.04 LTS on Graviton (`t4g.large`: 2 vCPU, 8 GB RAM, plus 4 GB swap), 100 GB encrypted gp3 |
| Containers | Docker Engine, Buildx, Compose plugin, QEMU (to build `linux/amd64` images on ARM) |
| Node | nvm with the current LTS, plus corepack (`pnpm`, `yarn`) |
| Rust | rustup stable, clippy, rustfmt, rust-analyzer, rust-src, cargo-binstall |
| Build tools | build-essential, clang, lld, cmake, gdb, pkg-config, libssl-dev |
| CLIs | git, git-lfs, AWS CLI v2, GitHub CLI (`gh`), jq, ripgrep, fd, fzf, direnv, tmux, htop, shellcheck, python3, pipx |
| Tuning | Higher inotify limits for VS Code and file watchers, Docker log rotation |

```
 Your PC ── VS Code  / ssh ──► ssm-proxy.sh ──► AWS SSM ──► EC2 (private SG, no inbound)
                                   │                          └─ Docker, Node, Rust ...
                                   └─ starts the instance if it is stopped
```

## 1. Prerequisites (one time, on your computer)

You need the Pulumi CLI, AWS CLI v2, the AWS **Session Manager plugin**, Node.js 20+, an SSH client and key, and VS Code. Follow the steps for your OS.

### macOS

```bash
brew install pulumi/tap/pulumi awscli node
brew install --cask session-manager-plugin
ssh-keygen -t ed25519 -C "devbox"     # skip if you already have ~/.ssh/id_ed25519
```

### Linux (Ubuntu/Debian, Fedora/RHEL)

```bash
# Pulumi
curl -fsSL https://get.pulumi.com | sh            # then open a new shell

# AWS CLI v2 (use aarch64 instead of x86_64 on ARM machines)
curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o awscliv2.zip
unzip -q awscliv2.zip && sudo ./aws/install && rm -rf aws awscliv2.zip

# Session Manager plugin, Ubuntu/Debian (use ubuntu_arm64 on ARM)
curl -fsSL "https://s3.amazonaws.com/session-manager-downloads/plugin/latest/ubuntu_64bit/session-manager-plugin.deb" -o smp.deb
sudo dpkg -i smp.deb && rm smp.deb
# Session Manager plugin, Fedora/RHEL/Amazon Linux (use linux_arm64 on ARM)
# sudo dnf install -y https://s3.amazonaws.com/session-manager-downloads/plugin/latest/linux_64bit/session-manager-plugin.rpm

# Node.js 20+ (any method works; nvm shown here)
curl -fsSL https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.3/install.sh | bash
source ~/.bashrc && nvm install --lts

ssh-keygen -t ed25519 -C "devbox"     # skip if you already have ~/.ssh/id_ed25519
```

Install VS Code from <https://code.visualstudio.com> (the `.deb` or `.rpm` package also adds the `code` command).

### Windows 10/11

The helper scripts are bash scripts, so on Windows they run in **Git Bash**, which comes with Git for Windows. SSH itself (including VS Code) uses the built-in **Windows OpenSSH** client and a PowerShell proxy script (`scripts/ssm-proxy.ps1`), so no WSL is needed.

In **PowerShell**:

```powershell
winget install --exact --id Git.Git
winget install --exact --id Pulumi.Pulumi
winget install --exact --id Amazon.AWSCLI
winget install --exact --id Amazon.SessionManagerPlugin
winget install --exact --id OpenJS.NodeJS.LTS
winget install --exact --id Microsoft.VisualStudioCode

# The OpenSSH client is built in. If `ssh -V` fails, add it under
# Settings > System > Optional features > OpenSSH Client.
ssh-keygen -t ed25519 -C "devbox"     # skip if you already have C:\Users\<you>\.ssh\id_ed25519
```

If winget can't find the Session Manager plugin, use the installer from the [AWS docs](https://docs.aws.amazon.com/systems-manager/latest/userguide/install-plugin-windows.html). Close and reopen your terminals afterwards so the new PATH entries load.

From here on, **run the `npm run ...` commands from Git Bash**. If you prefer PowerShell or Windows Terminal, first point npm at Git Bash once:

```powershell
npm config set script-shell "C:\Program Files\Git\bin\bash.exe"
```

> On Windows, the `pulumi`, `aws`, `npm` and `ssh devbox` commands also work in PowerShell. Only the `npm run` helper scripts need bash. For an interactive terminal on the box, run `ssh devbox` from PowerShell or Windows Terminal rather than Git Bash.

### VS Code (all platforms)

Install the **Remote - SSH** extension (`ms-vscode-remote.remote-ssh`). Then add this to your **user** `settings.json`. Starting a stopped box takes about a minute, which is longer than the default timeout.

```jsonc
"remote.SSH.connectTimeout": 180,
"remote.SSH.remotePlatform": { "devbox": "linux" }
```

Your AWS identity needs permission to create EC2, VPC, IAM and CloudWatch resources, and to use `ssm:StartSession` with the `AWS-StartSSHSession` document.

## 2. Create the dev box

These commands are the same on macOS, Linux and Windows (Git Bash). In PowerShell, set the profile with `$env:AWS_PROFILE = "<your-profile>"` instead of `export`.

```bash
cd remote-dev-env
export AWS_PROFILE=<your-profile>   # e.g. the SSO profile for your sandbox account
aws sso login                       # if you use AWS SSO
npm install
npm run check                       # verifies tools, SSH key and AWS credentials

pulumi login                        # Pulumi Cloud; or `pulumi login --local`, or `pulumi login s3://<bucket>`
pulumi stack init dev
pulumi config set aws:region ca-central-1
pulumi config set timezone America/Toronto   # optional

npm run up                          # review the preview, then confirm
```

## 3. Connect

```bash
npm run ssh-config   # writes ~/.ssh/devbox.d/devbox.conf and includes it from ~/.ssh/config
npm run wait         # waits for first-boot setup (about 5-10 min), then prints tool versions
ssh devbox           # plain terminal
npm run code         # opens VS Code on the box in ~/code
```

You can also open VS Code and run **Cmd+Shift+P** (or **Ctrl+Shift+P** on Windows/Linux) **→ Remote-SSH: Connect to Host… → devbox**.

> Run `npm run ssh-config` with the same `AWS_PROFILE` you will use day to day. The profile is saved into the SSH entry, so VS Code works even when it was launched from the Dock or Start menu.
>
> The generated entry is OS-specific: on Windows its proxy is `powershell.exe … ssm-proxy.ps1`, and on macOS/Linux it is `bash … ssm-proxy.sh`. If you move the repo folder, run `npm run ssh-config` again.

## Daily use

| Command | What it does |
| --- | --- |
| `npm run status` | Instance state, type and AZ |
| `npm run start` / `npm run stop` | Start or stop the box. Stopping keeps the disk, so you only pay for storage. |
| `npm run doctor` | Bootstrap status and toolchain versions on the box |
| `npm run devbox -- logs` | Follow the first-boot log |
| `npm run devbox -- ssh '<cmd>'` | Run a command on the box |

**Auto-stop:** by default, the box stops itself after about 120 minutes below 5% CPU. Connecting again with `ssh devbox` or VS Code **starts it automatically**, because the SSH proxy handles it. To change or disable this, run `pulumi config set autoStopIdleMinutes 0` and then `npm run up`.

When your AWS SSO session expires, run `aws sso login` again before connecting.

## Configuration

Set a value with `pulumi config set <key> <value>`, then run `npm run up`.

| Key | Default | Notes |
| --- | --- | --- |
| `aws:region` | (required) | e.g. `ca-central-1` |
| `instanceType` | `t4g.large` | Any type works. The architecture (ARM or x86) and the AMI follow automatically. `t4g.xlarge` gives faster Rust builds. |
| `volumeSizeGb` | `100` | You can increase it later. Afterwards, run `sudo growpart /dev/nvme0n1 1 && sudo resize2fs /dev/nvme0n1p1` on the box. |
| `swapGb` | `4` | `0` disables swap |
| `nodeVersion` | `lts/*` | Any version that nvm understands, e.g. `22` |
| `timezone` | `UTC` | e.g. `America/Toronto` |
| `extraAptPackages` | `[]` | `pulumi config set --path 'extraAptPackages[0]' postgresql-client` |
| `extraPolicyArns` | `[]` | Extra IAM policies for the box, e.g. ECR read-only |
| `autoStopIdleMinutes` | `120` | `0` disables auto-stop |
| `idleCpuPercent` | `5` | The CPU level that counts as idle |
| `sshPublicKeyPath` | `~/.ssh/id_ed25519.pub` | Or set `sshPublicKey` to the key text directly |
| `sshHostAlias` | `devbox` | Defaults to `devbox-<stack>` for stacks other than `dev` |
| `owner` | (none) | Adds an `Owner` tag to every resource |
| `protect` | `false` | `true` stops `pulumi destroy` from deleting the instance |

### Changing the setup after creation

The instance ignores changes to the AMI and to `bootstrap/user-data.sh`, so `npm run up` never replaces your box or wipes your work by accident. To add tools later, either install them on the box directly or edit the script and run it there (`sudo devbox-bootstrap` re-runs the copy saved at first boot). If you want a completely fresh box, replace it on purpose:

```bash
pulumi stack --show-urns | grep 'aws:ec2/instance:Instance'
pulumi up --replace '<that-urn>'
```

## Cost (rough, check AWS pricing for your region)

- `t4g.large` costs about $50/month if it runs 24/7. With auto-stop and normal working hours, it is usually well under half that.
- 100 GB of gp3 storage costs about $8–9/month, and you pay it even while the box is stopped.
- There is no NAT gateway, load balancer or Elastic IP, so there are no other fixed costs.

## Security notes

- The security group has **no inbound rules**. All access goes through SSM, authorized by your AWS IAM identity, and SSH key authentication still applies on top.
- IMDSv2 is required, and the root volume is encrypted.
- The instance role has only `AmazonSSMManagedInstanceCore`, plus anything you add with `extraPolicyArns`.
- Don't keep long-lived AWS keys on the box. Use `aws sso login` there, or give the instance role the access it needs.

## Destroying

```bash
npm run destroy   # deletes the instance and its disk: push your work first!
pulumi stack rm dev
```

## Troubleshooting

- **`TargetNotConnected` or a hang when connecting:** the box is still starting. Wait a minute and retry, or run `npm run start` first.
- **VS Code times out:** check `remote.SSH.connectTimeout` (see Prerequisites). Run `ssh -v devbox` in a terminal to see the proxy messages.
- **`permission denied` on the Docker socket:** your session started before the bootstrap added you to the `docker` group. In VS Code, run **Remote-SSH: Kill VS Code Server on Host**, then reconnect.
- **`session-manager-plugin` not found:** install it (see Prerequisites for your OS), then open a new terminal. On Linux, it lives in `/usr/local/sessionmanagerplugin/bin`.
- **Windows: `ssm-proxy.ps1 cannot be loaded`:** the generated entry already passes `-ExecutionPolicy Bypass`. If your company enforces a stricter execution policy through Group Policy, ask IT, or run Git Bash's `ssh` with a manual `ProxyCommand bash ".../ssm-proxy.sh" ...` entry instead.
- **Windows: `bad permissions` on the SSH config or key:** the files must belong only to you. In PowerShell, run `icacls $env:USERPROFILE\.ssh\config /inheritance:r /grant:r "$($env:USERNAME):F"`, and do the same for your key file.
- **Windows: `\r: command not found` on the box or in Git Bash:** a script was checked out with CRLF line endings. The repo's `.gitattributes` prevents this. If you copied the files by another route, run `git add --renormalize .` or re-clone.
- **Bootstrap failed:** run `npm run devbox -- logs` or `ssh devbox 'sudo tail -100 /var/log/devbox-bootstrap.log'`. Fix the cause, then run `ssh devbox sudo devbox-bootstrap`.
- **Docker image has no ARM build:** use `docker run --platform linux/amd64 ...`. It is emulated with QEMU, so it is slower. Or switch to an x86 type such as `t3.large`, which requires a fresh box.

## Repo layout

```
index.ts                  Pulumi program (VPC, SG, IAM, key pair, EC2, idle alarm)
bootstrap/user-data.sh    First-boot install script (templated from Pulumi config)
scripts/devbox.sh         start / stop / status / ssh-config / wait / doctor / code
scripts/ssm-proxy.sh      SSH ProxyCommand over SSM that auto-starts the instance (macOS/Linux)
scripts/ssm-proxy.ps1     Same, for Windows OpenSSH / VS Code on Windows
```
