# Troubleshooting

## General cluster state

```bash
kubectl get pods -A
kubectl get svc -A
kubectl get ingress -A
kubectl get events -n shopsphere --sort-by=.lastTimestamp
```

## Pods stuck in `Pending`

Usually the MongoDB pod, waiting on its PVC.

```bash
kubectl describe pod -n shopsphere -l app=mongodb
kubectl get pvc -n shopsphere
kubectl describe pvc mongodb-pvc -n shopsphere
```

- `FailedScheduling` / no nodes with enough resources → check `kubectl get nodes` and node instance size.
- PVC stuck `Pending` → the `aws-ebs-csi-driver` add-on isn't installed or its IAM role is wrong. `setup.sh` installs this automatically; if you applied manifests manually, run:
  ```bash
  aws eks describe-addon --cluster-name <cluster> --addon-name aws-ebs-csi-driver --region <region>
  ```

## Pods stuck in `ImagePullBackOff` / `ErrImagePull`

```bash
kubectl describe pod -n shopsphere -l app=backend
```

Almost always means the image reference doesn't match what's actually in ECR — check:

```bash
kubectl get deployment backend -n shopsphere -o jsonpath='{.spec.template.spec.containers[0].image}'
aws ecr describe-images --repository-name shopsphere-backend --region <region>
```

If you applied `kubernetes/06-backend.yaml` or `07-frontend.yaml` directly instead of through `setup.sh`, they still contain the `__AWS_ACCOUNT_ID__` / `__AWS_REGION__` placeholders — always deploy through `setup.sh` (or apply the files from `kubernetes/rendered/` that it generates) instead.

## Pods `CrashLoopBackOff`

```bash
kubectl logs <pod> -n shopsphere
kubectl logs <pod> -n shopsphere --previous
```

For the backend, the most common cause is `MONGO_URI` not resolving — confirm the ConfigMap and that `mongodb-service` exists:

```bash
kubectl get configmap shopsphere-config -n shopsphere -o yaml
kubectl get svc mongodb-service -n shopsphere
```

## `/api/*` returns 502/504 through the ALB, but pods are `Running`

This was the main historical bug in this project: a single Ingress with one `healthcheck-path` annotation applied to both the frontend and backend target groups. The fix in this repo is two Ingress objects (`shopsphere-ingress-frontend`, `shopsphere-ingress-backend`) sharing one ALB via `alb.ingress.kubernetes.io/group.name`, each with its own health-check path. If you see this again:

```bash
kubectl get ingress -n shopsphere
kubectl describe ingress shopsphere-ingress-backend -n shopsphere
```

In the AWS Console, check EC2 → Target Groups → the backend target group's health check path and status. It must be `/api/health`, not `/`.

## Ingress has no ADDRESS / ALB never appears

```bash
kubectl describe ingress -n shopsphere
kubectl logs -n kube-system deployment/aws-load-balancer-controller
```

Common causes: the AWS Load Balancer Controller isn't installed or its IAM service account is missing permissions (`setup.sh` handles both); or the VPC's subnets aren't tagged for ALB discovery (`kubernetes.io/role/elb=1` on public subnets) — this is normally handled automatically by `eksctl create cluster`.

## Frontend loads but API calls fail (blank product list, login fails)

Open browser dev tools → Network tab and check what the `/api/...` request actually hit.

- If it's calling `localhost` or a stale IP directly: rebuild the frontend image — `frontend/src/utils/api.js` uses a relative `/api` base URL by design, so a hardcoded host means a stale build artifact is being served.
- If it's a 502 from nginx: `kubectl logs -n shopsphere deployment/frontend` and check the resolver line — `docker-entrypoint.k8s.sh` logs the resolver IP and backend host it configured on startup.

## HPA shows `<unknown>` for CPU targets and never scales

metrics-server isn't installed (EKS doesn't ship it by default):

```bash
kubectl get deployment metrics-server -n kube-system
kubectl top pods -n shopsphere
```

`setup.sh` installs metrics-server automatically.

## MongoDB redeploy hangs / new pod never starts

If you ever change `05-mongodb.yaml` back to the default `RollingUpdate` strategy, a redeploy will hang because the new pod can't attach the same `ReadWriteOnce` EBS volume the old pod still holds. Keep `strategy.type: Recreate` (already set), or migrate to a StatefulSet for multi-replica Mongo.

## Rollout / deployment commands

```bash
kubectl rollout status deployment/backend -n shopsphere
kubectl rollout restart deployment/backend -n shopsphere
kubectl describe deployment/backend -n shopsphere
```

## AWS-level checks

```bash
aws sts get-caller-identity
aws eks describe-cluster --name <cluster> --region <region>
aws ecr describe-repositories --region <region>
aws eks describe-addon --cluster-name <cluster> --addon-name aws-ebs-csi-driver --region <region>
```

## Starting over on just the app layer (keep the cluster)

```bash
./setup.sh --skip-build   # redeploys manifests without rebuilding/pushing images
```

## Full teardown

```bash
./setup.sh --teardown
```

Requires typing the cluster name to confirm. Never runs automatically.
