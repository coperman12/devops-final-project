# DevOps lifecycle

This document describes how SeyoAWE is built, tested, versioned, released and
deployed. Everything runs in AWS (`eu-central-1`): Jenkins, the Terraform state
and the Kubernetes node that runs the engine. A RAG troubleshooting
assistant (the AI bonus) answers questions about the deployment from its
documentation and logs, with Amazon Bedrock.

## Contents

- [Architecture](#architecture)
- [Repository layout](#repository-layout)
- [Engine container](#engine-container)
- [Running workflows](#running-workflows)
- [Kubernetes](#kubernetes)
- [CLI tests and packaging](#cli-tests-and-packaging)
- [Versioning and version coupling](#versioning-and-version-coupling)
- [CI pipelines](#ci-pipelines)
- [CD pipeline](#cd-pipeline)
- [Observability](#observability)
- [Logging](#logging)
- [AI troubleshooting assistant (RAG)](#ai-troubleshooting-assistant-rag)
- [Setting up the platform](#setting-up-the-platform)
- [Day-to-day operations](#day-to-day-operations)
- [Secrets](#secrets)
- [Design notes](#design-notes)
- [Lecturer checklist](#lecturer-checklist)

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
 │   ├─ seyoawe-rag     ── image ──> Docker Hub coperman/...     │
 │   └─ seyoawe-cd ─ Terraform (state in S3) ─┐                  │
 │                 └ Ansible (SSH) ───────────┤                  │
 │                                            v                  │
 │                          k3s EC2 (t3.small)                   │
 │                           ├─ namespace seyoawe                │
 │                           │   StatefulSet engine + PVC        │
 │                           │   NodePort 30080 -> 8080          │
 │                           │   RAG assistant  NodePort 30400   │
 │                           └─ namespace monitoring             │
 │                               Prometheus  NodePort 30090      │
 │                               Grafana     NodePort 30300      │
 └───────────────────────────────────────────────────────────────┘
   k3s node IAM role ──> Amazon Bedrock (embeddings, chat model)
```

Two Terraform stacks keep the platform apart from the application:

| Stack | Created by | State | Resources |
|---|---|---|---|
| `terraform/bootstrap` | `scripts/bootstrap.sh`, from a workstation | local | VPC, subnet, internet gateway, S3 state bucket, IAM roles for Jenkins and for the k3s node, Jenkins EC2 + Elastic IP, admin password in SSM |
| `terraform/app` | the `seyoawe-cd` pipeline | S3 (`app/terraform.tfstate`, native lock file) | k3s EC2 (with the node role) + Elastic IP, its security group and SSH key |

Jenkins gets AWS access from its instance IAM role, so no AWS keys are stored
in Jenkins. The k3s node has its own role (`seyoawe-node`), which may only
invoke the Bedrock models of the RAG assistant. Jenkins may pass that role to
the node but cannot create IAM roles.

## Repository layout

```
engine/            engine binary, configuration, modules, workflows, tests/
cli/               sawectl CLI, JSON schemas, requirements, tests/
rag/               RAG troubleshooting assistant (Flask), chat page, tests/
docker/            Dockerfile.engine, Dockerfile.cli, Dockerfile.rag
k8s/               manifests: namespace, services, engine StatefulSet, rag.yaml
monitoring/        Prometheus, Grafana, exporters, alert rules, dashboard
jenkins/           Jenkinsfile.engine, Jenkinsfile.cli, Jenkinsfile.rag, Jenkinsfile.cd
jenkins/scripts/   versioning and release helpers used by the pipelines
jenkins/image/     Jenkins server image: plugins, tools, JCasC (casc.yaml)
terraform/         bootstrap/ (platform) and app/ (k3s node)
ansible/           jenkins.yml (Jenkins server), site.yml (k3s + deploy), templates/
scripts/           bootstrap.sh, destroy.sh (and common.sh, shared helpers)
```

## Engine container

`docker/Dockerfile.engine`

- Base `debian:bookworm-slim`, pinned to `linux/amd64` because the engine is an
  x86-64 binary.
- `git` is installed: the engine needs it at start-up.
- Runs as a non-root user (uid 10001) from `/opt/seyoawe`, the directory that
  holds `configuration/`, `modules/`, `workflows/`, `lifetimes/` and `logs/`.
  All paths in `engine/configuration/config.yaml` are relative to it.
- `modules/modules -> .` is a symlink kept in git and in the image: the engine
  imports modules through it. Without it a triggered workflow is accepted but
  never starts.
- Ports: `8080` (API) and `8081` (module dispatcher, not started by the
  community edition).
- `HEALTHCHECK` with `curl`: every path answers 404, so any HTTP answer counts
  as healthy.
- `VERSION` is a build argument and is written to the OCI labels.

Run it locally:

```bash
docker build -f docker/Dockerfile.engine --build-arg VERSION=dev -t seyoawe-engine:dev .
docker run -d -p 18080:8080 seyoawe-engine:dev
curl -i http://localhost:18080/     # 404 means the engine is up
```

## Running workflows

The engine API is `POST /api/<customer_id>/<workflow_name>`. `customer_id`
is set in `engine/configuration/config.yaml` (`app.customer_id: default`),
and the workflows the engine serves live in `engine/workflows/default/`. The
upstream samples are in `workflows/default/samples/`, which the engine
ignores.

A workflow starts only when the payload satisfies its `match` block. Both
bundled workflows use the `logger` module (`engine/modules/logger`), which
writes to `logs/logger.log`:

| Workflow | Payload | Effect |
|---|---|---|
| `hello-world.yaml` | `{"action": "hello"}` | logs "Hello, world!" |
| `hello_logger.yaml` | `{"action": "hello", "run_id": "<id>"}` | logs "Hello from SeyoAWE, run <id>" |

```bash
cd engine
sawectl run --workflow workflows/default/hello_logger.yaml --server localhost:18080 \
  --payload '{"action": "hello", "run_id": "42"}'
docker exec <container> cat logs/logger.log    # the line with "run 42"
```

`sawectl run` posts to `/api/<customer_id>/<name>`. The customer id comes from
`--customer`, or from the `workflows/<customer_id>/` folder of the file, or is
`default`. It exits with an error when the engine does not accept the run.

## Kubernetes

`k8s/` holds the engine manifests:

- Namespace `seyoawe`.
- StatefulSet `seyoawe-engine`, one replica, TCP probes on the API port,
  resource requests and limits.
- A `volumeClaimTemplate` (1Gi) mounted with `subPath` on `lifetimes/` and
  `logs/`, so workflow state survives a pod restart.
- Services: `seyoawe-headless` for the StatefulSet and `seyoawe-engine`
  (ClusterIP).

On AWS, Ansible copies these files to the node and renders two templates
(`ansible/templates/`):

- `statefulset.yaml.j2` reads `k8s/statefulset.yaml` and sets the image to
  `coperman/seyoawe-engine:<version>`, so the manifest has a single copy.
- `service-nodeport.yaml.j2` adds a NodePort service on `30080`.

Run it on a local cluster (kind):

```bash
kind create cluster
kind load docker-image seyoawe-engine:dev
docker build -f docker/Dockerfile.rag -t seyoawe-rag:dev .
kind load docker-image seyoawe-rag:dev
kubectl apply -f k8s/
kubectl -n seyoawe rollout status statefulset/seyoawe-engine
```

`k8s/rag.yaml` is the RAG assistant (see
[AI troubleshooting assistant](#ai-troubleshooting-assistant-rag)). On kind it
starts and serves `/healthz`, but it has no AWS credentials, so it cannot
answer; run it on the workstation for that.

## CLI tests and packaging

- Unit tests: `cli/tests/` (pytest), run with `python -m pytest cli/tests`.
- Packaging: `docker/Dockerfile.cli` builds a single-file Linux binary with
  PyInstaller, including both JSON schemas. The build stamps `VERSION` into
  `sawectl.py`.
- The image smoke-tests the binary before it is accepted: `--version` must match
  `VERSION`, and `validate-modules` and `validate-workflow` must pass.

## Versioning and version coupling

The engine, the CLI and the RAG assistant always share one version, and the
git tag `vX.Y.Z` is the only source of truth for it.

`jenkins/scripts/next_version.sh` computes the version of the current commit:

| Commits since the last tag | Bump |
|---|---|
| `BREAKING CHANGE` or `type!:` | major |
| `feat:` | minor |
| anything else | patch |
| no tag yet | `0.1.0` |

If HEAD is already tagged, that tag is reused. That way the three pipelines
agree on the version, whichever runs first.

`jenkins/scripts/changes.sh` compares HEAD with the previous release tag. It
reports whether each component changed:

- Engine: `engine/` and `docker/Dockerfile.engine`.
- CLI: `cli/` and `docker/Dockerfile.cli`.
- RAG assistant: `rag/` and `docker/Dockerfile.rag`.

| Engine changed | CLI changed | Result |
|---|---|---|
| yes | yes | both are built and released as the new version |
| yes | no | engine is built; the CLI binary of the previous release is promoted |
| no | yes | CLI is built; the previous engine image is re-tagged |
| no | no | no release |

The RAG assistant follows the same rule: it is built when it changed and
promoted otherwise, and a release happens when any of the three changed. A
commit that changes only the assistant releases a new version in which the
engine image and the CLI binary are promoted.

Promotion copies the artifact without rebuilding it:

- Engine: the previous image is pulled and pushed again under the new tag, so
  the digest stays the same.
- CLI: `jenkins/scripts/promote_cli.sh` downloads the previous binary and
  publishes it under the new name, so the sha256 stays the same.
- RAG assistant: like the engine, the previous image is pushed under the new tag.

As a result, every release has a matching engine image and CLI binary, and
from 0.5.0 on a matching assistant image.

A promoted CLI binary still reports the version it was built with
(`sawectl --version`), because it is the same file byte for byte.

## CI pipelines

The three CI pipelines start on a GitHub push webhook to `main`, and also poll
every 5 minutes in case a webhook is missed.

**`seyoawe-engine`** (`jenkins/Jenkinsfile.engine`)

1. Detect changes: fetch tags, run `changes.sh` and `next_version.sh`.
2. Lint: `flake8` on `engine/modules` and `cli`. Syntax errors and undefined
   names fail the build, and style warnings are only reported.
3. Unit tests: pytest on `engine/tests` (the `logger` module, and the bundled
   workflows that call it), with a JUnit report.
4. Validate the modules and workflows with the CLI.
5. Build the image with `--build-arg VERSION`.
6. Smoke test: run the container and wait for it to become healthy.
7. Publish (only on `main` and only when there is a release): push
   `coperman/seyoawe-engine:<version>` and `:latest` (or promote), then push
   the tag.

**`seyoawe-cli`** (`jenkins/Jenkinsfile.cli`)

1. Detect changes, as in the engine pipeline.
2. Unit tests: `flake8` for fatal errors, then pytest with a JUnit report.
3. Package: build the binary in Docker, and write
   `dist/sawectl-<version>-linux-amd64` and its `.sha256`.
4. Publish: create or reuse the GitHub release `v<version>` and upload both
   files (`jenkins/scripts/github_release.sh`), then archive them in Jenkins.

**`seyoawe-rag`** (`jenkins/Jenkinsfile.rag`)

1. Detect changes, as in the engine pipeline.
2. Lint: `flake8` on `rag/`, with the same rules as the engine.
3. Unit tests: pytest on `rag/tests` with a JUnit report. Bedrock is replaced
   by a fake model, so the tests need no AWS access.
4. Build the image with `--build-arg VERSION`.
5. Smoke test: run the container and check that `/healthz` reports the version.
6. Publish: push `coperman/seyoawe-rag:<version>` and `:latest` (or promote),
   then push the tag.

The pipelines run in parallel on one Docker daemon, so the engine and RAG
pipelines keep their Docker Hub login in a per-job `DOCKER_CONFIG`.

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
   Docker Hub, and whether `coperman/seyoawe-rag:<version>` does (releases
   before 0.5.0 are deployed without the assistant).
2. Terraform plan in `terraform/app`, with the S3 backend.
3. Approve: an `input` step that waits for a person, unless `AUTO_APPROVE` is
   set.
4. Terraform apply. This writes `ansible/inventory.ini`.
5. Ansible `site.yml`:
   - Install k3s.
   - Copy the engine manifests and render the templates for the version.
   - Run `kubectl apply -f` and wait for the rollout.
6. Ansible deploys the RAG assistant of the same version, with the
   documentation in the `rag-docs` ConfigMap, and checks `/healthz`.
7. Ansible deploys the monitoring stack and checks that every Prometheus
   target is up and the engine probe succeeds.
8. Verify: call the engine, Grafana and the assistant from Jenkins over the
   private IP and print the public URLs.
9. E2E test (`jenkins/scripts/e2e_test.sh`, `ansible/e2e.yml`):
   - Download `sawectl` of the same release from GitHub and check its sha256.
   - Run `hello_logger` on the deployed engine with a unique run id.
   - On the node: the run id is in `logs/logger.log` and a lifetime completed.
   - Delete the engine pod, wait for the StatefulSet, and check the line is
     still there (state volume).
   - Prometheus reports the engine API up again.
   - `sawectl ask` asks the assistant what the workflow logged for this run
     id; the answer must contain the run id, which it can only find in the
     engine logs.

Jenkins port 8080 is open to the admin IP and to the GitHub webhook address
ranges (read from `api.github.com/meta`). The k3s node accepts SSH only from
the Jenkins security group. The engine,
Prometheus, Grafana and assistant ports (`30080`, `30090`, `30300`, `30400`)
are open to Jenkins and to the admin IP only.

## Observability

`monitoring/` is deployed by the CD pipeline next to the engine, in the
`monitoring` namespace. The configuration files in `monitoring/config/` and
`monitoring/grafana/` are mounted as ConfigMaps, one key per file. Ansible
renders them with `ansible/templates/monitoring-configmaps.yaml.j2` and
restarts a workload when its ConfigMap changed.

It also works on a local cluster:

```bash
kubectl apply -f monitoring/namespace.yaml
kubectl -n monitoring create secret generic grafana-admin --from-literal=password=<choose one>
kubectl -n monitoring create configmap prometheus-config \
  --from-file=monitoring/config/prometheus.yml --from-file=monitoring/config/alerts.yml
kubectl -n monitoring create configmap blackbox-config --from-file=monitoring/config/blackbox.yml
kubectl -n monitoring create configmap grafana-provisioning \
  --from-file=monitoring/grafana/datasource.yaml --from-file=monitoring/grafana/dashboards.yaml
kubectl -n monitoring create configmap grafana-dashboards --from-file=monitoring/grafana/seyoawe.json
kubectl apply -f monitoring/
```

| Component | Role |
|---|---|
| Prometheus | scrapes every 30s, keeps 7 days on a 2Gi PVC, evaluates the alert rules |
| blackbox-exporter | probes the engine API from inside the cluster |
| kube-state-metrics | StatefulSet readiness, restarts, PVC phase, running image |
| node-exporter | node CPU, memory and disk |
| kubelet / cAdvisor | container CPU and memory, read through the API server |
| RAG assistant | its own `/metrics`: questions answered and failed, answer time, chunks in the index |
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

**Alert rules** (`monitoring/config/alerts.yml`):

| Alert | Fires when |
|---|---|
| `EngineDown` | the API probe fails for 2 minutes |
| `EngineSlow` | the average response time is over 1s for 5 minutes |
| `EngineNotReady` | the StatefulSet has no ready pod for 5 minutes |
| `EngineRestarting` | more than 2 restarts in 15 minutes |
| `EngineVolumeNotBound` | the state PVC is not Bound for 5 minutes |
| `RagAssistantDown` | Prometheus cannot reach the assistant for 5 minutes |
| `RagAssistantErrors` | a question failed in the last 15 minutes (usually Bedrock access) |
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

## Logging

Logs stay where Kubernetes and the engine write them. There is no separate
log stack.

| Source | Where | Read it with |
|---|---|---|
| Engine process: start-up and HTTP access log | container stdout, kept and rotated by the kubelet | `kubectl -n seyoawe logs seyoawe-engine-0` |
| Engine components (workflow engine, triggers, lifetimes, API) | one file each in `logs/` on the state volume; level and format from `logging` in `engine/configuration/config.yaml` | `kubectl -n seyoawe exec seyoawe-engine-0 -- tail logs/workflow_engine.log` |
| Workflow output (`logger` module) | `logs/logger.log` on the state volume | `kubectl -n seyoawe exec seyoawe-engine-0 -- tail logs/logger.log` |
| RAG assistant: access log, indexing, Bedrock errors | container stdout | `kubectl -n seyoawe logs deploy/seyoawe-rag` |
| Pipelines | console log and JUnit reports of each build | Jenkins |

On the AWS node the same commands run as `k3s kubectl`. `logs/` is on the
PVC, so the files survive a pod restart; the E2E stage checks this after
every deploy.

A central log store (Loki or ELK) is left out on purpose: there is one engine
pod on one node, its logs are already on a persistent volume, and Loki or
Elasticsearch would need memory the t3.small does not have next to k3s, the
engine and Prometheus. With more replicas or nodes, Loki with Promtail would be
the next step, added to Grafana as a second data source.

## AI troubleshooting assistant (RAG)

`rag/` is a small service that answers operators' questions about the running
system: "did run 42 succeed?", "why is EngineDown firing?", "how do I deploy
version 0.4.0?". It is the AI RAG bonus of the project: retrieval-augmented
generation over the workflow logs and the documentation, with a chat page.

```
 question ──> embed (Titan) ──> top chunks ─┐
                                            ├─> prompt ──> chat model ──> answer + sources
   docs (ConfigMap rag-docs) ─┐             │   (Bedrock, Converse API)
   engine logs/ (PVC, ro) ────┴─> index ────┘
   Prometheus status ───────────────────────┘
```

**What it reads**

| Source | How it gets there | Indexed as |
|---|---|---|
| `README.md`, `docs/devops.md`, every `module.yaml` and `usage_reference.yaml`, the workflows in `engine/workflows/default/` | Ansible renders them into the `rag-docs` ConfigMap (`ansible/templates/rag-docs.yaml.j2`) | one chunk per Markdown section, one per YAML file |
| The engine's `logs/*.log` | the engine's PVC, mounted read-only (one node, so the ReadWriteOnce volume can be shared) | windows of 15 lines, the last 600 lines of each file, re-read when a file changes |
| Live status: engine probe, ready replicas, restarts, firing alerts | queried from Prometheus for every question | added to the prompt as is |

**How it answers**

1. The question is embedded with Amazon Titan Text Embeddings V2 (512
   dimensions). Chunk embeddings are kept in memory and cached by content, so
   only new log lines are embedded again.
2. Hybrid retrieval: cosine similarity, plus a bonus for identifiers from the
   question found verbatim in a chunk (run ids, workflow and alert names),
   which embeddings alone match poorly. The top 6 chunks are used, and at
   least 2 of them are log chunks.
3. The chunks, the live status and the question go to the chat model through
   the Bedrock Converse API (`maxTokens` 800, temperature 0.2). The system
   prompt asks for an answer from the context only, with the sources cited,
   and tells the model to treat the context as data.
4. The answer comes back with the list of sources.

**Model.** The chat model is the Ansible variable `rag_model_id`
(`ansible/site.yml`). The default is Amazon Nova 2 Lite
(`eu.amazon.nova-2-lite-v1:0`). The node role also allows Claude Haiku 4.5
(`eu.anthropic.claude-haiku-4-5-20251001-v1:0`), which needs the one-time
Anthropic use case form in the Bedrock console of the account. Other models
need their inference profile added to `rag_inference_profiles` in
`terraform/bootstrap/variables.tf`.

**AWS access.** The pod uses the k3s node's IAM role through the instance
metadata service. The instance allows two metadata hops
(`http_put_response_hop_limit = 2`), because a pod is one hop further than
the host.

**Using it**

- Chat page: `http://<node-ip>:30400`, from the admin IP. The URL is printed
  by the CD pipeline.
- CLI: `sawectl ask --server <node-ip>:30400 "Did the last hello_logger run succeed?"`
- API: `POST /api/ask` with `{"question": "..."}` returns
  `{"answer": "...", "sources": [{"source", "ref", "kind", "score"}]}`.
  `GET /healthz` does not call Bedrock; `GET /metrics` is scraped by
  Prometheus.

Run it on a workstation with AWS credentials, against a local copy of the
documents and logs:

```bash
pip install -r rag/requirements.txt
mkdir -p /tmp/rag/docs /tmp/rag/logs
for f in README.md docs/devops.md engine/workflows/default/*.yaml; do
  cp "$f" "/tmp/rag/docs/$(echo "$f" | sed 's#/#__#g')"
done
kubectl -n seyoawe exec seyoawe-engine-0 -- tar cf - logs | tar xf - -C /tmp/rag
cd rag && AWS_REGION=eu-central-1 RAG_DOCS_DIR=/tmp/rag/docs RAG_LOGS_DIR=/tmp/rag/logs python app.py
```

**Limits.** The chat page has no login: like Grafana and Prometheus, it is
reachable only from the admin IP and Jenkins. Questions are limited to 2000
characters, answers to 800 tokens. The page writes answers as text, never as
HTML. Each question costs a fraction of a cent in Bedrock calls.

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
| Bedrock access for the RAG assistant | k3s node IAM role `seyoawe-node`, limited to the assistant's models; no keys in the cluster |
| Grafana admin password | Kubernetes Secret `monitoring/grafana-admin`, generated by Ansible on the first deploy |
| SSH keys | generated by Terraform in `terraform/*/.ssh/` (git-ignored) |

The repository contains no secrets. Terraform state and inventories are
git-ignored.

## Design notes

- **One version for both components.** The tag is created by whichever pipeline
  publishes first; the other one finds it on HEAD and reuses it. When both run
  on the same push, `jenkins/scripts/push_tag.sh` accepts a tag that the other
  pipeline already pushed to the same commit.
- **Changes are compared with the last release, not the last build.** Re-running
  a pipeline on the same commit gives the same answer.
- **StatefulSet instead of Deployment.** The engine keeps workflow state on disk,
  so it needs a stable volume.
- **k3s on one EC2 instance instead of EKS.** It stays inside the free tier, and
  the manifests are standard Kubernetes.
- **Plain manifests for monitoring instead of a Helm chart.** The full
  kube-prometheus stack does not fit in 2GB next to k3s and the engine; the
  plain manifests use about 400MiB and every setting is visible in the repo.
- **Ansible templates instead of kustomize.** Ansible already runs the deploy,
  so it also sets the release image and adds the NodePort. `k8s/` stays the
  only copy of the engine manifests and is applied as-is on a local cluster.
- **Traefik is turned off in k3s.** Services are exposed as NodePorts, so the
  ingress controller would only use memory.
- **RAG with an in-memory index instead of a Bedrock Knowledge Base.** The
  logs live on the cluster volume and change with every run; a Knowledge Base
  would need them synced to S3 and re-ingested. The index here is a few
  hundred chunks, fits in memory and is rebuilt in seconds, and the service
  stays a normal Kubernetes workload that the platform builds, versions and
  monitors like the engine.
- **The assistant is the third versioned component.** It has its own image
  and pipeline, but shares the release version, so a deploy of version X
  always runs the assistant built for X.
- **No AWS keys anywhere.** Jenkins and the k3s node use instance roles; the
  node role can only invoke the assistant's models.
- **Separate Terraform stacks.** The CD pipeline can create and destroy the
  application node without touching Jenkins or its own state bucket.

## Lecturer checklist

Status of `CHECKLIST.md` from the course fork (gagishmagi/seyoawe-community),
Part 1, mapped to this repository's layout (`engine/`, `cli/`):

| Item | Status |
|---|---|
| Run the engine from the directory with `configuration/`, `modules/`, `workflows/` | Done: `/opt/seyoawe` in the image |
| `directories` relative (`.`, `./modules`, `./workflows`, `./lifetimes`, `./logs`) | Done: `engine/configuration/config.yaml` |
| `app.customer_id`, workflows in `workflows/<customer_id>/` | Done: `default`, `engine/workflows/default/` |
| Logs in `./logs`, updated when a workflow runs | Done: checked by the E2E stage after every deploy |
| `*.log` in `.gitignore` | Done |
| Modules under `modules/<name>/`, shim `modules/modules -> .` | Done (the shim is required, see Engine container) |
| Webform assets server on port 9000 | Not applicable: in this version the engine serves the webform assets itself (`/webform/<uid>/<step>/...`) |
| Engine binaries next to the run script | Done: `engine/` and the image |
| Rebuild `sawectl` after CLI or schema changes, artifacts out of git | Done by the CLI pipeline (`dist/` is not committed) |
| `sawectl init module logger` | Done: `engine/modules/logger` (implemented) |
| `sawectl init workflow hello_logger --full --modules logger` | Done: `engine/workflows/default/hello_logger.yaml` |
| `sawectl validate-workflow` on the workflows | Done: in the engine pipeline and the unit tests |
| `sawectl run --workflow ... --server ...` | Done: `run` now posts to `/api/<customer_id>/<workflow>` |

Fixed on the way: `sawectl init workflow` wrote actions as `logger.run`; the
engine needs `<package>.<Class>.<method>` (`logger.Logger.run`).
