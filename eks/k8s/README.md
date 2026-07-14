# Kubernetes Manifests — Hive Monitoring

Deploys the hive-backend application (Django + React, served by nginx) onto the
`hive-cluster` EKS cluster created in `eks/CONSOLE_SETUP.md`.

---

## Manifest overview

| File | What it creates |
|---|---|
| `namespace.yaml` | `hive` namespace that isolates all app resources |
| `serviceaccount.yaml` | `hive-backend` ServiceAccount annotated with the IRSA role ARN |
| `mysql-secret.yaml` | Template Secret with MySQL root and app credentials |
| `mysql.yaml` | MySQL 8.0 StatefulSet (20 Gi EBS volume) + ClusterIP Service |
| `deployment.yaml` | 2-replica Deployment with an init container that fetches secrets |
| `service.yaml` | ClusterIP Service routing port 80 to the pods |
| `ingress.yaml` | Internet-facing ALB that exposes the app publicly |
| `init-db.sh` | One-time script that loads `sql_init/` data into the MySQL pod |

---

## Architecture

```
Internet → ALB (ingress.yaml)
             ↓
         Service :80 (service.yaml)
             ↓
         hive-backend Deployment ×2 (deployment.yaml)
             ↓
         Service :3306 (mysql.yaml)
             ↓
         MySQL StatefulSet ×1 — 20 Gi EBS volume
```

## How secrets reach the pod

MySQL is now in-cluster. Credentials are split across two sources:

| Secret | Where stored | How accessed |
|---|---|---|
| MySQL username, password, database name | Kubernetes Secret `mysql-credentials` | Mounted as env vars in the init container |
| Django `SECRET_KEY` | SSM Parameter Store `/hive/django/secret_key` | Fetched by the init container via IRSA |

The init container combines both sources into a single `.env` file:

```
mysql-credentials (K8s Secret)          SSM /hive/django/secret_key
  username, password, database    +       (fetched via IRSA role)
          ↓                                        ↓
          └──────── init container (aws-cli) ──────┘
                            ↓
                    /secrets/.env  (emptyDir volume)
                            ↓
                         Django
```

1. The `hive-backend` ServiceAccount carries the `hive-pod-role` IRSA annotation,
   giving the init container temporary AWS credentials to call SSM.
2. DB credentials come from the `mysql-credentials` K8s Secret, injected as env vars.
3. The init container writes `/secrets/.env` containing `DATABASE_URL` and `SECRET_KEY`.
4. Django reads the file via `ENV_FILE_LOCATION=/secrets/.env`.

The `emptyDir` volume is ephemeral — it disappears when the pod is deleted and
is never written to the node's disk.

---

## Prerequisites

- `hive-cluster` is running and `kubectl` is configured:
  ```bash
  aws eks update-kubeconfig --name hive-cluster --region eu-central-1
  ```
- The ECR repository contains a built image. Build and push with:
  ```bash
  aws ecr get-login-password --region eu-central-1 \
    | docker login --username AWS --password-stdin \
        412265554969.dkr.ecr.eu-central-1.amazonaws.com

  docker build --platform linux/amd64 \
    -t 412265554969.dkr.ecr.eu-central-1.amazonaws.com/hive-backend:latest .
  docker push 412265554969.dkr.ecr.eu-central-1.amazonaws.com/hive-backend:latest
  ```
- The Django secret key exists in SSM:
  ```bash
  aws ssm get-parameter --name /hive/django/secret_key --with-decryption --region eu-central-1
  ```
  If it doesn't exist yet, create it:
  ```bash
  aws ssm put-parameter \
    --name /hive/django/secret_key \
    --type SecureString \
    --value "$(python3 -c 'import secrets; print(secrets.token_urlsafe(50))')" \
    --region eu-central-1
  ```

---

## Deploy

### Step 1 — Fill in the MySQL credentials

Edit `mysql-secret.yaml` and replace the two placeholder values, then apply it.
Do **not** commit the file with real passwords.

```bash
# Edit eks/k8s/mysql-secret.yaml — set root-password and password
kubectl apply -f eks/k8s/mysql-secret.yaml
```

### Step 2 — Apply all manifests

```bash
kubectl apply -f eks/k8s/namespace.yaml
kubectl apply -f eks/k8s/serviceaccount.yaml
kubectl apply -f eks/k8s/mysql-secret.yaml
kubectl apply -f eks/k8s/mysql.yaml
kubectl apply -f eks/k8s/deployment.yaml
kubectl apply -f eks/k8s/service.yaml
kubectl apply -f eks/k8s/ingress.yaml
```

### Step 3 — Initialise the database

Run once after MySQL is Ready. Execute from the **repo root**:

```bash
bash eks/k8s/init-db.sh
```

The script copies the `sql_init/` folder into the MySQL pod, imports the schema
and all monthly data dumps, then cleans up. It takes a few minutes depending on
dump size.

---

## Verify

**All pods:**
```bash
kubectl get pods -n hive
# Expected:
#   mysql-0                        1/1  Running
#   hive-backend-<hash>-<hash>     1/1  Running  (×2)
```

**MySQL is up:**
```bash
kubectl logs -n hive mysql-0
# Look for: "ready for connections"
```

**Backend init container fetched secrets:**
```bash
kubectl logs -n hive <hive-backend-pod> -c fetch-secrets
```

**Backend connected to the database:**
```bash
kubectl logs -n hive <hive-backend-pod>
# Look for: "Database name=hive, Database host=mysql"
```

**ALB provisioning** — takes ~2 minutes after the Ingress is applied:
```bash
kubectl get ingress -n hive
# ADDRESS column shows the ALB DNS name when ready
```

Open `http://<ALB-DNS-name>` in a browser — the React frontend should load.

---

## Update the image

After pushing a new image to ECR, restart the deployment to pull it:

```bash
kubectl rollout restart deployment/hive-backend -n hive
kubectl rollout status deployment/hive-backend -n hive
```

---

## Teardown

```bash
kubectl delete -f eks/k8s/
```

Deleting the Ingress triggers the ALB controller to remove the ALB automatically.

---

## Troubleshooting

| Symptom | Likely cause | Check |
|---|---|---|
| `mysql-0` stuck in `Pending` | No `gp2` StorageClass or EBS CSI driver not ready | `kubectl describe pvc -n hive` |
| `mysql-0` `CrashLoopBackOff` | Wrong root password in the secret | `kubectl logs -n hive mysql-0` |
| `init-db.sh` fails mid-import | Duplicate data (script run twice) | Connect to the pod and drop/recreate the `hive` database, then re-run |
| Backend `exec format error` | Image built for arm64 on Apple Silicon, nodes are x86_64 | Rebuild with `docker build --platform linux/amd64` |
| Backend pod stuck in `Init:0/1` | SSM parameter missing or IRSA role not set up | `kubectl logs -n hive <pod> -c fetch-secrets` |
| Backend `CrashLoopBackOff` | Django can't connect to MySQL (wrong credentials or MySQL not ready) | `kubectl logs -n hive <pod>` |
| Ingress ADDRESS stays empty | ALB controller not running or subnet tags missing | `kubectl logs -n kube-system -l app.kubernetes.io/name=aws-load-balancer-controller` |
| ALB health checks failing | App not yet ready on port 80 | Increase `initialDelaySeconds` in `deployment.yaml` |
