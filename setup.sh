#!/usr/bin/env bash
#
# setup.sh — ShopSphere: one-command path from a fresh machine to a running
# application on Amazon EKS.
#
# Usage:
#   chmod +x setup.sh
#   ./setup.sh              # install prerequisites, build, push, deploy
#   ./setup.sh --skip-build  # redeploy without rebuilding/pushing images
#   ./setup.sh --teardown    # interactively delete what THIS script created
#
# The script is idempotent: re-running it reuses existing ECR repos, EKS
# clusters, namespaces, and add-ons instead of recreating them, and it never
# runs a destructive command unless you pass --teardown and then type a
# literal confirmation phrase.

set -euo pipefail

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
K8S_DIR="$SCRIPT_DIR/kubernetes"
DOCKER_DIR="$SCRIPT_DIR/docker"
RENDERED_DIR="$SCRIPT_DIR/kubernetes/rendered"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
info()  { echo -e "${BLUE}[INFO]${NC} $*"; }
ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
err()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }
die()   { err "$*"; exit 1; }

on_error() {
  local line=$1
  err "setup.sh failed at line $line."
  err "Re-run with the same answers to resume — steps that already"
  err "succeeded (existing ECR repos, cluster, namespace, add-ons) are"
  err "detected and skipped, not recreated."
  exit 1
}
trap 'on_error $LINENO' ERR

TEARDOWN=false
SKIP_BUILD=false
for arg in "$@"; do
  case "$arg" in
    --teardown) TEARDOWN=true ;;
    --skip-build) SKIP_BUILD=true ;;
    -h|--help)
      grep '^#' "$0" | sed 's/^#//'
      exit 0
      ;;
    *) die "Unknown argument: $arg" ;;
  esac
done

# ---------------------------------------------------------------------------
# Step 1 — OS detection
# ---------------------------------------------------------------------------
OS="unknown"
case "$(uname -s)" in
  Linux*)  OS="linux" ;;
  Darwin*) OS="macos" ;;
  *) warn "Unrecognized OS ($(uname -s)) — automatic prerequisite install is unavailable. Install AWS CLI, Docker, kubectl, eksctl, and Helm manually, then re-run." ;;
esac
info "Detected OS: $OS"

# ---------------------------------------------------------------------------
# Step 2 — Prerequisite checks (and best-effort install)
# ---------------------------------------------------------------------------
have() { command -v "$1" >/dev/null 2>&1; }

install_hint() {
  echo "  See: $1"
}

ensure_aws_cli() {
  if have aws; then ok "AWS CLI found ($(aws --version 2>&1 | head -1))"; return; fi
  warn "AWS CLI not found."
  if [ "$OS" = "linux" ]; then
    info "Installing AWS CLI v2..."
    TMPD=$(mktemp -d)
    curl -sSL "https://awscli.amazonaws.com/awscli-exe-linux-$(uname -m).zip" -o "$TMPD/awscliv2.zip"
    (cd "$TMPD" && unzip -q awscliv2.zip && sudo ./aws/install)
    rm -rf "$TMPD"
  elif [ "$OS" = "macos" ]; then
    have brew && brew install awscli || die "Install Homebrew first, or install AWS CLI manually: https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html"
  else
    install_hint "https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html"
    die "Install AWS CLI, then re-run."
  fi
  have aws || die "AWS CLI install failed."
  ok "AWS CLI installed"
}

ensure_docker() {
  if have docker; then ok "Docker found"; else
    warn "Docker not found."
    install_hint "https://docs.docker.com/get-docker/"
    die "Install Docker Desktop/Engine, ensure it's running, then re-run."
  fi
  docker info >/dev/null 2>&1 || die "Docker is installed but the daemon isn't running. Start Docker and re-run."
}

ensure_kubectl() {
  if have kubectl; then ok "kubectl found"; return; fi
  warn "kubectl not found."
  if [ "$OS" = "linux" ]; then
    info "Installing kubectl..."
    curl -sSL -o /tmp/kubectl "https://s3.us-west-2.amazonaws.com/amazon-eks/1.29.0/2024-01-04/bin/linux/amd64/kubectl"
    chmod +x /tmp/kubectl && sudo mv /tmp/kubectl /usr/local/bin/kubectl
  elif [ "$OS" = "macos" ]; then
    have brew && brew install kubectl || die "Install kubectl manually: https://kubernetes.io/docs/tasks/tools/"
  else
    install_hint "https://kubernetes.io/docs/tasks/tools/"
    die "Install kubectl, then re-run."
  fi
  have kubectl || die "kubectl install failed."
  ok "kubectl installed"
}

ensure_eksctl() {
  if have eksctl; then ok "eksctl found"; return; fi
  warn "eksctl not found."
  if [ "$OS" = "linux" ]; then
    info "Installing eksctl..."
    TMPD=$(mktemp -d)
    curl -sSL "https://github.com/eksctl-io/eksctl/releases/latest/download/eksctl_Linux_amd64.tar.gz" | tar xz -C "$TMPD"
    sudo mv "$TMPD/eksctl" /usr/local/bin/
    rm -rf "$TMPD"
  elif [ "$OS" = "macos" ]; then
    have brew && brew tap eksctl-io/tap && brew install eksctl-io/tap/eksctl || die "Install eksctl manually: https://eksctl.io/installation/"
  else
    install_hint "https://eksctl.io/installation/"
    die "Install eksctl, then re-run."
  fi
  have eksctl || die "eksctl install failed."
  ok "eksctl installed"
}

ensure_helm() {
  if have helm; then ok "Helm found"; return; fi
  warn "Helm not found."
  if [ "$OS" = "linux" ] || [ "$OS" = "macos" ]; then
    info "Installing Helm..."
    curl -fsSL -o /tmp/get_helm.sh https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3
    chmod +x /tmp/get_helm.sh
    /tmp/get_helm.sh
    rm -f /tmp/get_helm.sh
  else
    install_hint "https://helm.sh/docs/intro/install/"
    die "Install Helm, then re-run."
  fi
  have helm || die "Helm install failed."
  ok "Helm installed"
}

info "=== Checking prerequisites ==="
ensure_aws_cli
ensure_docker
ensure_kubectl
ensure_eksctl
ensure_helm
have jq || warn "jq not found — a few status messages will be less pretty, but nothing depends on it."

# ---------------------------------------------------------------------------
# Step 7 (spec order) — Interactive configuration
# ---------------------------------------------------------------------------
echo ""
echo "========================================"
echo " ShopSphere — EKS Deployment Setup"
echo "========================================"
echo ""

prompt() {
  local var_name=$1 label=$2 default=$3
  local input
  if [ -n "$default" ]; then
    read -r -p "$label [$default]: " input
    input="${input:-$default}"
  else
    read -r -p "$label: " input
  fi
  printf -v "$var_name" '%s' "$input"
}

# --- AWS auth: prefer an existing profile/role; only prompt for raw keys if needed
AWS_AUTH_MODE=""
if aws sts get-caller-identity >/dev/null 2>&1; then
  ok "Existing AWS credentials detected (env vars, default profile, or instance role)."
  read -r -p "Use these existing credentials? [Y/n]: " use_existing
  use_existing="${use_existing:-Y}"
  if [[ "$use_existing" =~ ^[Yy] ]]; then
    AWS_AUTH_MODE="existing"
  fi
fi

if [ "$AWS_AUTH_MODE" != "existing" ]; then
  echo ""
  echo "No usable AWS credentials found (or you chose not to reuse them)."
  echo "Choose how to authenticate:"
  echo "  1) Use an existing named AWS CLI profile"
  echo "  2) Enter an Access Key ID / Secret Access Key now (configures a new profile)"
  read -r -p "Choice [1/2]: " auth_choice
  if [ "$auth_choice" = "1" ]; then
    prompt AWS_PROFILE_NAME "AWS profile name" "default"
    export AWS_PROFILE="$AWS_PROFILE_NAME"
    AWS_AUTH_MODE="profile"
  else
    prompt AWS_ACCESS_KEY_ID_INPUT "AWS Access Key ID" ""
    echo -n "AWS Secret Access Key (input hidden): "
    read -r -s AWS_SECRET_ACCESS_KEY_INPUT
    echo ""
    [ -n "$AWS_ACCESS_KEY_ID_INPUT" ] && [ -n "$AWS_SECRET_ACCESS_KEY_INPUT" ] || die "Access key and secret key are both required."
    prompt AWS_PROFILE_NAME "Profile name to store these under" "shopsphere"
    aws configure set aws_access_key_id "$AWS_ACCESS_KEY_ID_INPUT" --profile "$AWS_PROFILE_NAME"
    aws configure set aws_secret_access_key "$AWS_SECRET_ACCESS_KEY_INPUT" --profile "$AWS_PROFILE_NAME"
    unset AWS_ACCESS_KEY_ID_INPUT AWS_SECRET_ACCESS_KEY_INPUT
    export AWS_PROFILE="$AWS_PROFILE_NAME"
    AWS_AUTH_MODE="profile"
  fi
fi

prompt AWS_REGION "AWS Region" "ap-south-1"
export AWS_REGION
aws configure set region "$AWS_REGION" --profile "${AWS_PROFILE:-default}" >/dev/null 2>&1 || true

info "Validating AWS credentials..."
CALLER_JSON=$(aws sts get-caller-identity --output json) || die "AWS credentials are invalid. Please verify your credentials and try again."
AWS_ACCOUNT_ID=$(echo "$CALLER_JSON" | grep -o '"Account": *"[0-9]*"' | grep -o '[0-9]*')
[ -n "$AWS_ACCOUNT_ID" ] || die "Could not determine AWS Account ID from STS response."
ok "AWS credentials valid — Account: $AWS_ACCOUNT_ID, Region: $AWS_REGION"

prompt CLUSTER_NAME "EKS Cluster Name" "shopsphere-cluster"
prompt NAMESPACE "Kubernetes Namespace" "shopsphere"
prompt ECR_REPO_PREFIX "ECR Repository prefix" "shopsphere"
prompt IMAGE_TAG "Image tag" "latest"
prompt NODE_TYPE "EC2 node type for the EKS node group" "t3.medium"
prompt NODE_COUNT "Number of worker nodes" "2"

if [ "$NAMESPACE" != "shopsphere" ]; then
  warn "The nginx config baked into the frontend image and the Ingress manifests assume namespace 'shopsphere' for backend DNS (backend-service.shopsphere.svc.cluster.local)."
  warn "Using a different namespace requires also changing BACKEND_SERVICE_HOST in kubernetes/07-frontend.yaml. Proceeding with 'shopsphere' is strongly recommended."
fi

# ---------------------------------------------------------------------------
# --teardown handling (explicit, confirmed, never automatic)
# ---------------------------------------------------------------------------
if [ "$TEARDOWN" = true ]; then
  echo ""
  warn "TEARDOWN requested. This will delete:"
  echo "  - Kubernetes namespace: $NAMESPACE (all app resources in it)"
  echo "  - EKS cluster: $CLUSTER_NAME (if it exists)"
  echo "  - ECR repositories: ${ECR_REPO_PREFIX}-backend, ${ECR_REPO_PREFIX}-frontend"
  echo "  - EBS volumes tagged for this cluster"
  echo ""
  read -r -p "Type the cluster name ('$CLUSTER_NAME') to confirm deletion, anything else cancels: " confirm
  if [ "$confirm" != "$CLUSTER_NAME" ]; then
    die "Confirmation did not match. Aborting teardown — nothing was deleted."
  fi
  kubectl delete namespace "$NAMESPACE" --ignore-not-found=true || true
  info "Deleting EBS volumes tagged for cluster $CLUSTER_NAME..."
  VOL_IDS=$(aws ec2 describe-volumes --region "$AWS_REGION" \
    --filters "Name=tag:kubernetes.io/cluster/${CLUSTER_NAME},Values=owned" \
    --query "Volumes[*].VolumeId" --output text || true)
  for v in $VOL_IDS; do aws ec2 delete-volume --volume-id "$v" --region "$AWS_REGION" || true; done
  eksctl delete cluster --name "$CLUSTER_NAME" --region "$AWS_REGION" || true
  aws ecr delete-repository --repository-name "${ECR_REPO_PREFIX}-backend" --force --region "$AWS_REGION" || true
  aws ecr delete-repository --repository-name "${ECR_REPO_PREFIX}-frontend" --force --region "$AWS_REGION" || true
  ok "Teardown complete."
  exit 0
fi

# ---------------------------------------------------------------------------
# Step: ECR repositories (idempotent)
# ---------------------------------------------------------------------------
ensure_ecr_repo() {
  local repo=$1
  if aws ecr describe-repositories --repository-names "$repo" --region "$AWS_REGION" >/dev/null 2>&1; then
    ok "ECR repository '$repo' already exists"
  else
    info "Creating ECR repository '$repo'..."
    aws ecr create-repository --repository-name "$repo" --region "$AWS_REGION" \
      --image-scanning-configuration scanOnPush=true >/dev/null
    ok "Created ECR repository '$repo'"
  fi
}

BACKEND_REPO="${ECR_REPO_PREFIX}-backend"
FRONTEND_REPO="${ECR_REPO_PREFIX}-frontend"
ECR_HOST="${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"

if [ "$SKIP_BUILD" = false ]; then
  info "=== ECR setup ==="
  ensure_ecr_repo "$BACKEND_REPO"
  ensure_ecr_repo "$FRONTEND_REPO"

  info "Authenticating Docker with ECR..."
  aws ecr get-login-password --region "$AWS_REGION" | docker login --username AWS --password-stdin "$ECR_HOST"

  info "=== Building images ==="
  docker build -t "${BACKEND_REPO}:${IMAGE_TAG}" -f "$DOCKER_DIR/Dockerfile.backend" "$SCRIPT_DIR"
  docker build -t "${FRONTEND_REPO}:${IMAGE_TAG}" -f "$DOCKER_DIR/Dockerfile.frontend.k8s" "$SCRIPT_DIR"

  docker tag "${BACKEND_REPO}:${IMAGE_TAG}" "${ECR_HOST}/${BACKEND_REPO}:${IMAGE_TAG}"
  docker tag "${FRONTEND_REPO}:${IMAGE_TAG}" "${ECR_HOST}/${FRONTEND_REPO}:${IMAGE_TAG}"

  info "=== Pushing images to ECR ==="
  docker push "${ECR_HOST}/${BACKEND_REPO}:${IMAGE_TAG}"
  docker push "${ECR_HOST}/${FRONTEND_REPO}:${IMAGE_TAG}"
  ok "Images pushed"
else
  warn "--skip-build: reusing whatever image tag '$IMAGE_TAG' already exists in ECR."
fi

# ---------------------------------------------------------------------------
# Step: EKS cluster (create or connect)
# ---------------------------------------------------------------------------
info "=== EKS cluster ==="
if aws eks describe-cluster --name "$CLUSTER_NAME" --region "$AWS_REGION" >/dev/null 2>&1; then
  ok "EKS cluster '$CLUSTER_NAME' already exists — reusing it"
else
  info "Creating EKS cluster '$CLUSTER_NAME' (this takes 15-20 minutes)..."
  echo "  Nodes: $NODE_COUNT x $NODE_TYPE"
  echo "  Cost note: this provisions EC2 worker nodes, a managed control plane"
  echo "  (~\$0.10/hr), and by default a NAT Gateway for the VPC (~\$0.045/hr"
  echo "  + data). These are the minimum required for a working EKS cluster;"
  echo "  see README.md for cost-reduction options."
  eksctl create cluster \
    --name "$CLUSTER_NAME" \
    --region "$AWS_REGION" \
    --nodegroup-name workers \
    --node-type "$NODE_TYPE" \
    --nodes "$NODE_COUNT" \
    --managed \
    --with-oidc
  ok "EKS cluster created"
fi

info "Updating kubeconfig..."
aws eks update-kubeconfig --region "$AWS_REGION" --name "$CLUSTER_NAME" >/dev/null
kubectl get nodes >/dev/null 2>&1 || die "kubectl cannot reach the cluster after update-kubeconfig. Check your AWS permissions (eks:DescribeCluster, eks:AccessKubernetesApi)."
ok "kubectl connected — $(kubectl get nodes --no-headers | wc -l | tr -d ' ') node(s) found"

# Ensure IAM OIDC provider is associated (required for IRSA below)
OIDC_ID=$(aws eks describe-cluster --name "$CLUSTER_NAME" --region "$AWS_REGION" \
  --query "cluster.identity.oidc.issuer" --output text | sed 's|https://||')
if aws iam list-open-id-connect-providers --query "OpenIDConnectProviderList[*].Arn" --output text | grep -q "$OIDC_ID"; then
  ok "IAM OIDC provider already associated"
else
  info "Associating IAM OIDC provider (required for IRSA)..."
  eksctl utils associate-iam-oidc-provider --cluster "$CLUSTER_NAME" --region "$AWS_REGION" --approve
fi

# ---------------------------------------------------------------------------
# Step: Required add-ons
# ---------------------------------------------------------------------------
info "=== Required add-ons ==="

# --- EBS CSI driver (required: MongoDB PVC won't provision without it) ---
if aws eks describe-addon --cluster-name "$CLUSTER_NAME" --addon-name aws-ebs-csi-driver --region "$AWS_REGION" >/dev/null 2>&1; then
  ok "aws-ebs-csi-driver add-on already installed"
else
  info "Installing aws-ebs-csi-driver add-on (required for MongoDB persistent storage)..."
  EBS_SA_ROLE_NAME="AmazonEKS_EBS_CSI_DriverRole_${CLUSTER_NAME}"
  if ! aws iam get-role --role-name "$EBS_SA_ROLE_NAME" >/dev/null 2>&1; then
    eksctl create iamserviceaccount \
      --name ebs-csi-controller-sa \
      --namespace kube-system \
      --cluster "$CLUSTER_NAME" \
      --region "$AWS_REGION" \
      --role-name "$EBS_SA_ROLE_NAME" \
      --attach-policy-arn arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy \
      --approve --role-only
  fi
  EBS_ROLE_ARN="arn:aws:iam::${AWS_ACCOUNT_ID}:role/${EBS_SA_ROLE_NAME}"
  aws eks create-addon --cluster-name "$CLUSTER_NAME" --addon-name aws-ebs-csi-driver \
    --service-account-role-arn "$EBS_ROLE_ARN" --region "$AWS_REGION" >/dev/null
  info "Waiting for aws-ebs-csi-driver add-on to become active..."
  aws eks wait addon-active --cluster-name "$CLUSTER_NAME" --addon-name aws-ebs-csi-driver --region "$AWS_REGION"
  ok "aws-ebs-csi-driver installed"
fi

# --- metrics-server (required: HPAs need it for CPU metrics) ---
if kubectl get deployment metrics-server -n kube-system >/dev/null 2>&1; then
  ok "metrics-server already installed"
else
  info "Installing metrics-server (required for HPA CPU autoscaling)..."
  kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
  kubectl rollout status deployment/metrics-server -n kube-system --timeout=120s || warn "metrics-server rollout did not finish in time — check 'kubectl get pods -n kube-system'."
fi

# --- AWS Load Balancer Controller (required: Ingress -> ALB) ---
if helm status aws-load-balancer-controller -n kube-system >/dev/null 2>&1; then
  ok "aws-load-balancer-controller already installed"
else
  info "Installing AWS Load Balancer Controller (required for the Ingress/ALB)..."
  ALB_POLICY_NAME="AWSLoadBalancerControllerIAMPolicy-${CLUSTER_NAME}"
  ALB_POLICY_ARN="arn:aws:iam::${AWS_ACCOUNT_ID}:policy/${ALB_POLICY_NAME}"
  if ! aws iam get-policy --policy-arn "$ALB_POLICY_ARN" >/dev/null 2>&1; then
    curl -sSL -o /tmp/alb-iam-policy.json https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/v2.5.0/docs/install/iam_policy.json
    aws iam create-policy --policy-name "$ALB_POLICY_NAME" --policy-document file:///tmp/alb-iam-policy.json >/dev/null
    rm -f /tmp/alb-iam-policy.json
  fi
  if ! kubectl get sa aws-load-balancer-controller -n kube-system >/dev/null 2>&1; then
    eksctl create iamserviceaccount \
      --cluster="$CLUSTER_NAME" \
      --namespace=kube-system \
      --name=aws-load-balancer-controller \
      --attach-policy-arn="$ALB_POLICY_ARN" \
      --region="$AWS_REGION" \
      --approve
  fi
  helm repo add eks https://aws.github.io/eks-charts >/dev/null 2>&1 || true
  helm repo update >/dev/null
  VPC_ID=$(aws eks describe-cluster --name "$CLUSTER_NAME" --region "$AWS_REGION" --query "cluster.resourcesVpcConfig.vpcId" --output text)
  helm install aws-load-balancer-controller eks/aws-load-balancer-controller \
    --namespace kube-system \
    --set clusterName="$CLUSTER_NAME" \
    --set serviceAccount.create=false \
    --set serviceAccount.name=aws-load-balancer-controller \
    --set region="$AWS_REGION" \
    --set vpcId="$VPC_ID"
  kubectl rollout status deployment/aws-load-balancer-controller -n kube-system --timeout=180s
  ok "AWS Load Balancer Controller installed"
fi

# ---------------------------------------------------------------------------
# Step: Namespace, ConfigMap, Secret
# ---------------------------------------------------------------------------
info "=== Kubernetes application resources ==="

if kubectl get namespace "$NAMESPACE" >/dev/null 2>&1; then
  ok "Namespace '$NAMESPACE' already exists"
else
  kubectl apply -f "$K8S_DIR/01-namespace.yaml"
  ok "Namespace '$NAMESPACE' created"
fi

kubectl apply -f "$K8S_DIR/02-configmap.yaml"

# Secret: generated at deploy time, applied imperatively — never written to
# a committed file, never echoed to the terminal or logs.
if kubectl get secret shopsphere-secret -n "$NAMESPACE" >/dev/null 2>&1; then
  ok "Secret 'shopsphere-secret' already exists — leaving it as-is (existing JWTs stay valid)"
else
  info "Generating a random JWT secret..."
  JWT_SECRET_VALUE=$(openssl rand -base64 48)
  kubectl create secret generic shopsphere-secret \
    --namespace "$NAMESPACE" \
    --from-literal=JWT_SECRET="$JWT_SECRET_VALUE" >/dev/null
  unset JWT_SECRET_VALUE
  ok "Secret 'shopsphere-secret' created"
fi

kubectl apply -f "$K8S_DIR/04-storage.yaml"

# ---------------------------------------------------------------------------
# Step: Render manifests with real image references (never edit source files)
# ---------------------------------------------------------------------------
info "Rendering manifests with your ECR image references..."
mkdir -p "$RENDERED_DIR"
for f in 06-backend.yaml 07-frontend.yaml; do
  sed \
    -e "s|__AWS_ACCOUNT_ID__|${AWS_ACCOUNT_ID}|g" \
    -e "s|__AWS_REGION__|${AWS_REGION}|g" \
    -e "s|__ECR_REPO_PREFIX__|${ECR_REPO_PREFIX}|g" \
    -e "s|__IMAGE_TAG__|${IMAGE_TAG}|g" \
    "$K8S_DIR/$f" > "$RENDERED_DIR/$f"
done

# ---------------------------------------------------------------------------
# Step: Deploy
# ---------------------------------------------------------------------------
kubectl apply -f "$K8S_DIR/05-mongodb.yaml"
kubectl apply -f "$RENDERED_DIR/06-backend.yaml"
kubectl apply -f "$RENDERED_DIR/07-frontend.yaml"
kubectl apply -f "$K8S_DIR/08-ingress.yaml"
kubectl apply -f "$K8S_DIR/09-hpa.yaml"

info "Waiting for deployments to become ready (this can take a few minutes)..."
kubectl rollout status deployment/mongodb -n "$NAMESPACE" --timeout=180s || {
  err "MongoDB deployment failed to become ready."
  echo "Run: kubectl describe pod -n $NAMESPACE -l app=mongodb"
  echo "     kubectl logs -n $NAMESPACE -l app=mongodb"
  exit 1
}
kubectl rollout status deployment/backend -n "$NAMESPACE" --timeout=180s || {
  err "Backend deployment failed to become ready."
  echo "Run: kubectl describe pod -n $NAMESPACE -l app=backend"
  echo "     kubectl logs -n $NAMESPACE -l app=backend"
  exit 1
}
kubectl rollout status deployment/frontend -n "$NAMESPACE" --timeout=180s || {
  err "Frontend deployment failed to become ready."
  echo "Run: kubectl describe pod -n $NAMESPACE -l app=frontend"
  echo "     kubectl logs -n $NAMESPACE -l app=frontend"
  exit 1
}
ok "All deployments ready"

# ---------------------------------------------------------------------------
# Step: Verification
# ---------------------------------------------------------------------------
info "=== Verifying ==="
echo "--- Nodes ---"; kubectl get nodes
echo "--- Pods ---"; kubectl get pods -n "$NAMESPACE"
echo "--- Services ---"; kubectl get svc -n "$NAMESPACE"
echo "--- Ingress ---"; kubectl get ingress -n "$NAMESPACE"

info "Waiting for the ALB hostname to be assigned (typically 2-3 minutes)..."
ALB_URL=""
for i in $(seq 1 30); do
  ALB_URL=$(kubectl get ingress shopsphere-ingress-frontend -n "$NAMESPACE" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)
  [ -n "$ALB_URL" ] && break
  sleep 10
done

if [ -z "$ALB_URL" ]; then
  warn "ALB hostname not assigned yet. Check later with:"
  echo "  kubectl get ingress -n $NAMESPACE"
else
  ok "Application URL: http://$ALB_URL"
  info "Running health check (ALB DNS can take a few more minutes to propagate)..."
  for i in $(seq 1 12); do
    if curl -sf "http://$ALB_URL/api/health" >/dev/null 2>&1; then
      ok "Backend health check passed"
      break
    fi
    sleep 10
  done
  curl -sf "http://$ALB_URL/api/health" >/dev/null 2>&1 || warn "Health check did not pass yet — this is often just DNS propagation. Retry: curl http://$ALB_URL/api/health"

  echo ""
  read -r -p "Seed sample products now? [Y/n]: " do_seed
  do_seed="${do_seed:-Y}"
  if [[ "$do_seed" =~ ^[Yy] ]]; then
    curl -sf "http://$ALB_URL/api/products/seed" && ok "Products seeded" || warn "Seed request failed — try later: curl http://$ALB_URL/api/products/seed"
  fi
fi

# ---------------------------------------------------------------------------
# Done
# ---------------------------------------------------------------------------
echo ""
echo "========================================"
ok "Deployment complete"
echo "========================================"
[ -n "$ALB_URL" ] && echo "  App URL:      http://$ALB_URL"
echo "  Namespace:    $NAMESPACE"
echo "  Cluster:      $CLUSTER_NAME ($AWS_REGION)"
echo ""
echo "Useful commands:"
echo "  kubectl get all -n $NAMESPACE"
echo "  kubectl logs -f -n $NAMESPACE deployment/backend"
echo "  kubectl logs -f -n $NAMESPACE deployment/frontend"
echo "  kubectl get hpa -n $NAMESPACE"
echo ""
echo "See TROUBLESHOOTING.md for more."
echo "To tear everything down: ./setup.sh --teardown"
