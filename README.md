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
 Your Mac ── VS Code / ssh ──► ssm-proxy.sh ──► AWS SSM ──► EC2 (private SG, no inbound)
                                   │                          └─ Docker, Node, Rust ...
                                   └─ starts the instance if it is stopped
```

## 1. Prerequisites (one time, on your Mac)

```bash
brew install pulumi/tap/pulumi awscli node
brew install --cask session-manager-plugin
# An SSH key (skip if you already have ~/.ssh/id_ed25519)
ssh-keygen -t ed25519 -C "devbox"
```

In VS Code, install the **Remote - SSH** extension (`ms-vscode-remote.remote-ssh`). Then add this to your **user** `settings.json`. Starting a stopped box takes about a minute, which is longer than the default timeout.

```jsonc
"remote.SSH.connectTimeout": 180,
"remote.SSH.remotePlatform": { "devbox": "linux" }
```

Your AWS identity needs permission to create EC2, VPC, IAM and CloudWatch resources, and to use `ssm:StartSession` with the `AWS-StartSSHSession` document.

## 2. Create the dev box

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

You can also open VS Code and run **Cmd+Shift+P → Remote-SSH: Connect to Host… → devbox**.

> Run `npm run ssh-config` with the same `AWS_PROFILE` you will use day to day. The profile is saved into the SSH entry, so VS Code works even when it was launched from the Dock.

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
- **`session-manager-plugin` not found:** install it with `brew install --cask session-manager-plugin`.
- **Bootstrap failed:** run `npm run devbox -- logs` or `ssh devbox 'sudo tail -100 /var/log/devbox-bootstrap.log'`. Fix the cause, then run `ssh devbox sudo devbox-bootstrap`.
- **Docker image has no ARM build:** use `docker run --platform linux/amd64 ...`. It is emulated with QEMU, so it is slower. Or switch to an x86 type such as `t3.large`, which requires a fresh box.

## Repo layout

```
index.ts                  Pulumi program (VPC, SG, IAM, key pair, EC2, idle alarm)
bootstrap/user-data.sh    First-boot install script (templated from Pulumi config)
scripts/devbox.sh         start / stop / status / ssh-config / wait / doctor / code
scripts/ssm-proxy.sh      SSH ProxyCommand over SSM that auto-starts the instance
```
