# DevOps lifecycle

This document describes how SeyoAWE is built, tested, versioned, released and
deployed. Everything runs in AWS (`eu-central-1`): Jenkins, the Terraform state
and the Kubernetes node that runs the engine.

## Contents

- [Architecture](#architecture)
- [Repository layout](#repository-layout)
- [Engine container](#engine-container)
- [Kubernetes](#kubernetes)
- [CLI tests and packaging](#cli-tests-and-packaging)
- [Versioning and version coupling](#versioning-and-version-coupling)
- [CI pipelines](#ci-pipelines)
- [CD pipeline](#cd-pipeline)
- [Observability](#observability)
- [Setting up the platform](#setting-up-the-platform)
- [Day-to-day operations](#day-to-day-operations)
- [Secrets](#secrets)
- [Design notes](#design-notes)

## Architecture

```
 developer ── git push ──> GitHub (main)
                              │  webhook (polling as fallback)
                              v
 ┌──────────────────── AWS VPC 10.20.0.0/16 ─────────────────────┐
 │                                                               │
 │  Jenkins EC2 (c7i-flex.large, Docker)        S3: tfstate      │
 │   ├─ seyoawe-engine  ── image ──> Docker Hub coperman/...     │
 │   ├─ seyoawe-cli     ── binary ─> GitHub Releases             │
 │   └─ seyoawe-cd ─ Terraform (state in S3) ─┐                  │
 │                 └ Ansible (SSH) ───────────┤                  │
 │                                            v                  │
 │                          k3s EC2 (t3.small)                   │
 │                           ├─ namespace seyoawe                │
 │                           │   StatefulSet engine + PVC        │
 │                           │   NodePort 30080 -> 8080          │
 │                           └─ namespace monitoring             │
 │                               Prometheus  NodePort 30090      │
 │                               Grafana     NodePort 30300      │
 └───────────────────────────────────────────────────────────────┘
```

Two Terraform stacks keep the platform apart from the application:

| Stack | Created by | State | Resources |
|---|---|---|---|
| `terraform/bootstrap` | `scripts/bootstrap.sh`, from a workstation | local | VPC, subnet, internet gateway, S3 state bucket, IAM role for Jenkins, Jenkins EC2 + Elastic IP, admin password in SSM |
| `terraform/app` | the `seyoawe-cd` pipeline | S3 (`app/terraform.tfstate`, native lock file) | k3s EC2 + Elastic IP, its security group and SSH key |

Jenkins gets AWS access from its instance IAM role, so no AWS keys are stored
in Jenkins.

## Repository layout

```
engine/            engine binary, configuration, modules and workflows
cli/               sawectl CLI, JSON schemas, requirements, tests/
docker/            Dockerfile.engine, Dockerfile.cli
k8s/               namespace, services, StatefulSet, kustomization (base)
k8s/monitoring/    Prometheus, Grafana, exporters, alert rules, dashboard
jenkins/           Jenkinsfile.engine, Jenkinsfile.cli, Jenkinsfile.cd
jenkins/scripts/   versioning and release helpers used by the pipelines
jenkins/image/     Jenkins server image: plugins, tools, JCasC (casc.yaml)
terraform/         bootstrap/ (platform) and app/ (k3s node)
ansible/           jenkins.yml (Jenkins server), site.yml (k3s + deploy)
scripts/           bootstrap.sh, destroy.sh (and common.sh, shared helpers)
```

## Engine container

`docker/Dockerfile.engine`

- Base `debian:bookworm-slim`, pinned to `linux/amd64` because the engine is an
  x86-64 binary.
- `git` is installed: the engine needs it at start-up.
- Runs as a non-root user (uid 10001) from `/opt/seyoawe`.
- Ports: `8080` (API) and `8081` (UI).
- `HEALTHCHECK` with `curl`: every path answers 404, so any HTTP answer counts
  as healthy.
- `VERSION` is a build argument and is written to the OCI labels.

Run it locally:

```bash
docker build -f docker/Dockerfile.engine --build-arg VERSION=dev -t seyoawe-engine:dev .
docker run -d -p 18080:8080 seyoawe-engine:dev
curl -i http://localhost:18080/     # 404 means the engine is up
```

## Kubernetes

`k8s/` is a kustomize base:

- Namespace `seyoawe`.
- StatefulSet `seyoawe-engine`, one replica, TCP probes on the API port,
  resource requests and limits.
- A `volumeClaimTemplate` (1Gi) mounted with `subPath` on `lifetimes/` and
  `logs/`, so workflow state survives a pod restart.
- Services: `seyoawe-headless` for the StatefulSet and `seyoawe-engine`
  (ClusterIP).

On AWS, Ansible renders an overlay (`ansible/templates/`) that sets the image
to `coperman/seyoawe-engine:<version>` and adds a NodePort service on `30080`.

Run it on a local cluster (kind):

```bash
kind create cluster
kind load docker-image seyoawe-engine:dev
kubectl apply -k k8s/
kubectl -n seyoawe rollout status statefulset/seyoawe-engine
```

## CLI tests and packaging

- Unit tests: `cli/tests/` (pytest), run with `python -m pytest cli/tests`.
- Packaging: `docker/Dockerfile.cli` builds a single-file Linux binary with
  PyInstaller, including both JSON schemas. The build stamps `VERSION` into
  `sawectl.py`.
- The image smoke-tests the binary before it is accepted: `--version` must match
  `VERSION`, and `validate-modules` and `validate-workflow` must pass.

## Versioning and version coupling

The engine and the CLI always share one version, and the git tag `vX.Y.Z` is
the only source of truth for it.

`jenkins/scripts/next_version.sh` computes the version of the current commit:

| Commits since the last tag | Bump |
|---|---|
| `BREAKING CHANGE` or `type!:` | major |
| `feat:` | minor |
| anything else | patch |
| no tag yet | `0.1.0` |

If HEAD is already tagged, that tag is reused. That way the two pipelines agree
on the version, whichever runs first.

`jenkins/scripts/changes.sh` compares HEAD with the previous release tag. It
reports whether each component changed:

- Engine: `engine/` and `docker/Dockerfile.engine`.
- CLI: `cli/` and `docker/Dockerfile.cli`.

| Engine changed | CLI changed | Result |
|---|---|---|
| yes | yes | both are built and released as the new version |
| yes | no | engine is built; the CLI binary of the previous release is promoted |
| no | yes | CLI is built; the previous engine image is re-tagged |
| no | no | no release |

Promotion copies the artifact without rebuilding it:

- Engine: the previous image is pulled and pushed again under the new tag, so
  the digest stays the same.
- CLI: `jenkins/scripts/promote_cli.sh` downloads the previous binary and
  publishes it under the new name, so the sha256 stays the same.

As a result, every release has a matching engine image and CLI binary.

A promoted CLI binary still reports the version it was built with
(`sawectl --version`), because it is the same file byte for byte.

## CI pipelines

Both pipelines start on a GitHub push webhook to `main`, and also poll every
5 minutes in case a webhook is missed.

**`seyoawe-engine`** (`jenkins/Jenkinsfile.engine`)

1. Detect changes: fetch tags, run `changes.sh` and `next_version.sh`.
2. Lint: `flake8` on `engine/modules` and `cli`. Syntax errors and undefined
   names fail the build, and style warnings are only reported.
3. Validate the modules and workflows with the CLI.
4. Build the image with `--build-arg VERSION`.
5. Smoke test: run the container and wait for it to become healthy.
6. Publish (only on `main` and only when there is a release): push
   `coperman/seyoawe-engine:<version>` and `:latest` (or promote), then push
   the tag.

**`seyoawe-cli`** (`jenkins/Jenkinsfile.cli`)

1. Detect changes, as in the engine pipeline.
2. Unit tests: `flake8` for fatal errors, then pytest with a JUnit report.
3. Package: build the binary in Docker, and write
   `dist/sawectl-<version>-linux-amd64` and its `.sha256`.
4. Publish: create or reuse the GitHub release `v<version>` and upload both
   files (`jenkins/scripts/github_release.sh`), then archive them in Jenkins.

Stages that a commit does not need are skipped. The build description says
what happened: `built`, `promoted from <version>` or `no component changed`.

## CD pipeline

**`seyoawe-cd`** (`jenkins/Jenkinsfile.cd`)

| Parameter | Meaning |
|---|---|
| `ACTION` | `deploy` or `destroy` |
| `VERSION` | release to deploy, empty means the latest tag |
| `AUTO_APPROVE` | skip the manual approval of the plan |

1. Resolve version: check that `coperman/seyoawe-engine:<version>` exists on
   Docker Hub.
2. Terraform plan in `terraform/app`, with the S3 backend.
3. Approve: an `input` step that waits for a person, unless `AUTO_APPROVE` is
   set.
4. Terraform apply. This writes `ansible/inventory.ini`.
5. Ansible `site.yml`:
   - Install k3s.
   - Copy the base manifests and render the overlay for the version.
   - Run `kubectl apply -k` and wait for the rollout.
6. Ansible deploys the monitoring stack and checks that every Prometheus
   target is up and the engine probe succeeds.
7. Verify: call the engine and Grafana from Jenkins over the private IP and
   print the public URLs.

Jenkins port 8080 is open to the admin IP and to the GitHub webhook address
ranges (read from `api.github.com/meta`). The k3s node accepts SSH only from
the Jenkins security group. The engine,
Prometheus and Grafana ports (`30080`, `30090`, `30300`) are open to Jenkins
and to the admin IP only.

## Observability

`k8s/monitoring/` is deployed by the CD pipeline next to the engine, in the
`monitoring` namespace. It also works on a local cluster:

```bash
kubectl apply -f k8s/monitoring/namespace.yaml
kubectl -n monitoring create secret generic grafana-admin --from-literal=password=<choose one>
kubectl apply -k k8s/monitoring
```

| Component | Role |
|---|---|
| Prometheus | scrapes every 30s, keeps 7 days on a 2Gi PVC, evaluates the alert rules |
| blackbox-exporter | probes the engine API from inside the cluster |
| kube-state-metrics | StatefulSet readiness, restarts, PVC phase, running image |
| node-exporter | node CPU, memory and disk |
| kubelet / cAdvisor | container CPU and memory, read through the API server |
| Grafana | Prometheus data source and the SeyoAWE dashboard, provisioned from files |

The engine has no metrics endpoint and answers 404 on every path it does not
serve. It is therefore monitored from the outside: the probe accepts 200 and
404 as "up", and measures the response time.

**Dashboard** (`SeyoAWE engine`, the Grafana home page):

- Status row:
  - API up/down and the last HTTP status.
  - Deployed version, read from the image tag.
  - Ready replicas, restarts in the last 24 hours, and firing alerts.
- API response time and availability (5 minute average).
- Engine CPU and memory, next to the container limits.
- Node CPU, memory and disk.
- A table of pending and firing alerts.

**Alert rules** (`k8s/monitoring/config/alerts.yml`):

| Alert | Fires when |
|---|---|
| `EngineDown` | the API probe fails for 2 minutes |
| `EngineSlow` | the average response time is over 1s for 5 minutes |
| `EngineNotReady` | the StatefulSet has no ready pod for 5 minutes |
| `EngineRestarting` | more than 2 restarts in 15 minutes |
| `EngineVolumeNotBound` | the state PVC is not Bound for 5 minutes |
| `NodeMemoryHigh` | node memory above 90% for 10 minutes |
| `NodeDiskHigh` | root disk above 85% for 10 minutes |

Alerts are shown in Prometheus (`/alerts`) and on the dashboard. There is no
Alertmanager: the node is a t3.small, and notifications are out of scope.

Access, from the admin IP only:

- Grafana: `http://<node-ip>:30300`. Anonymous users get read-only access.
- Prometheus: `http://<node-ip>:30090`.

The URLs are printed by the CD pipeline. The Grafana admin password is read on
the node:

```bash
k3s kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.password}' | base64 -d
```

## Setting up the platform

The environment is built from git with one command and torn down with
another, so it can be destroyed at the end of every working day.

Requirements on the workstation: AWS CLI with credentials for the account,
Terraform >= 1.10, Ansible, Python 3.

```bash
AWS_REGION=eu-central-1 scripts/bootstrap.sh      # bring everything up
AWS_REGION=eu-central-1 scripts/destroy.sh        # tear everything down
```

`scripts/bootstrap.sh [--yes] [--wait]`:

1. Asks once for a GitHub token (repo scope) and a Docker Hub access token, and
   stores them in SSM Parameter Store as SecureString. It also generates the
   webhook secret on the first run.
2. Applies `terraform/bootstrap` (asks for confirmation unless `--yes`).
3. Runs `ansible/jenkins.yml`:
   - Install Docker on the Jenkins host.
   - Build the Jenkins image from `jenkins/image/`.
   - Start Jenkins with the secrets in a root-only env file.
4. Creates the GitHub push webhook to the new Jenkins, and removes webhooks
   of earlier servers.
5. Starts `seyoawe-cd` (`ACTION=deploy`, `AUTO_APPROVE=true`). Jenkins
   creates the k3s node and deploys the latest release with the monitoring
   stack. With `--wait`, the script waits and reports the result.

Jenkins is configured with JCasC (`jenkins/image/casc.yaml`). The jobs, their
triggers and parameters, the credentials, the admin user and the global
variables (`TF_STATE_BUCKET`, `AWS_REGION`) are created at start-up. A new
Jenkins starts the CI jobs by itself, and every push to `main` reaches it
through the webhook. Polling every 5 minutes is kept as a fallback.

`scripts/destroy.sh [--yes]` removes things in the safe order:

1. The k3s node, through `seyoawe-cd` with `ACTION=destroy`. If Jenkins does
   not answer, the script runs the same Terraform destroy locally with the
   state in S3. This must come first: the state lives in the bucket of the
   platform stack.
2. The GitHub webhook.
3. The platform stack: Jenkins, network, state bucket and IAM role.

The tokens and the webhook secret stay in SSM, and the images and releases
stay on Docker Hub and GitHub, so `bootstrap.sh` can rebuild everything.

Running `bootstrap.sh` again on a running environment is safe: existing
secrets are kept, and Terraform and Ansible only apply what changed.

## Day-to-day operations

Read the Jenkins admin password:

```bash
aws ssm get-parameter --name /seyoawe/jenkins/admin-password \
  --with-decryption --query Parameter.Value --output text
```

Deploy a specific version: run `seyoawe-cd` with `ACTION=deploy` and
`VERSION=0.3.2`. A manual run waits for approval of the Terraform plan unless
`AUTO_APPROVE` is set.

## Secrets

| Secret | Where it lives |
|---|---|
| GitHub token, Docker Hub token | SSM `/seyoawe/github/token`, `/seyoawe/dockerhub/token` |
| GitHub webhook secret | SSM `/seyoawe/github/webhook-secret` (generated by `bootstrap.sh`); Jenkins checks the signature of every webhook call |
| Jenkins admin password | SSM `/seyoawe/jenkins/admin-password` (generated by Terraform) |
| AWS access for Jenkins | instance IAM role, no keys |
| Grafana admin password | Kubernetes Secret `monitoring/grafana-admin`, generated by Ansible on the first deploy |
| SSH keys | generated by Terraform in `terraform/*/.ssh/` (git-ignored) |

The repository contains no secrets. Terraform state and inventories are
git-ignored.

## Design notes

- **One version for both components.** The tag is created by whichever pipeline
  publishes first; the other one finds it on HEAD and reuses it.
- **Changes are compared with the last release, not the last build.** Re-running
  a pipeline on the same commit gives the same answer.
- **StatefulSet instead of Deployment.** The engine keeps workflow state on disk,
  so it needs a stable volume.
- **k3s on one EC2 instance instead of EKS.** It stays inside the free tier, and
  the manifests are standard Kubernetes.
- **Plain manifests for monitoring instead of a Helm chart.** The full
  kube-prometheus stack does not fit in 2GB next to k3s and the engine; the
  plain manifests use about 400MiB and every setting is visible in the repo.
- **Traefik is turned off in k3s.** Services are exposed as NodePorts, so the
  ingress controller would only use memory.
- **Separate Terraform stacks.** The CD pipeline can create and destroy the
  application node without touching Jenkins or its own state bucket.
