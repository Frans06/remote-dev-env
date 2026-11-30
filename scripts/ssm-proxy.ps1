# SSH ProxyCommand for Windows (OpenSSH for Windows / VS Code Remote-SSH).
# Same behavior as ssm-proxy.sh: starts the instance if it is stopped, then
# tunnels SSH through AWS SSM Session Manager.
#
# Usage (from ~/.ssh/devbox.d/<alias>.conf, written by `npm run ssh-config`):
#   ProxyCommand powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:/.../ssm-proxy.ps1" %h %p <region> [aws-profile]
#
# stdout is the SSH data stream, so every message here goes to stderr.
param(
    [Parameter(Mandatory = $true)][string]$InstanceId,
    [string]$Port = "22",
    [Parameter(Mandatory = $true)][string]$Region,
    [string]$AwsProfile = ""
)

# Native-command stderr must not turn into terminating errors in PowerShell 5.1.
$ErrorActionPreference = "Continue"

if ($AwsProfile) { $env:AWS_PROFILE = $AwsProfile }
$env:AWS_REGION = $Region
$env:AWS_PAGER = ""

function Say([string]$Message) { [Console]::Error.WriteLine("[devbox] $Message") }

function Get-InstanceState {
    $out = & aws ec2 describe-instances --instance-ids $InstanceId `
        --query "Reservations[0].Instances[0].State.Name" --output text 2>$null
    if ($LASTEXITCODE -ne 0) { return $null }
    return "$out".Trim()
}

function Test-SsmOnline {
    $out = & aws ssm describe-instance-information `
        --filters "Key=InstanceIds,Values=$InstanceId" `
        --query "InstanceInformationList[0].PingStatus" --output text 2>$null
    return ("$out".Trim() -eq "Online")
}

$state = Get-InstanceState
if (-not $state) {
    Say "Could not query instance $InstanceId. Are your AWS credentials valid? (e.g. aws sso login)"
    exit 1
}

if ($state -eq "stopping") {
    Say "Instance is stopping; waiting so it can be started again..."
    & aws ec2 wait instance-stopped --instance-ids $InstanceId 2>$null | Out-Null
    $state = "stopped"
}

if ($state -notin @("running", "pending", "stopped")) {
    Say "Instance is '$state'; cannot connect."
    exit 1
}

if ($state -eq "stopped") {
    Say "Starting $InstanceId..."
    & aws ec2 start-instances --instance-ids $InstanceId 2>$null | Out-Null
}

if ($state -ne "running") {
    & aws ec2 wait instance-running --instance-ids $InstanceId 2>$null | Out-Null
    Say "Instance running; waiting for SSM agent..."
}

for ($i = 0; $i -lt 60; $i++) {
    if (Test-SsmOnline) { break }
    Start-Sleep -Seconds 3
}

& aws ssm start-session --target $InstanceId --document-name AWS-StartSSHSession --parameters "portNumber=$Port"
exit $LASTEXITCODE
