# 🛍️ ShopSphere — MERN E-Commerce on AWS EKS

A 3-tier MERN e-commerce app (MongoDB, Express, React, Node) deployable locally, via Docker Compose, or production-grade on Amazon EKS via a single script.

![ShopSphere UI](diagrams/2.jpg)
![Architecture Diagram](diagrams/1.png)

## Architecture

```
Browser
  │
  ▼
ALB (AWS Load Balancer Controller, one ALB / IngressGroup "shopsphere")
  ├── path "/"    → frontend-service → frontend pods (nginx + React build)
  └── path "/api" → backend-service  → backend pods (Node/Express)
                                             │
                                             ▼
                                      mongodb-service → mongodb pod → EBS (gp3, via PVC)
```

Frontend and backend are separate Deployments/Services in the `shopsphere` namespace. The ALB routes by path directly to each Service — the frontend's nginx also has its own `/api` reverse proxy (used for `docker-compose`/local access without an ALB in front).

## What was fixed

The original project's application code (Express routes, Mongoose models, React components, auth flow) was already correct. Every real failure traced to the deployment layer:

- Kubernetes manifests had a specific AWS account ID and region hardcoded into the image references — only worked for the original author's AWS account.
- The Ingress used one health-check path for two different backends, which the ALB applied to both target groups — the backend has no `/` route, so its ALB target group was marked unhealthy and `/api/*` failed even with healthy pods.
- The frontend's nginx config had a hardcoded CoreDNS IP guess (`10.100.0.10`) that only holds for clusters created with eksctl's default Service CIDR.
- A JWT secret was committed in plaintext.
- The MongoDB Deployment used the default `RollingUpdate` strategy against a `ReadWriteOnce` PVC, which deadlocks on redeploy.
- Required cluster add-ons (`aws-ebs-csi-driver`, `metrics-server`, AWS Load Balancer Controller) were documented as manual steps but not wired into anything you could actually run end-to-end.

See `TROUBLESHOOTING.md` for the symptom-level detail on each of these.

## Prerequisites

`setup.sh` checks for and, where possible, installs: AWS CLI, Docker, kubectl, eksctl, Helm. You need:
- An AWS account and either an existing AWS CLI profile/IAM role, or an Access Key ID + Secret Access Key with permissions for EKS, ECR, EC2, IAM (role/policy creation for IRSA), and CloudFormation (used internally by eksctl).
- Docker running locally to build images.

## Deploy to EKS

```bash
chmod +x setup.sh
./setup.sh
```

You'll be prompted for AWS auth method, region, cluster name, namespace, ECR repo prefix, image tag, node type/count — press Enter to accept the shown default at each prompt. Nothing is hardcoded and no credentials are ever written into the repo.

The script is idempotent — re-running it reuses an existing cluster, ECR repos, namespace, and add-ons rather than recreating them. It never deletes anything unless you explicitly pass `--teardown` and then type the cluster name to confirm.

`./setup.sh --skip-build` redeploys the current manifests without rebuilding/pushing images (useful after a manifest-only change).

### What it does, in order

1. Detect OS, check/install AWS CLI, Docker, kubectl, eksctl, Helm.
2. Prompt for AWS auth (reuse existing credentials, an existing profile, or enter new keys — hidden input for the secret key) and configuration (region, cluster name, namespace, ECR prefix, image tag, node type/count).
3. Validate credentials via `aws sts get-caller-identity`.
4. Create ECR repos if they don't exist; build and push backend + frontend images.
5. Create the EKS cluster if it doesn't exist (or reuse it); update kubeconfig; associate the IAM OIDC provider (required for IRSA).
6. Install required add-ons if missing: `aws-ebs-csi-driver` (IRSA-bound), `metrics-server`, AWS Load Balancer Controller (IRSA-bound, via Helm).
7. Create namespace/ConfigMap; generate a random JWT secret and create the Kubernetes Secret imperatively (never written to disk or logged).
8. Render `06-backend.yaml`/`07-frontend.yaml` with your real account ID/region/tag into `kubernetes/rendered/` (gitignored) — the checked-in files always stay placeholder-only.
9. Apply MongoDB, backend, frontend, Ingress, HPA manifests; wait for rollouts.
10. Verify nodes/pods/services/ingress; poll for the ALB hostname; run an HTTP health check against `/api/health`; optionally seed sample products.

## Deploy locally with Docker Compose

```bash
cp .env.example .env   # set JWT_SECRET
docker compose -f docker/docker-compose.yml up
# Frontend: http://localhost:3000   Backend: http://localhost:5000
curl http://localhost:3000/api/products/seed
```

## Local development (no Docker)

```bash
cd backend && cp .env.example .env && npm install && npm run dev   # http://localhost:5000
cd frontend && npm install --legacy-peer-deps && npm start          # http://localhost:3000
curl http://localhost:5000/api/products/seed
```

## Required vs. recommended AWS resources

**Required** for the app to run at all: EKS control plane + managed node group, ECR (2 repos), one ALB (via Ingress), one EBS volume (MongoDB PVC), IAM roles for the EBS CSI driver / ALB controller (IRSA).

**Recommended, not required**: CloudWatch Container Insights, AWS Secrets Manager instead of a plain Kubernetes Secret, a managed MongoDB (Atlas/DocumentDB) instead of a single self-managed pod, multi-AZ node groups for HA.

**Not created by this project** (kept out deliberately for cost): NAT Gateway beyond what eksctl's default VPC needs, RDS, OpenSearch, ElastiCache, multiple node groups. eksctl's default cluster VPC does include a NAT Gateway (~$0.045/hr + data) — this is the standard eksctl default, not something this project adds on top.

## Updating / redeploying

Change code, then:
```bash
./setup.sh                 # rebuilds, pushes, redeploys
```
Manifest-only change:
```bash
./setup.sh --skip-build
```
Or manually:
```bash
kubectl rollout restart deployment/backend -n shopsphere
kubectl rollout restart deployment/frontend -n shopsphere
```

## Troubleshooting

See `TROUBLESHOOTING.md`.

## Clean up

```bash
./setup.sh --teardown
```
Deletes the namespace, EBS volumes, EKS cluster, and ECR repos this script created. Requires typing the cluster name to confirm — never runs unattended.

## Project structure

```
shopsphere/
├── backend/                        # Express API
├── frontend/                       # React app
├── docker/                         # Dockerfiles, docker-compose, nginx configs
├── kubernetes/                     # K8s manifests (rendered/ is gitignored, generated by setup.sh)
├── setup.sh                        # single entry point: fresh machine → running app on EKS
├── .env.example
├── .gitignore / .dockerignore
├── README.md
└── TROUBLESHOOTING.md
```

---
*Built with ❤️ by **Naman Pandey** | DevOps Engineer | Cloud-Native Architecture 🚀*
