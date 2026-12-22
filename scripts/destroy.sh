#!/usr/bin/env bash
# Tears the whole environment down, in the safe order:
#   1. application stack (k3s node) through the CD pipeline, or with local
#      Terraform when Jenkins does not answer. Its state is in the S3 bucket
#      of the platform stack, so it must go first.
#   2. the GitHub webhook of this Jenkins
#   3. platform stack (Jenkins server, network, state bucket, IAM role)
#
#   AWS_REGION=eu-central-1 scripts/destroy.sh [--yes]
#
# Kept: the tokens and the webhook secret in SSM, the images on Docker Hub
# and the releases on GitHub. scripts/bootstrap.sh brings everything back.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/common.sh

AUTO_APPROVE=false
for arg in "$@"; do
  case $arg in
    --yes) AUTO_APPROVE=true ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

export AWS_REGION=${AWS_REGION:-eu-central-1}
echo "==> AWS identity: $(aws sts get-caller-identity --query Arn --output text)"

terraform -chdir=terraform/bootstrap init -input=false > /dev/null
bucket=$(tf_out state_bucket || true)
if [ -z "$bucket" ]; then
  echo "No platform stack in terraform/bootstrap state: nothing to destroy."
  exit 0
fi
jenkins_url="$(tf_out jenkins_url)/"
admin_cidr=$(tf_out admin_cidr)

if [ "$AUTO_APPROVE" != true ]; then
  read -rp "Destroy the k3s node, Jenkins and the network? Type 'destroy': " answer
  [ "$answer" = destroy ] || { echo "Cancelled."; exit 1; }
fi

echo "==> Application stack (k3s node)"
app_done=false
jenkins_init "$jenkins_url" "$(param "$(tf_out admin_password_parameter)")"
if jenkins_job_ready seyoawe-cd; then
  build=$(jenkins_build seyoawe-cd "ACTION=destroy&AUTO_APPROVE=true")
  echo "    seyoawe-cd #${build} (destroy) started"
  result=$(wait_for_build seyoawe-cd "$build" 1200)
  echo "    seyoawe-cd #${build}: ${result}"
  [ "$result" = SUCCESS ] && app_done=true
fi
if [ "$app_done" != true ]; then
  echo "    Jenkins did not destroy it; using local Terraform with the S3 state"
  terraform -chdir=terraform/app init -input=false -reconfigure \
    -backend-config="bucket=${bucket}" \
    -backend-config="key=app/terraform.tfstate" \
    -backend-config="region=${AWS_REGION}" \
    -backend-config="use_lockfile=true" > /dev/null
  terraform -chdir=terraform/app destroy -input=false -auto-approve \
    -var "aws_region=${AWS_REGION}" -var "admin_cidr=${admin_cidr}"
fi

echo "==> GitHub webhook"
GITHUB_TOKEN=$(param /seyoawe/github/token) GITHUB_WEBHOOK_SECRET='' \
  github_webhook delete "${jenkins_url}github-webhook/"

echo "==> Terraform: platform stack"
terraform -chdir=terraform/bootstrap destroy -input=false -auto-approve -var "aws_region=${AWS_REGION}"

echo "==> Done. Bring it back with scripts/bootstrap.sh"
