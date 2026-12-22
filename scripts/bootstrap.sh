#!/usr/bin/env bash
# Brings the whole environment up from git, with one command:
#   1. platform stack (terraform/bootstrap): network, Terraform state bucket,
#      IAM role and the Jenkins server
#   2. Jenkins (ansible/jenkins.yml): image with plugins and JCasC, jobs,
#      credentials from SSM Parameter Store
#   3. GitHub push webhook to the new Jenkins
#   4. first CD run: Jenkins creates the k3s node and deploys the latest
#      release with the monitoring stack
#
#   AWS_REGION=eu-central-1 scripts/bootstrap.sh [--yes] [--wait]
#     --yes   apply the platform plan without asking
#     --wait  wait for the CD run and report its result
#
# The GitHub and Docker Hub tokens are asked for once and kept in SSM
# (SecureString); scripts/destroy.sh keeps them. Nothing secret is written to
# the repository.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/common.sh

AUTO_APPROVE=false
WAIT=false
for arg in "$@"; do
  case $arg in
    --yes) AUTO_APPROVE=true ;;
    --wait) WAIT=true ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

export AWS_REGION=${AWS_REGION:-eu-central-1}
echo "==> AWS identity: $(aws sts get-caller-identity --query Arn --output text)"

ensure_secret() { # name prompt
  if [ -z "$(param "$1")" ]; then
    local value
    read -rsp "$2: " value; echo
    put_secret "$1" "$value"
    echo "    stored $1"
  fi
}

echo "==> Secrets in SSM"
ensure_secret /seyoawe/github/token "GitHub token (repo scope)"
ensure_secret /seyoawe/dockerhub/token "Docker Hub access token"
if [ -z "$(param /seyoawe/github/webhook-secret)" ]; then
  put_secret /seyoawe/github/webhook-secret "$(openssl rand -hex 20)"
  echo "    generated /seyoawe/github/webhook-secret"
fi

echo "==> Terraform: platform stack"
terraform -chdir=terraform/bootstrap init -input=false > /dev/null
apply_args=(-input=false -var "aws_region=${AWS_REGION}")
if [ "$AUTO_APPROVE" = true ]; then apply_args+=(-auto-approve); fi
terraform -chdir=terraform/bootstrap apply "${apply_args[@]}"

export JENKINS_ADMIN_PASSWORD; JENKINS_ADMIN_PASSWORD=$(param "$(tf_out admin_password_parameter)")
export GITHUB_TOKEN; GITHUB_TOKEN=$(param /seyoawe/github/token)
export DOCKERHUB_TOKEN; DOCKERHUB_TOKEN=$(param /seyoawe/dockerhub/token)
export GITHUB_WEBHOOK_SECRET; GITHUB_WEBHOOK_SECRET=$(param /seyoawe/github/webhook-secret)
export TF_STATE_BUCKET; TF_STATE_BUCKET=$(tf_out state_bucket)
export ADMIN_CIDR; ADMIN_CIDR=$(tf_out admin_cidr)
export JENKINS_PUBLIC_URL; JENKINS_PUBLIC_URL="$(tf_out jenkins_url)/"

echo "==> Ansible: Jenkins server"
(cd ansible && ansible-playbook -i jenkins_inventory.ini jenkins.yml)

echo "==> GitHub webhook"
github_webhook create "${JENKINS_PUBLIC_URL}github-webhook/"

echo "==> First CD run (k3s node, engine, monitoring)"
jenkins_init "$JENKINS_PUBLIC_URL" "$JENKINS_ADMIN_PASSWORD"
wait_for_job seyoawe-cd 300 || { echo "Jenkins did not load the jobs in time" >&2; exit 1; }
build=$(jenkins_build seyoawe-cd "ACTION=deploy&AUTO_APPROVE=true")
echo "    started ${JENKINS_PUBLIC_URL}job/seyoawe-cd/${build}/"

if [ "$WAIT" = true ]; then
  result=$(wait_for_build seyoawe-cd "$build" 1800)
  echo "    seyoawe-cd #${build}: ${result}"
  [ "$result" = SUCCESS ] || exit 1
fi

cat <<MSG

==> Jenkins is up: $(tf_out jenkins_url)
    user: admin
    password: aws ssm get-parameter --name $(tf_out admin_password_parameter) --with-decryption --query Parameter.Value --output text
    The CI jobs start on their own; every push to main reaches Jenkins through the webhook.
MSG
