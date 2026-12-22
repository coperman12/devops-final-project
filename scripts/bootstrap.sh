#!/usr/bin/env bash
# Creates (or updates) the cloud platform: network, Terraform state bucket
# and the Jenkins server. Run from a workstation with AWS credentials.
#
#   AWS_REGION=eu-central-1 scripts/bootstrap.sh
#
# GitHub and Docker Hub tokens are asked for once and kept in SSM Parameter
# Store (SecureString). Nothing secret is written to the repository.
set -euo pipefail
cd "$(dirname "$0")/.."

export AWS_REGION=${AWS_REGION:-eu-central-1}
echo "==> AWS identity: $(aws sts get-caller-identity --query Arn --output text)"

param() {
  aws ssm get-parameter --name "$1" --with-decryption \
    --query Parameter.Value --output text 2>/dev/null || true
}

ensure_secret() { # name prompt
  if [ -z "$(param "$1")" ]; then
    read -rsp "$2: " value; echo
    # The value goes through a private temp file, never the command line.
    tmp=$(mktemp); chmod 600 "$tmp"
    NAME="$1" VALUE="$value" python3 -c 'import json, os
print(json.dumps({"Name": os.environ["NAME"], "Type": "SecureString",
                  "Value": os.environ["VALUE"], "Overwrite": True}))' > "$tmp"
    aws ssm put-parameter --cli-input-json "file://$tmp" > /dev/null
    rm -f "$tmp"
    echo "    stored $1"
  fi
}

echo "==> Secrets in SSM"
ensure_secret /seyoawe/github/token "GitHub token (repo scope)"
ensure_secret /seyoawe/dockerhub/token "Docker Hub access token"

echo "==> Terraform: platform stack"
terraform -chdir=terraform/bootstrap init -input=false > /dev/null
terraform -chdir=terraform/bootstrap apply -var "aws_region=${AWS_REGION}"

tf_out() { terraform -chdir=terraform/bootstrap output -raw "$1"; }

export JENKINS_ADMIN_PASSWORD; JENKINS_ADMIN_PASSWORD=$(param "$(tf_out admin_password_parameter)")
export GITHUB_TOKEN; GITHUB_TOKEN=$(param /seyoawe/github/token)
export DOCKERHUB_TOKEN; DOCKERHUB_TOKEN=$(param /seyoawe/dockerhub/token)
export TF_STATE_BUCKET; TF_STATE_BUCKET=$(tf_out state_bucket)
export ADMIN_CIDR; ADMIN_CIDR=$(tf_out admin_cidr)
export JENKINS_PUBLIC_URL; JENKINS_PUBLIC_URL="$(tf_out jenkins_url)/"

echo "==> Ansible: Jenkins server"
(cd ansible && ansible-playbook -i jenkins_inventory.ini jenkins.yml)

cat <<MSG

==> Jenkins is up: $(tf_out jenkins_url)
    user: admin
    password: aws ssm get-parameter --name $(tf_out admin_password_parameter) --with-decryption --query Parameter.Value --output text
MSG
