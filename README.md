# Apache Airflow on Kubernetes (official Helm chart) with TOTP 2FA + DagSmith

Deployment project for Apache Airflow **3.4.1** on Kubernetes using the official
[`airflow/airflow`](https://airflow.apache.org/docs/helm-chart/stable/index.html) Helm chart
(`1.22.0`), with:

- **Mandatory Google Authenticator (TOTP) two-factor authentication** on every web login and
  token-issuing path (`/auth/login/`, `/auth/token`, `/auth/token/cli`, and the legacy
  `/api/v1/security/login` endpoint). Implemented by the `totp_auth` package baked into the custom
  image (`TotpFabAuthManager` + `TotpSecurityManager`).
- **DagSmith** visual DAG editor ([dagsmith.com](https://dagsmith.com/)) installed from PyPI as
  the pinned package `airflow-dagsmith==0.2.0`. It registers itself through the
  `airflow.plugins` entry point and exposes `/dagsmith` inside the Airflow UI.
- **Static PV/PVC storage** for DAGs, logs, PostgreSQL and Redis (no dynamic provisioner required).
- **External pre-created Kubernetes Secrets** — no credentials are stored in Git.
- **Argo CD Applications** (separate infra and Airflow applications; the Airflow app is a
  multi-source Helm Application using `helm/override.yaml` from this repository).
- **Argo Workflows smoke test** (`v4.1.7`) with executor RBAC and a two-step workflow that checks
  basic pod execution and the custom Airflow image's pinned packages.
- **Embedded PostgreSQL 16 and Redis 7.2**, CeleryExecutor with a standalone dag-processor,
  scheduler, triggerer and api-server.

## Repository layout

```
airflow-totp-k8s-main/
├── app/
│   ├── Dockerfile                 # apache/airflow:3.4.1 + pyotp + segno + airflow-dagsmith
│   ├── config/webserver_config.py # FAB SECURITY_MANAGER_CLASS (TOTP)
│   ├── dags/                      # seed directory; runtime DAGs live on the DAGs PVC
│   └── totp_auth/                 # TOTP auth manager, security manager, views, store, templates
├── argo/
│   ├── infra-application.yaml     # Argo CD Application for k8s/ (namespace + PV/PVC)
│   └── application.yaml           # Argo CD multi-source Helm Application for Airflow
├── argo-workflows/
│   ├── rbac.yaml                  # executor Role/RoleBinding for workflowtaskresults (namespace argo)
│   └── smoke-test.yaml            # Argo Workflows DAG smoke test (hello + verify Airflow image)
├── examples/
│   ├── generate-secrets.sh        # generates and applies random Kubernetes Secrets
│   └── secrets.yaml.example       # template only — contains placeholders, no real secrets
├── helm/
│   └── override.yaml              # official chart values override (TOTP, DagSmith, storage, secrets)
├── k8s/
│   ├── namespace.yaml             # namespace "airflow"
│   └── pv-pvc.yaml                # static PV/PVCs (hostPath)
├── scripts/
│   ├── build-image.sh             # build (and optionally push) the custom image
│   └── prepare-hostpaths.sh       # create/chown the hostPath directories on the node
└── README.md
```

## Prerequisites

- Kubernetes cluster (single-node clusters such as k3s, kind, k3d, minikube, or a single VM work
  best with the bundled hostPath PVs — see [Storage](#storage-and-persistent-volumes)).
- `kubectl`, Helm 3.14+ (or Helm 4), and Argo CD installed in the `argocd` namespace (for the GitOps
  path).
- Docker for building the custom image, and permission to push to your registry.
- `openssl` and `python3` for `examples/generate-secrets.sh`.

## 1. Build and push the custom image

The image extends `apache/airflow:3.4.1` with pinned `pyotp==2.12.5`, `segno==1.6.6` and
`airflow-dagsmith==0.2.0`, and copies `totp_auth` plus `config/webserver_config.py`:

```bash
./scripts/build-image.sh          # builds ghcr.io/mehrabix/airflow-totp:3.4.1-dagsmith
PUSH=1 ./scripts/build-image.sh   # build and docker push
```

Or manually:

```bash
docker build -t ghcr.io/mehrabix/airflow-totp:3.4.1-dagsmith ./app
docker push ghcr.io/mehrabix/airflow-totp:3.4.1-dagsmith
```

If you publish to a different registry/repository/tag, update `images.airflow.repository`,
`images.airflow.tag` and `defaultAirflowTag` in [`helm/override.yaml`](helm/override.yaml). If the
image is in a private registry, configure an `imagePullSecret` through the chart's
`images.airflowPullSecretName` value.

## 2. Prepare host paths on the Kubernetes node

The static PVs in `k8s/pv-pvc.yaml` use hostPath directories under `/var/lib/airflow`:

| Path | Claim | Owner / purpose |
| --- | --- | --- |
| `/var/lib/airflow/dags` | `airflow-dags-pvc` (5Gi, RWX) | `50000:0` — Airflow DAG bundle; writable by api-server for DagSmith |
| `/var/lib/airflow/logs` | `airflow-logs-pvc` (10Gi, RWX) | `50000:0` — shared task/scheduler logs |
| `/var/lib/airflow/postgres` | `airflow-postgres-pvc` (10Gi, RWO) | `1001:1001` — embedded PostgreSQL data |
| `/var/lib/airflow/redis` | `airflow-redis-pvc` (2Gi, RWO) | `0:0` — embedded Redis data (chart runs Redis as UID 0) |

On the node that will run the Airflow pods (for kind/k3d/minikube, execute inside the node
container or create the same directories on the node):

```bash
sudo ./scripts/prepare-hostpaths.sh
```

The api-server also runs a `fix-dags-permissions` init container that re-applies
`chown -R 50000:0` / `g+rwX` on the mounted DAGs PVC, so DagSmith can always write deployed DAGs.

## 3. Create the Kubernetes Secrets

Create the namespace, PVs/PVCs, and secrets before syncing the Airflow Helm Application.

```bash
# Option A (Argo CD): apply the infra Application first and wait for PVCs to bind
kubectl apply -f argo/infra-application.yaml
kubectl -n airflow wait --for=jsonpath='{.status.phase}'=Bound pvc/airflow-dags-pvc \
  pvc/airflow-logs-pvc pvc/airflow-postgres-pvc pvc/airflow-redis-pvc --timeout=120s

# Option B (plain kubectl / Helm)
kubectl apply -f k8s/namespace.yaml
kubectl apply -f k8s/pv-pvc.yaml
```

Generate and apply strong random secrets (nothing is written to disk or printed):

```bash
./examples/generate-secrets.sh
```

The script creates these Secrets in namespace `airflow` (matching `helm/override.yaml`):

| Secret | Keys | Used for |
| --- | --- | --- |
| `airflow-fernet-key` | `fernet-key` | Airflow Fernet key (encrypts TOTP enrollments at rest) |
| `airflow-jwt-secret` | `jwt-secret` | API auth JWT signing |
| `airflow-api-secret-key` | `api-secret-key` | Airflow API secret key |
| `airflow-postgres-secret` | `postgres-password`, `password`, `replication-password` | Embedded PostgreSQL |
| `airflow-metadata-secret` | `connection` | `postgresql+psycopg://postgres:...@airflow-postgresql:5432/postgres` |
| `airflow-result-backend-secret` | `connection` | Celery result backend (same PostgreSQL) |
| `airflow-redis-secret` | `password` | Embedded Redis auth |
| `airflow-broker-url-secret` | `connection` | `redis://:...@airflow-redis:6379/0` |
| `airflow-admin-secret` | `username`, `password`, `email` | Initial admin created by `airflow-create-user` Job |

To manage secrets manually, copy [`examples/secrets.yaml.example`](examples/secrets.yaml.example)
to `examples/secrets.yaml` (git-ignored), replace every placeholder, and `kubectl apply -f` it.
Never commit real secrets. Re-running `generate-secrets.sh` refuses to overwrite existing Secrets
unless `FORCE=1` is set; rotating credentials after PostgreSQL has initialized requires extra care,
and changing `fernet-key` invalidates stored TOTP enrollments.

## 4. Point Argo CD at your Git repository

Both Application manifests contain the placeholder repository URL:

```
https://github.com/mehrabix/airflow-totp-k8s.git
```

Push this project to your Git repository and update `spec.source.repoURL` /
`spec.sources[1].repoURL` and `targetRevision` in:

- [`argo/infra-application.yaml`](argo/infra-application.yaml) (paths `k8s/`)
- [`argo/application.yaml`](argo/application.yaml) (values ref `$values/helm/override.yaml`)

Then apply them in order:

```bash
kubectl apply -f argo/infra-application.yaml

# Wait for the airflow namespace and all PVCs to be Bound (the infra app may take a few seconds)
kubectl -n airflow get pvc

kubectl apply -f argo/application.yaml
```

The Airflow Application syncs the official chart `airflow` version `1.22.0` from
`https://airflow.apache.org` with `helm/override.yaml` from your repository. Argo CD then renders
and applies the Deployments, StatefulSets (PostgreSQL/Redis), Services, ConfigMaps, ServiceAccounts,
and the two bootstrap Jobs (`airflow-run-airflow-migrations` and `airflow-create-user`).

Bootstrap Jobs use `useHelmHooks: false` and no `ttlSecondsAfterFinished`, so Argo CD tracks them
as normal resources and does not treat completed Jobs as hooks that need recreating. Credentials
for the create-user Job come from `airflow-admin-secret` via `$(ENV)` argument expansion rather
than literal values in `helm/override.yaml`. If you later change a Job's pod template, delete the
old Job before syncing so it can be recreated.

### Alternative: plain Helm (without Argo CD)

After steps 2 and 3 (namespace, PV/PVCs, Secrets) are done:

```bash
helm repo add airflow https://airflow.apache.org
helm repo update
helm upgrade --install airflow airflow/airflow \
  --version 1.22.0 \
  --namespace airflow \
  -f helm/override.yaml
```

## 5. Verify and access

```bash
kubectl -n airflow get pods,jobs,pvc,svc
kubectl -n airflow logs job/airflow-run-airflow-migrations
kubectl -n airflow logs job/airflow-create-user
```

Wait until the api-server, scheduler, dag-processor, worker, triggerer, PostgreSQL and Redis pods
are Ready and both Jobs succeeded. Then port-forward the API server (which serves the Airflow 3
UI and API):

```bash
kubectl -n airflow port-forward svc/airflow-api-server 8080:8080
```

- URL: <http://localhost:8080>
- Username: from `airflow-admin-secret` (default `airflow`)
- Password: retrieve from the Secret:

```bash
kubectl -n airflow get secret airflow-admin-secret -o jsonpath='{.data.username}' | base64 -d; echo
kubectl -n airflow get secret airflow-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo
```

### First login (TOTP enrollment)

1. Open <http://localhost:8080> and sign in with the admin username and password.
2. A **Set up two-factor authentication** page shows a QR code (Google Authenticator or any
   compatible TOTP app).
3. Scan the QR code (or enter the displayed key manually).
4. Enter the 6-digit code to finish enrollment and sign in.

No session or API token is issued until the code is verified. On later logins, after the password
you must enter the current 6-digit TOTP code. Each 30-second time step is single-use, so wait for
the next code if you sign in again within the same window. Pending logins expire after 5 minutes
and allow at most 5 failed code attempts.

Per-user TOTP secrets are stored in the metadata database table `airflow_totp_enrollment`,
encrypted with `airflow-fernet-key`. The table is created automatically on first use.

### API tokens

All token-issuing endpoints require `totp_code` in addition to username and password, and the user
must have completed TOTP enrollment in the UI first:

```bash
curl -s -X POST http://localhost:8080/auth/token \
  -H 'Content-Type: application/json' \
  -d '{"username":"airflow","password":"<password>","totp_code":"123456"}'
```

The same requirement applies to `/auth/token/cli` and the legacy `/api/v1/security/login` endpoint.

### Reset TOTP for a user

If a user loses their authenticator device, delete their enrollment and invalidate existing
sessions/JWT tokens, then have them sign in again to enroll a new device:

```bash
kubectl -n airflow exec airflow-postgresql-0 -- bash -c '
  PGPASSWORD="$POSTGRES_PASSWORD" psql -U postgres -d postgres \
    -c "DELETE FROM airflow_totp_enrollment WHERE user_id = (SELECT id FROM ab_user WHERE username = '\''airflow'\'');" \
    -c "DELETE FROM session;" \
    -c "UPDATE ab_user SET token_generation = token_generation + 1;"
'
```

Keep `airflow-fernet-key` stable. If it changes, stored TOTP secrets cannot be decrypted and all
rows in `airflow_totp_enrollment` must be deleted so users can re-enroll.

## Argo Workflows smoke test

Argo Workflows is the workflow engine (independent of the Argo CD GitOps Applications in `argo/`).
The official install manifest installs the controller and server; the manifests in
`argo-workflows/` provide executor RBAC and a minimal smoke test for the Airflow image.

Install the official Argo Workflows `v4.1.7` manifest into namespace `argo` (server-side apply
avoids the CRD annotation size limit):

```bash
kubectl create namespace argo --dry-run=client -o yaml | kubectl apply -f -
kubectl apply --server-side --force-conflicts -f \
  https://github.com/argoproj/argo-workflows/releases/download/v4.1.7/install.yaml
kubectl -n argo rollout status deploy/workflow-controller --timeout=180s
kubectl -n argo rollout status deploy/argo-server --timeout=180s
```

On a local cluster where images are preloaded instead of pulled, load
`quay.io/argoproj/workflow-controller:v4.1.7`, `quay.io/argoproj/argocli:v4.1.7`,
`quay.io/argoproj/argoexec:v4.1.7`, `busybox:1.36`, and the custom Airflow image into the node's
container runtime first.

The official `install.yaml` does not bind executor permissions to the `default` ServiceAccount.
Apply the minimal executor Role/RoleBinding (the workflow does not set `serviceAccountName: argo`,
which would otherwise be forbidden), then submit the smoke workflow:

```bash
kubectl apply -f argo-workflows/rbac.yaml
kubectl -n argo create -f argo-workflows/smoke-test.yaml
```

The workflow runs two steps: `hello` (BusyBox container execution) and `verify-airflow-image`
(which asserts `airflow-dagsmith==0.2.0`, `pyotp==2.12.5`, `segno==1.6.6` and the TOTP auth
manager modules in `ghcr.io/mehrabix/airflow-totp:3.4.1-dagsmith`). Watch it and inspect logs:

```bash
kubectl -n argo get workflows
WF=$(kubectl -n argo get workflows -o jsonpath='{.items[-1].metadata.name}')
kubectl -n argo wait --for=jsonpath='{.status.phase}'=Succeeded workflow/"$WF" --timeout=180s
kubectl -n argo get pods -l workflows.argoproj.io/workflow="$WF"
kubectl -n argo logs -l workflows.argoproj.io/workflow="$WF" -c main --tail=-1
```

A successful run shows workflow phase `Succeeded`, with `hello` and `verify-airflow-image` both
`Succeeded`. Remove the test workflow when done:

```bash
kubectl -n argo delete workflow "$WF"
```

## DagSmith in Kubernetes

DagSmith is installed in the custom image (`airflow-dagsmith==0.2.0`) and configured in
`helm/override.yaml` under `config.dagsmith` (rendered as the `[dagsmith]` section of
`airflow.cfg`):

```yaml
config:
  dagsmith:
    deploy_enabled: "True"
    editors: ""        # optional comma-separated Airflow usernames
    deployers: ""      # optional comma-separated Airflow usernames
    admins: ""         # optional comma-separated Airflow usernames
    git_commit: "False"
    git_push: "False"
    auto_migrate: "True"
```

- After TOTP login, open **DagSmith** in the Airflow navigation or go to
  `http://localhost:8080/dagsmith`.
- DagSmith stores versioned drafts and metadata in the Airflow metadata database and migrates its
  `dagsmith_*` tables automatically on api-server startup (`auto_migrate = True`).
- Deploying a DAG writes a validated `.py` file into `/opt/airflow/dags`, backed by
  `airflow-dags-pvc`. The official chart does not mount the DAGs volume into the api-server by
  default, so `helm/override.yaml` adds the `dags` PVC volume and mount to
  `apiServer.extraVolumes` / `apiServer.extraVolumeMounts`, plus the `fix-dags-permissions` init
  container to keep the directory writable by UID `50000`.
- All DagSmith API routes are gated by Airflow's Auth Manager, so the same mandatory TOTP login
  protects DagSmith; the `editors`/`deployers`/`admins` lists add optional username restrictions on
  top of Airflow RBAC.
- Change the DagSmith settings in `helm/override.yaml` and let Argo CD sync (or run
  `helm upgrade`) to apply them. Restrict deploy rights to trusted admin users: deploying writes
  executable Python into the DAG bundle. See the [DagSmith security docs](https://dagsmith.com/docs/security).

## TOTP configuration in the chart

`helm/override.yaml` wires the TOTP implementation through chart-native values:

- `config.core.auth_manager: totp_auth.auth_manager.TotpFabAuthManager` — custom auth manager that
  requires TOTP on API token creation.
- `config.fab.config_file: /opt/airflow/webserver_config.py` — FAB webserver config path.
- `apiServer.apiServerConfig` and `webserver.webserverConfig` both provide the same
  `webserver_config.py` content setting `SECURITY_MANAGER_CLASS = TotpSecurityManager`. The chart
  renders these into ConfigMaps and mounts them at `/opt/airflow/webserver_config.py` for the
  api-server and the other Airflow components (scheduler, dag-processor, worker, triggerer).
- The image sets `PYTHONPATH=/opt/airflow` and installs `totp_auth` there, so both the auth manager
  and security manager import cleanly in every pod.

## Storage and persistent volumes

`k8s/pv-pvc.yaml` defines static PV/PVC pairs with `storageClassName: ""` and explicit
`volumeName` binding, so pods wait for the Claims and bind immediately without a StorageClass:

- `airflow-dags-pv` / `airflow-dags-pvc` — `/var/lib/airflow/dags`, 5Gi, `ReadWriteMany`
- `airflow-logs-pv` / `airflow-logs-pvc` — `/var/lib/airflow/logs`, 10Gi, `ReadWriteMany`
- `airflow-postgres-pv` / `airflow-postgres-pvc` — `/var/lib/airflow/postgres`, 10Gi, `ReadWriteOnce`
- `airflow-redis-pv` / `airflow-redis-pvc` — `/var/lib/airflow/redis`, 2Gi, `ReadWriteOnce`

All PVs use `persistentVolumeReclaimPolicy: Retain`, and the infra Argo CD Application has
`preserveResourcesOnDeletion: true`, to avoid accidentally deleting data when an Application is
removed.

**Multi-node clusters:** `hostPath` volumes are local to a single node. On a multi-node cluster,
replace the hostPath volumes with a shared RWX storage backend (NFS, CephFS, Longhorn RWX, etc.)
or add node affinity/nodeSelector so every Airflow component runs on the node holding
`/var/lib/airflow`. The embedded PostgreSQL/Redis PVCs are `ReadWriteOnce` and their StatefulSet
pods should stay pinned to the same node.

## Secrets and security notes

- No credentials or Fernet keys are stored in any tracked file; `helm/override.yaml` only lists
  Secret **names**, and `examples/secrets.yaml.example` contains placeholders.
- `examples/generate-secrets.sh` generates random values in memory and applies them via
  `kubectl create secret ... --dry-run=client -o yaml | kubectl apply -f -`; values are never
  echoed or written to disk.
- `.gitignore` excludes `.env`, `examples/secrets.yaml`, and `*.secret.yaml`.
- The image pins `pyotp==2.12.5`, `segno==1.6.6`, and `airflow-dagsmith==0.2.0` for reproducible
  builds.
- TOTP enrollment is mandatory for the admin account on first login and for every subsequent web
  and token login; do not disable `config.core.auth_manager` or `config.fab.config_file`.
- Restrict network access to the api-server Service (use an Ingress with TLS in production) and
  keep `readOnlyRootFilesystem`/RBAC hardening as appropriate for your cluster.
