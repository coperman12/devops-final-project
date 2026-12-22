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
- [Setting up the platform](#setting-up-the-platform)
- [Day-to-day operations](#day-to-day-operations)
- [Secrets](#secrets)
- [Design notes](#design-notes)

## Architecture

```
 developer ── git push ──> GitHub (main)
                              │  pollSCM (every 5 min)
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
 │                           └─ namespace seyoawe                │
 │                              StatefulSet seyoawe-engine + PVC │
 │                              NodePort 30080 -> 8080           │
 └───────────────────────────────────────────────────────────────┘
```

Two Terraform stacks keep the platform apart from the application:

| Stack | Created by | State | Resources |
|---|---|---|---|
| `terraform/bootstrap` | `scripts/bootstrap.sh`, once, from a workstation | local | VPC, subnet, internet gateway, S3 state bucket, IAM role for Jenkins, Jenkins EC2 + Elastic IP, admin password in SSM |
| `terraform/app` | the `seyoawe-cd` pipeline | S3 (`app/terraform.tfstate`, native lock file) | k3s EC2 + Elastic IP, its security group and SSH key |

Jenkins gets AWS access from its instance IAM role, so no AWS keys are stored
in Jenkins.

## Repository layout

```
engine/            engine binary, configuration, modules and workflows
cli/               sawectl CLI, JSON schemas, requirements, tests/
docker/            Dockerfile.engine, Dockerfile.cli
k8s/               namespace, services, StatefulSet, kustomization (base)
jenkins/           Jenkinsfile.engine, Jenkinsfile.cli, Jenkinsfile.cd
jenkins/scripts/   versioning and release helpers used by the pipelines
jenkins/image/     Jenkins server image: plugins, tools, JCasC (casc.yaml)
terraform/         bootstrap/ (platform) and app/ (k3s node)
ansible/           jenkins.yml (Jenkins server), site.yml (k3s + deploy)
scripts/           bootstrap.sh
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

Both pipelines poll `main` every 5 minutes.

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
6. Verify: call the engine from Jenkins over the private IP and print the
   public URL.

The k3s node accepts SSH only from the Jenkins security group. The API port
`30080` is open to Jenkins and to the admin IP.

## Setting up the platform

Requirements on the workstation: AWS CLI with credentials for the account,
Terraform >= 1.10, Ansible, Python 3.

```bash
AWS_REGION=eu-central-1 scripts/bootstrap.sh
```

The script:

1. Asks once for a GitHub token (repo scope) and a Docker Hub access token, and
   stores them in SSM Parameter Store as SecureString.
2. Applies `terraform/bootstrap` (asks for confirmation).
3. Runs `ansible/jenkins.yml`:
   - Install Docker on the Jenkins host.
   - Build the Jenkins image from `jenkins/image/`.
   - Start Jenkins with the secrets in a root-only env file.
4. Prints the Jenkins URL, and the command that reads the admin password from
   SSM.

Jenkins is configured with JCasC (`jenkins/image/casc.yaml`). The jobs, the
credentials, the admin user and the global variables (`TF_STATE_BUCKET`,
`AWS_REGION`) are created at start-up, so there is nothing to set up by hand.

Running the script again is safe: existing secrets are kept, and Terraform and
Ansible only apply what changed.

## Day-to-day operations

Read the Jenkins admin password:

```bash
aws ssm get-parameter --name /seyoawe/jenkins/admin-password \
  --with-decryption --query Parameter.Value --output text
```

Deploy a specific version: run `seyoawe-cd` with `ACTION=deploy` and
`VERSION=0.3.2`.

Pause the environment without losing anything: stop both instances. The
Elastic IPs keep the addresses, and Jenkins and k3s start again on boot.

```bash
ids=$(aws ec2 describe-instances \
  --filters "Name=tag:Name,Values=seyoawe-*" "Name=instance-state-name,Values=running" \
  --query "Reservations[].Instances[].InstanceId" --output text)
aws ec2 stop-instances --instance-ids $ids    # later: start-instances
```

Remove everything:

1. Run `seyoawe-cd` with `ACTION=destroy`.
2. Run `terraform -chdir=terraform/bootstrap destroy`.

## Secrets

| Secret | Where it lives |
|---|---|
| GitHub token, Docker Hub token | SSM `/seyoawe/github/token`, `/seyoawe/dockerhub/token` |
| Jenkins admin password | SSM `/seyoawe/jenkins/admin-password` (generated by Terraform) |
| AWS access for Jenkins | instance IAM role, no keys |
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
- **Separate Terraform stacks.** The CD pipeline can create and destroy the
  application node without touching Jenkins or its own state bucket.
