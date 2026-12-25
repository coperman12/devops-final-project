#!/usr/bin/env bash
# End-to-end test of a deployed release, run by the CD pipeline:
#   1. download the sawectl binary of release vVERSION and check its sha256
#   2. with it, trigger workflows/default/hello_logger.yaml on the deployed
#      engine (POST /api/default/hello_logger) with a unique run id
#   3. on the node (ansible/e2e.yml): the workflow ran and wrote the run id to
#      logs/logger.log; the pod is deleted and the line is still there after
#      the restart (state volume)
#   4. Prometheus sees the engine API up again after the restart
#   5. (when RAG_URL is given) sawectl ask: the RAG assistant finds the run id
#      in the engine logs and puts it in its answer
#
# Usage: GH_TOKEN=... e2e_test.sh VERSION ENGINE_URL PROMETHEUS_URL [RAG_URL]
#   run from the repository root; terraform/app must hold the deployed state.
set -euo pipefail

version=$1
engine_url=$2
prometheus_url=$3
rag_url=${4:-}
repo=coperman12/devops-final-project
api="https://api.github.com/repos/${repo}"
auth=(-H "Authorization: Bearer ${GH_TOKEN}")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

echo "==> 1. sawectl from release v${version}"
assets=$(curl -sf "${auth[@]}" "${api}/releases/tags/v${version}")
for name in "sawectl-${version}-linux-amd64" "sawectl-${version}-linux-amd64.sha256"; do
  id=$(python3 -c "import sys, json; print(next(str(a['id']) for a in json.load(sys.stdin)['assets'] if a['name'] == '${name}'))" <<< "$assets")
  curl -sf -L "${auth[@]}" -H "Accept: application/octet-stream" "${api}/releases/assets/${id}" -o "${work}/${name}"
done
(cd "$work" && sha256sum -c "sawectl-${version}-linux-amd64.sha256")
sawectl="${work}/sawectl-${version}-linux-amd64"
chmod +x "$sawectl"
echo "    sawectl --version: $("$sawectl" --version) (a promoted binary reports the version it was built as)"

echo "==> 2. trigger hello_logger on ${engine_url}"
run_id="e2e-${BUILD_TAG:-manual}-$(date +%s)"
"$sawectl" run --workflow engine/workflows/default/hello_logger.yaml \
  --server "${engine_url#http://}" \
  --payload "{\"action\": \"hello\", \"run_id\": \"${run_id}\"}"

echo "==> 3. on the node: workflow output, restart, persistence"
(cd ansible && ansible-playbook -i inventory.ini e2e.yml -e "run_id=${run_id}")

echo "==> 4. monitoring sees the engine up after the restart"
for _ in $(seq 1 18); do
  up=$(curl -sf "${prometheus_url}/api/v1/query?query=probe_success%7Bjob%3D%22engine-api%22%7D" |
    python3 -c 'import sys, json; r = json.load(sys.stdin)["data"]["result"]; print(r[0]["value"][1] if r else "")' || true)
  if [ "$up" = 1 ]; then echo "    probe_success = 1"; break; fi
  sleep 10
done
[ "$up" = 1 ] || { echo "Prometheus does not see the engine up" >&2; exit 1; }

if [ -n "$rag_url" ]; then
  echo "==> 5. RAG assistant: ask about run ${run_id}"
  answer=$("$sawectl" ask --server "${rag_url#http://}" \
    "What did the hello_logger workflow log for run ${run_id}, and did the run succeed?")
  echo "$answer" | sed 's/^/    /'
  grep -qF "$run_id" <<< "$answer" || { echo "the answer does not mention run ${run_id}" >&2; exit 1; }
fi

echo "==> E2E passed: release v${version}, run ${run_id}"
