#!/bin/bash
# Decommissions the full Hive EKS infrastructure in the correct order:
#   Kubernetes workloads → EKS node group → EKS cluster → ECR
#   → IAM roles → OIDC provider → VPC
#
# Run from the repo root:
#   bash eks/decommission.sh

set -uo pipefail

REGION="eu-central-1"
CLUSTER_NAME="hive-cluster"
VPC_ID="vpc-0740837a683b2ee55"
ACCOUNT_ID="412265554969"
OIDC_PROVIDER="oidc.eks.${REGION}.amazonaws.com/id/068DD5B6673A7E7214E55CF290BA2692"
ECR_REPO="hive-backend"
STATE_BUCKET="hive-terraform-state-412265554969"

# ── helpers ───────────────────────────────────────────────────────────────────
log()  { echo ""; echo "══ $*"; }
info() { echo "   $*"; }

delete_role() {
  local role=$1
  info "  $role"
  for arn in $(aws iam list-attached-role-policies --role-name "$role" \
               --query 'AttachedPolicies[].PolicyArn' --output text 2>/dev/null || true); do
    [ -n "$arn" ] && aws iam detach-role-policy \
      --role-name "$role" --policy-arn "$arn" 2>/dev/null || true
  done
  for name in $(aws iam list-role-policies --role-name "$role" \
                --query 'PolicyNames[]' --output text 2>/dev/null || true); do
    [ -n "$name" ] && aws iam delete-role-policy \
      --role-name "$role" --policy-name "$name" 2>/dev/null || true
  done
  aws iam delete-role --role-name "$role" 2>/dev/null || true
}

# ── confirm ───────────────────────────────────────────────────────────────────
echo ""
echo "╔══════════════════════════════════════════════════╗"
echo "║      HIVE EKS INFRASTRUCTURE DECOMMISSION        ║"
echo "╚══════════════════════════════════════════════════╝"
echo ""
echo "This will permanently delete:"
echo "  • All Kubernetes workloads in namespace 'hive'"
echo "  • EKS cluster:       $CLUSTER_NAME"
echo "  • ECR repository:    $ECR_REPO"
echo "  • IAM roles:         hive-pod-role, hive-alb-controller, hive-ebs-csi-driver"
echo "                       CodeBuildHiveEKSRole, AmazonEKSAutoClusterRole, AmazonEKSAutoNodeRole"
echo "  • OIDC provider for $CLUSTER_NAME"
echo "  • VPC $VPC_ID (subnets, NAT gateway, IGW, route tables, security groups)"
echo ""
read -rp "Type 'yes' to confirm: " CONFIRM
[ "$CONFIRM" = "yes" ] || { echo "Aborted."; exit 0; }
echo ""

# ── 1. kubernetes resources ───────────────────────────────────────────────────
log "1/9  Deleting Kubernetes resources"
if aws eks describe-cluster --name "$CLUSTER_NAME" --region "$REGION" &>/dev/null; then
  aws eks update-kubeconfig --name "$CLUSTER_NAME" --region "$REGION" 2>/dev/null || true
  kubectl delete -f eks/k8s/ --ignore-not-found 2>/dev/null || true

  # Capture any ALB ARNs now so we can wait for them to disappear
  info "Waiting for ALB controller to remove the load balancer..."
  for i in $(seq 1 12); do
    LBS=$(aws elbv2 describe-load-balancers --region "$REGION" \
      --query "LoadBalancers[?VpcId=='$VPC_ID'].LoadBalancerArn" \
      --output text 2>/dev/null || true)
    [ -z "$LBS" ] && { info "ALB removed."; break; }
    info "  ALB still present, waiting 15s... ($i/12)"
    sleep 15
  done
else
  info "Cluster not reachable, skipping kubectl step."
fi

# ── 2. EKS node group ─────────────────────────────────────────────────────────
log "2/9  Deleting EKS node group"
aws eks delete-nodegroup \
  --cluster-name "$CLUSTER_NAME" \
  --nodegroup-name default \
  --region "$REGION" 2>/dev/null || true
info "Waiting for node group deletion (~5 min)..."
aws eks wait nodegroup-deleted \
  --cluster-name "$CLUSTER_NAME" \
  --nodegroup-name default \
  --region "$REGION" 2>/dev/null || true
info "Node group deleted."

# ── 3. EKS add-ons ────────────────────────────────────────────────────────────
log "3/9  Deleting EKS add-ons"
for addon in \
  aws-ebs-csi-driver coredns kube-proxy vpc-cni \
  eks-pod-identity-agent eks-node-monitoring-agent \
  external-dns metrics-server amazon-cloudwatch-observability; do
  aws eks delete-addon \
    --cluster-name "$CLUSTER_NAME" \
    --addon-name "$addon" \
    --region "$REGION" 2>/dev/null || true
done
info "Add-ons removed."

# ── 4. EKS cluster ────────────────────────────────────────────────────────────
log "4/9  Deleting EKS cluster"
aws eks delete-cluster --name "$CLUSTER_NAME" --region "$REGION" 2>/dev/null || true
info "Waiting for cluster deletion (~10 min)..."
aws eks wait cluster-deleted --name "$CLUSTER_NAME" --region "$REGION" 2>/dev/null || true
info "Cluster deleted."

# ── 5. ECR repository ─────────────────────────────────────────────────────────
log "5/9  Deleting ECR repository"
aws ecr delete-repository \
  --repository-name "$ECR_REPO" \
  --force \
  --region "$REGION" 2>/dev/null || true
info "ECR repository deleted."

# ── 6. IAM roles ──────────────────────────────────────────────────────────────
log "6/9  Deleting IAM roles"
for role in \
  hive-pod-role \
  hive-alb-controller \
  hive-ebs-csi-driver \
  CodeBuildHiveEKSRole \
  AmazonEKSAutoClusterRole \
  AmazonEKSAutoNodeRole; do
  delete_role "$role"
done
info "IAM roles deleted."

# ── 7. OIDC provider ──────────────────────────────────────────────────────────
log "7/9  Deleting OIDC identity provider"
aws iam delete-open-id-connect-provider \
  --open-id-connect-provider-arn \
  "arn:aws:iam::${ACCOUNT_ID}:oidc-provider/${OIDC_PROVIDER}" \
  2>/dev/null || true
info "OIDC provider deleted."

# ── 8. VPC ────────────────────────────────────────────────────────────────────
log "8/9  Deleting VPC components"

# Capture NAT gateway EIP allocation IDs before deletion
EIP_ALLOCS=$(aws ec2 describe-nat-gateways \
  --filter "Name=vpc-id,Values=$VPC_ID" "Name=state,Values=available,pending" \
  --query 'NatGateways[].NatGatewayAddresses[].AllocationId' \
  --output text --region "$REGION" 2>/dev/null || true)

info "Deleting NAT gateways..."
for ngw in $(aws ec2 describe-nat-gateways \
    --filter "Name=vpc-id,Values=$VPC_ID" "Name=state,Values=available,pending" \
    --query 'NatGateways[].NatGatewayId' \
    --output text --region "$REGION" 2>/dev/null || true); do
  aws ec2 delete-nat-gateway --nat-gateway-id "$ngw" --region "$REGION" 2>/dev/null || true
done

info "Waiting for NAT gateways to finish deleting (~90s)..."
sleep 90

info "Releasing Elastic IPs..."
for alloc in $EIP_ALLOCS; do
  [ -n "$alloc" ] && \
    aws ec2 release-address --allocation-id "$alloc" --region "$REGION" 2>/dev/null || true
done

info "Detaching and deleting Internet Gateway..."
for igw in $(aws ec2 describe-internet-gateways \
    --filters "Name=attachment.vpc-id,Values=$VPC_ID" \
    --query 'InternetGateways[].InternetGatewayId' \
    --output text --region "$REGION" 2>/dev/null || true); do
  aws ec2 detach-internet-gateway \
    --internet-gateway-id "$igw" --vpc-id "$VPC_ID" --region "$REGION" 2>/dev/null || true
  aws ec2 delete-internet-gateway \
    --internet-gateway-id "$igw" --region "$REGION" 2>/dev/null || true
done

info "Deleting available network interfaces (VPC CNI leftovers)..."
for eni in $(aws ec2 describe-network-interfaces \
    --filters "Name=vpc-id,Values=$VPC_ID" "Name=status,Values=available" \
    --query 'NetworkInterfaces[].NetworkInterfaceId' \
    --output text --region "$REGION" 2>/dev/null || true); do
  aws ec2 delete-network-interface \
    --network-interface-id "$eni" --region "$REGION" 2>/dev/null || true
done

info "Deleting subnets..."
for subnet in $(aws ec2 describe-subnets \
    --filters "Name=vpc-id,Values=$VPC_ID" \
    --query 'Subnets[].SubnetId' \
    --output text --region "$REGION" 2>/dev/null || true); do
  aws ec2 delete-subnet --subnet-id "$subnet" --region "$REGION" 2>/dev/null || true
done

info "Deleting non-main route tables..."
for rtb in $(aws ec2 describe-route-tables \
    --filters "Name=vpc-id,Values=$VPC_ID" \
    --query 'RouteTables[?!Associations[?Main==`true`]].RouteTableId' \
    --output text --region "$REGION" 2>/dev/null || true); do
  aws ec2 delete-route-table \
    --route-table-id "$rtb" --region "$REGION" 2>/dev/null || true
done

info "Deleting security groups..."
for sg in $(aws ec2 describe-security-groups \
    --filters "Name=vpc-id,Values=$VPC_ID" \
    --query 'SecurityGroups[?GroupName!=`default`].GroupId' \
    --output text --region "$REGION" 2>/dev/null || true); do
  aws ec2 delete-security-group \
    --group-id "$sg" --region "$REGION" 2>/dev/null || true
done

info "Deleting VPC..."
aws ec2 delete-vpc --vpc-id "$VPC_ID" --region "$REGION" 2>/dev/null || true
info "VPC deleted."

# ── 9. S3 Terraform state bucket (optional) ───────────────────────────────────
log "9/9  Terraform state S3 bucket"
echo ""
read -rp "   Delete S3 bucket '$STATE_BUCKET'? (yes/no): " DELETE_S3
if [ "$DELETE_S3" = "yes" ]; then
  aws s3 rm "s3://$STATE_BUCKET" --recursive --region "$REGION" 2>/dev/null || true
  aws s3api delete-bucket --bucket "$STATE_BUCKET" --region "$REGION" 2>/dev/null || true
  info "Bucket deleted."
else
  info "Skipped."
fi

# ── done ──────────────────────────────────────────────────────────────────────
echo ""
echo "╔══════════════════════════════════════════════════╗"
echo "║           Decommission complete.                 ║"
echo "╚══════════════════════════════════════════════════╝"
echo ""
echo "Verify in the AWS console:"
echo "  • EKS  → Clusters       — hive-cluster should be gone"
echo "  • EC2  → VPCs           — hive-vpc should be gone"
echo "  • ECR  → Repositories   — hive-backend should be gone"
echo "  • IAM  → Roles          — hive-* and AmazonEKSAuto* should be gone"
echo ""
echo "If the VPC deletion failed (dependency error), check:"
echo "  • EC2 → Network Interfaces — delete any remaining ENIs in the VPC"
echo "  • EC2 → Security Groups    — delete any remaining groups manually"
echo "  Then re-run: aws ec2 delete-vpc --vpc-id $VPC_ID --region $REGION"
