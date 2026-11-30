/**
 * Remote dev box on AWS.
 *
 * What this creates:
 *   - A small VPC with one public subnet (no NAT gateway, so no fixed hourly cost)
 *   - A security group with NO inbound rules: you connect over AWS SSM Session Manager
 *   - An IAM role/instance profile so the SSM agent can register the instance
 *   - An EC2 key pair from your local SSH public key (used by VS Code Remote-SSH)
 *   - An Ubuntu 24.04 EC2 instance (Graviton t4g.large by default, 100 GB encrypted gp3)
 *     bootstrapped with Docker, Node (nvm), Rust (rustup), AWS CLI, GitHub CLI and build tools
 *   - Optional CloudWatch alarm that stops the instance after it has been idle for a while
 */
import * as pulumi from "@pulumi/pulumi";
import * as aws from "@pulumi/aws";
import * as fs from "fs";
import * as os from "os";
import * as path from "path";

// ---------------------------------------------------------------------------
// Configuration (all optional; set with `pulumi config set <key> <value>`)
// ---------------------------------------------------------------------------
const cfg = new pulumi.Config();
const stack = pulumi.getStack();

const instanceType = cfg.get("instanceType") ?? "t4g.large";
const volumeSizeGb = cfg.getNumber("volumeSizeGb") ?? 100;
const swapGb = cfg.getNumber("swapGb") ?? 4;
const nodeVersion = cfg.get("nodeVersion") ?? "lts/*";
const timezone = cfg.get("timezone") ?? "UTC";
const extraAptPackages = cfg.getObject<string[]>("extraAptPackages") ?? [];
const extraPolicyArns = cfg.getObject<string[]>("extraPolicyArns") ?? [];
// Stop the instance after this many minutes of low CPU. 0 disables auto-stop.
const autoStopIdleMinutes = cfg.getNumber("autoStopIdleMinutes") ?? 120;
const idleCpuPercent = cfg.getNumber("idleCpuPercent") ?? 5;
// Protect the instance from `pulumi destroy` / replacement.
const protect = cfg.getBoolean("protect") ?? false;
const sshHostAlias = cfg.get("sshHostAlias") ?? (stack === "dev" ? "devbox" : `devbox-${stack}`);

const devUser = "ubuntu"; // default user on Canonical's Ubuntu AMIs
const name = `devbox-${stack}`;
const vpcCidr = "10.42.0.0/16";
const subnetCidr = "10.42.1.0/24";

const baseTags: Record<string, string> = {
    Project: "remote-dev-env",
    Stack: stack,
    ManagedBy: "pulumi",
};
const owner = cfg.get("owner");
if (owner) baseTags.Owner = owner;
const tags = (resourceName: string) => ({ ...baseTags, Name: resourceName });

// ---------------------------------------------------------------------------
// SSH public key (VS Code Remote-SSH still authenticates with SSH; the
// transport just goes through SSM instead of an open port 22).
// ---------------------------------------------------------------------------
function expandHome(p: string): string {
    return p.replace(/^~(?=$|\/)/, os.homedir());
}

function readPublicKey(): string {
    const inline = cfg.get("sshPublicKey");
    if (inline) return inline.trim();

    const keyPath = expandHome(cfg.get("sshPublicKeyPath") ?? "~/.ssh/id_ed25519.pub");
    if (!fs.existsSync(keyPath)) {
        throw new pulumi.RunError(
            `SSH public key not found at ${keyPath}.\n` +
                `Create one with: ssh-keygen -t ed25519 -C "devbox"\n` +
                `or point to another key: pulumi config set sshPublicKeyPath ~/.ssh/<key>.pub`,
        );
    }
    return fs.readFileSync(keyPath, "utf8").trim();
}

// ---------------------------------------------------------------------------
// Lookups: architecture of the chosen instance type, an AZ that offers it,
// and the latest Ubuntu 24.04 AMI for that architecture.
// ---------------------------------------------------------------------------
const region = aws.getRegionOutput().region;

const instanceTypeInfo = aws.ec2.getInstanceTypeOutput({ instanceType });
const architecture = instanceTypeInfo.supportedArchitectures.apply((archs) =>
    archs.includes("arm64") ? "arm64" : "amd64",
);

const availabilityZone = aws.ec2
    .getInstanceTypeOfferingsOutput({
        locationType: "availability-zone",
        filters: [{ name: "instance-type", values: [instanceType] }],
    })
    .locations.apply((locations) => {
        if (locations.length === 0) {
            throw new Error(`Instance type ${instanceType} is not offered in this region.`);
        }
        return [...locations].sort()[0];
    });

const ami = aws.ec2.getAmiOutput({
    mostRecent: true,
    owners: ["099720109477"], // Canonical
    filters: [
        {
            name: "name",
            values: [pulumi.interpolate`ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-${architecture}-server-*`],
        },
        { name: "virtualization-type", values: ["hvm"] },
    ],
});

// ---------------------------------------------------------------------------
// Network: VPC + public subnet. The instance gets a public IP only so it can
// reach the internet (packages, SSM endpoints). Nothing is allowed inbound.
// ---------------------------------------------------------------------------
const vpc = new aws.ec2.Vpc(name, {
    cidrBlock: vpcCidr,
    enableDnsHostnames: true,
    enableDnsSupport: true,
    tags: tags(name),
});

const igw = new aws.ec2.InternetGateway(name, { vpcId: vpc.id, tags: tags(name) });

const subnet = new aws.ec2.Subnet(name, {
    vpcId: vpc.id,
    cidrBlock: subnetCidr,
    availabilityZone,
    tags: tags(`${name}-public`),
});

const routeTable = new aws.ec2.RouteTable(name, {
    vpcId: vpc.id,
    routes: [{ cidrBlock: "0.0.0.0/0", gatewayId: igw.id }],
    tags: tags(name),
});

const routeTableAssociation = new aws.ec2.RouteTableAssociation(name, {
    subnetId: subnet.id,
    routeTableId: routeTable.id,
});

const securityGroup = new aws.ec2.SecurityGroup(name, {
    vpcId: vpc.id,
    description: "Dev box: no inbound access, connect through SSM Session Manager",
    egress: [
        {
            description: "All outbound",
            protocol: "-1",
            fromPort: 0,
            toPort: 0,
            cidrBlocks: ["0.0.0.0/0"],
            ipv6CidrBlocks: ["::/0"],
        },
    ],
    tags: tags(name),
});

// ---------------------------------------------------------------------------
// IAM: lets the SSM agent register the instance (required for SSM sessions).
// Add more managed policies with `extraPolicyArns` (e.g. ECR read-only).
// ---------------------------------------------------------------------------
const role = new aws.iam.Role(name, {
    assumeRolePolicy: aws.iam.assumeRolePolicyForPrincipal({ Service: "ec2.amazonaws.com" }),
    tags: tags(name),
});

new aws.iam.RolePolicyAttachment(`${name}-ssm`, {
    role: role.name,
    policyArn: aws.iam.ManagedPolicy.AmazonSSMManagedInstanceCore,
});

extraPolicyArns.forEach((policyArn, i) => {
    new aws.iam.RolePolicyAttachment(`${name}-extra-${i}`, { role: role.name, policyArn });
});

const instanceProfile = new aws.iam.InstanceProfile(name, { role: role.name, tags: tags(name) });

const keyPair = new aws.ec2.KeyPair(name, {
    publicKey: readPublicKey(),
    tags: tags(name),
});

// ---------------------------------------------------------------------------
// Bootstrap script (cloud-init user data, runs once on first boot).
// ---------------------------------------------------------------------------
const shellSafe = (value: string, label: string) => {
    if (!/^[A-Za-z0-9._\/*+:-]*$/.test(value)) {
        throw new pulumi.RunError(`Config "${label}" contains unsupported characters: ${value}`);
    }
    return value;
};

const userData = fs
    .readFileSync(path.join(__dirname, "bootstrap", "user-data.sh"), "utf8")
    .replace(/\r\n/g, "\n") // a Windows checkout may add CRLF, which breaks bash on the server
    .replace(/__DEV_USER__/g, devUser)
    .replace(/__DEV_HOSTNAME__/g, sshHostAlias)
    .replace(/__NODE_VERSION__/g, shellSafe(nodeVersion, "nodeVersion"))
    .replace(/__SWAP_GB__/g, String(Math.max(0, Math.floor(swapGb))))
    .replace(/__TIMEZONE__/g, shellSafe(timezone, "timezone"))
    .replace(/__EXTRA_APT_PACKAGES__/g, extraAptPackages.map((p) => shellSafe(p, "extraAptPackages")).join(" "));

// ---------------------------------------------------------------------------
// The dev box itself.
// ---------------------------------------------------------------------------
const instance = new aws.ec2.Instance(
    name,
    {
        ami: ami.id,
        instanceType,
        subnetId: subnet.id,
        associatePublicIpAddress: true,
        vpcSecurityGroupIds: [securityGroup.id],
        iamInstanceProfile: instanceProfile.name,
        keyName: keyPair.keyName,
        userData,
        metadataOptions: {
            httpEndpoint: "enabled",
            httpTokens: "required", // IMDSv2 only
            httpPutResponseHopLimit: 2, // lets Docker containers reach instance metadata
        },
        rootBlockDevice: {
            volumeType: "gp3",
            volumeSize: volumeSizeGb,
            encrypted: true,
            deleteOnTermination: true,
            tags: tags(`${name}-root`),
        },
        tags: tags(name),
    },
    {
        dependsOn: [routeTableAssociation],
        // A newer Ubuntu AMI or an edited bootstrap script must NOT replace the
        // instance (that would wipe your work). Run `pulumi up --replace <urn>`
        // deliberately if you ever want a fresh box.
        ignoreChanges: ["ami", "userData"],
        protect,
    },
);

// ---------------------------------------------------------------------------
// Auto-stop when idle (saves money; the SSH proxy starts it again on connect).
// EC2 basic monitoring reports CPU every 5 minutes.
// ---------------------------------------------------------------------------
if (autoStopIdleMinutes > 0) {
    const periodSeconds = 300;
    const evaluationPeriods = Math.min(288, Math.max(1, Math.ceil(autoStopIdleMinutes / 5)));
    new aws.cloudwatch.MetricAlarm(`${name}-idle-stop`, {
        alarmDescription: `Stop ${name} after ~${evaluationPeriods * 5} minutes below ${idleCpuPercent}% CPU`,
        namespace: "AWS/EC2",
        metricName: "CPUUtilization",
        dimensions: { InstanceId: instance.id },
        statistic: "Average",
        period: periodSeconds,
        evaluationPeriods,
        threshold: idleCpuPercent,
        comparisonOperator: "LessThanThreshold",
        treatMissingData: "notBreaching",
        alarmActions: [pulumi.interpolate`arn:aws:automate:${region}:ec2:stop`],
        tags: tags(`${name}-idle-stop`),
    });
}

// ---------------------------------------------------------------------------
// Outputs (read by scripts/devbox.sh)
// ---------------------------------------------------------------------------
export const instanceId = instance.id;
export const awsRegion = region;
export const az = instance.availabilityZone;
export const arch = architecture;
export const amiId = instance.ami;
export const amiName = ami.name;
export const sshUser = devUser;
export const hostAlias = sshHostAlias;
export const autoStopMinutes = autoStopIdleMinutes;
export const nextSteps = pulumi.interpolate`npm run ssh-config && npm run wait && ssh ${sshHostAlias}`;
