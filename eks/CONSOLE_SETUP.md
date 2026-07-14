# EKS Infrastructure Setup — AWS Console Guide

This guide walks through creating the same infrastructure defined in `eks/terraform/`
using the AWS Management Console. All resources target **eu-central-1** and account
**412265554969** unless noted otherwise.

Order matters — complete each section before moving to the next.

---

## 1. VPC

**VPC → Create VPC → VPC and more**

| Setting | Value |
|---|---|
| Name tag auto-generation | `hive` |
| IPv4 CIDR | `10.0.0.0/16` |
| Number of AZs | **2** (eu-central-1a, eu-central-1b) |
| Number of public subnets | **2** |
| Number of private subnets | **2** |
| Public subnet CIDRs | `10.0.101.0/24`, `10.0.102.0/24` |
| Private subnet CIDRs | `10.0.1.0/24`, `10.0.2.0/24` |
| NAT gateways | **1 per VPC** (single, cost-efficient) |
| VPC endpoints | none required here |
| DNS hostnames | enabled |
| DNS resolution | enabled |

After creation, add tags to each subnet so the AWS Load Balancer Controller can
discover them.

**Public subnets** — for each of the two public subnets:
- `kubernetes.io/role/elb` = `1`
- `kubernetes.io/cluster/hive-cluster` = `shared`

**Private subnets** — for each of the two private subnets:
- `kubernetes.io/role/internal-elb` = `1`
- `kubernetes.io/cluster/hive-cluster` = `shared`

To edit tags: **VPC → Subnets → select subnet → Tags tab → Manage tags**.

---

## 2. EKS Cluster

**EKS → Create cluster**

### Cluster configuration
| Setting | Value |
|---|---|
| Name | `hive-cluster` |
| Kubernetes version | `1.30` |
| Cluster service role | create a new role (wizard offers this) — accept defaults |

### Networking
| Setting | Value |
|---|---|
| VPC | `hive-vpc` (created above) |
| Subnets | select the **two private subnets** |
| Security groups | leave default (the wizard creates a cluster security group) |
| Cluster endpoint access | **Public** |

### Add-ons (leave defaults for now, you will add the EBS CSI driver after the cluster is ready)

Click **Create** and wait for the cluster status to become **Active** (~10 minutes).

---

## 3. Node Group

Once the cluster is Active: **EKS → hive-cluster → Compute tab → Add node group**

### Node group configuration
| Setting | Value |
|---|---|
| Name | `default` |
| Node IAM role | create a new role — the wizard creates `AmazonEKSNodeRole` with the right managed policies; **also attach** `AmazonEC2ContainerRegistryReadOnly` and `AmazonEBSCSIDriverPolicy` |
| AMI type | Amazon Linux 2 (x86-64) |
| Instance type | `t3.medium` |
| Disk size | 20 GiB |

### Scaling
| Setting | Value |
|---|---|
| Minimum | `2` |
| Maximum | `4` |
| Desired | `2` |

### Networking
- Subnets: select the **two private subnets**
- SSH access: disabled (use SSM Session Manager if needed)

Click **Create** and wait for nodes to reach **Ready** status.

### Attach the extra node policies

After the node group is created, go to **IAM → Roles** and find the node role
(named something like `AmazonEKSNodeRole`). Attach these two managed policies if
the wizard did not include them automatically:

- `arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly`
- `arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy`

---

## 4. EBS CSI Driver Add-on

The EBS CSI add-on has two components:
- **ebs-csi-node** (DaemonSet) — runs on each node, inherits the node IAM role, no extra setup needed
- **ebs-csi-controller** (Deployment) — runs as a regular pod, needs its **own** IRSA role to call EC2 APIs

You must create the IRSA role first, otherwise the controller crashes with
`no EC2 IMDS role found`.

### 4a. Create the EBS CSI Controller IRSA Role

You need the OIDC provider ID for your cluster first — find it at
**EKS → hive-cluster → Overview → OpenID Connect provider URL**, and copy the
hex ID at the end (e.g. `068DD5B6673A7E7214E55CF290BA2692`).

**IAM → Roles → Create role**

1. Trusted entity type: **Web identity**
2. Identity provider: the OIDC provider created in Section 6
3. Audience: `sts.amazonaws.com`
4. Condition:
   - Key: `<oidc-issuer>:sub`
   - Operator: `StringEquals`
   - Value: `system:serviceaccount:kube-system:ebs-csi-controller-sa`
5. Attach managed policy: `AmazonEBSCSIDriverPolicy`
6. Role name: `hive-ebs-csi-driver`

### 4b. Install the Add-on

**EKS → hive-cluster → Add-ons tab → Get more add-ons**

Search for **Amazon EBS CSI Driver** and select it.

| Setting | Value |
|---|---|
| Version | `v1.28.0-eksbuild.1` |
| IAM role | `hive-ebs-csi-driver` (created above) |
| Conflict resolution | Overwrite |

Click **Create**.

Verify both controller pods reach Running status:

```bash
kubectl get pods -n kube-system | grep ebs-csi-controller
# Expected: 2 pods, 6/6 Running
```

---

## 5. ECR Repository

**ECR → Create repository**

| Setting | Value |
|---|---|
| Visibility | Private |
| Repository name | `hive-backend` |
| Tag mutability | Mutable |
| Scan on push | enabled |

After creation, add a lifecycle policy to keep only the last 10 images:

**ECR → hive-backend → Lifecycle Policy → Create rule**

| Setting | Value |
|---|---|
| Rule priority | `1` |
| Rule description | `Expire images beyond the last 10` |
| Image status | Any |
| Match criteria | Image count more than `10` |
| Action | Expire |

---

## 6. OIDC Provider (required for IRSA)

IRSA (IAM Roles for Service Accounts) lets pods assume IAM roles without
node-level credentials. It requires an OIDC identity provider linked to your
cluster.

**IAM → Identity providers → Add provider**

1. Provider type: **OpenID Connect**
2. Provider URL: copy it from **EKS → hive-cluster → Overview → OpenID Connect provider URL**
   (looks like `https://oidc.eks.eu-central-1.amazonaws.com/id/EXAMPLED539D4633E`)
3. Click **Get thumbprint**
4. Audience: `sts.amazonaws.com`
5. Click **Add provider**

---

## 7. IAM Role — Hive Pod (IRSA)

This role is assumed by the `hive-backend` pods to read DB and Django secrets
from SSM Parameter Store.

**IAM → Roles → Create role**

1. Trusted entity type: **Web identity**
2. Identity provider: select the OIDC provider created above
3. Audience: `sts.amazonaws.com`
4. Condition — add a condition to scope the role to the specific service account:
   - Condition key: `<your-oidc-issuer>:sub` (replace `https://` prefix with nothing,
     e.g. `oidc.eks.eu-central-1.amazonaws.com/id/EXAMPLED539D4633E:sub`)
   - Operator: `StringEquals`
   - Value: `system:serviceaccount:hive:hive-backend`
5. Skip permissions for now — click **Next → Next**
6. Role name: `hive-pod-role`
7. Click **Create role**

Now add an inline policy to the role:

**IAM → Roles → hive-pod-role → Add permissions → Create inline policy**

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Action": ["ssm:GetParameter"],
    "Resource": [
      "arn:aws:ssm:eu-central-1:412265554969:parameter/hive/db/*",
      "arn:aws:ssm:eu-central-1:412265554969:parameter/hive/django/*"
    ]
  }]
}
```

Policy name: `hive-pod-ssm-read`

Note the role ARN — you will annotate the Kubernetes ServiceAccount with it.

---

## 8. IAM Role — AWS Load Balancer Controller (IRSA)

**IAM → Roles → Create role** (same steps as above)

1. Trusted entity type: **Web identity**
2. Identity provider: the same OIDC provider
3. Audience: `sts.amazonaws.com`
4. Condition:
   - Key: `<oidc-issuer>:sub`
   - Operator: `StringEquals`
   - Value: `system:serviceaccount:kube-system:aws-load-balancer-controller`
5. Attach managed policy: search for and attach
   `arn:aws:iam::aws:policy/AWSLoadBalancerControllerIAMPolicy`

   > If this policy does not exist in your account, download and create it from
   > the official AWS docs:
   > https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/main/docs/install/iam_policy.json
   > **IAM → Policies → Create policy → JSON** — paste the content and name it
   > `AWSLoadBalancerControllerIAMPolicy`.

6. Role name: `hive-alb-controller`

Note the role ARN — you will pass it to the Helm chart below.

---

## 9. IAM Role — CodeBuild (CI/CD)

**IAM → Roles → Create role**

1. Trusted entity: **AWS service → CodeBuild**
2. Attach managed policies:
   - `AmazonEC2ContainerRegistryPowerUser`
   - `AmazonElasticContainerRegistryPublicReadOnly`
3. Role name: `CodeBuildHiveEKSRole`

After creation, add an inline policy:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": ["eks:DescribeCluster"],
      "Resource": "arn:aws:eks:eu-central-1:412265554969:cluster/hive-cluster"
    },
    {
      "Effect": "Allow",
      "Action": ["ssm:GetParameter"],
      "Resource": [
        "arn:aws:ssm:eu-central-1:412265554969:parameter/hive/db/*",
        "arn:aws:ssm:eu-central-1:412265554969:parameter/hive/django/*"
      ]
    },
    {
      "Effect": "Allow",
      "Action": ["logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents"],
      "Resource": "arn:aws:logs:eu-central-1:412265554969:log-group:/aws/codebuild/*"
    }
  ]
}
```

Policy name: `codebuild-eks-deploy`

---

## 10. Configure kubectl

Run these commands locally (requires AWS CLI and kubectl installed):

```bash
# Point kubectl at the new cluster
aws eks update-kubeconfig --name hive-cluster --region eu-central-1

# Verify connectivity
kubectl get nodes
# Expected: two nodes in Ready state
```

---

## 11. Install AWS Load Balancer Controller (Helm)

This step requires `helm` installed locally.

```bash
# Add the EKS charts repo
helm repo add eks https://aws.github.io/eks-charts
helm repo update

# Install the controller — replace <ALB_ROLE_ARN> with the ARN from Section 8
helm install aws-load-balancer-controller eks/aws-load-balancer-controller \
  --namespace kube-system \
  --version 1.7.1 \
  --set clusterName=hive-cluster \
  --set serviceAccount.create=true \
  --set serviceAccount.name=aws-load-balancer-controller \
  --set "serviceAccount.annotations.eks\.amazonaws\.com/role-arn=<ALB_ROLE_ARN>" \
  --set region=eu-central-1 \
  --set vpcId=<VPC_ID>

# Verify pods are running
kubectl -n kube-system get pods -l app.kubernetes.io/name=aws-load-balancer-controller
```

Replace `<VPC_ID>` with the VPC ID from the console (**VPC → Your VPCs → hive-vpc**).

---

## Summary of created resources

| Resource | Name / ID |
|---|---|
| VPC | `hive-vpc` — `10.0.0.0/16` |
| EKS cluster | `hive-cluster` — k8s 1.30 |
| Node group | `default` — 2×`t3.medium` in private subnets |
| EBS CSI add-on | `v1.28.0-eksbuild.1` |
| ECR repository | `hive-backend` |
| OIDC provider | linked to `hive-cluster` |
| IAM role (pods) | `hive-pod-role` |
| IAM role (ALB controller) | `hive-alb-controller` |
| IAM role (CodeBuild) | `CodeBuildHiveEKSRole` |
| ALB controller | Helm release in `kube-system` |

Next step: apply the Kubernetes manifests from `eks/k8s/` to deploy the application.
