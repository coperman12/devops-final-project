#!/usr/bin/env bash
# Version coupling for an unchanged CLI: copies the binary from release
# vPREV into dist/ under the new version name, without rebuilding it.
# Usage: GH_TOKEN=... promote_cli.sh PREV_VERSION VERSION
set -euo pipefail

prev=$1
version=$2
repo=coperman12/devops-final-project
api="https://api.github.com/repos/${repo}"
auth=(-H "Authorization: Bearer ${GH_TOKEN}")

asset_id=$(curl -s -f "${auth[@]}" "${api}/releases/tags/v${prev}" | python3 -c \
  "import sys, json; print(next(str(a['id']) for a in json.load(sys.stdin)['assets'] if a['name'] == 'sawectl-${prev}-linux-amd64'))")

mkdir -p dist
out="dist/sawectl-${version}-linux-amd64"
curl -s -f -L "${auth[@]}" -H "Accept: application/octet-stream" \
  "${api}/releases/assets/${asset_id}" -o "$out"
chmod +x "$out"
(cd dist && sha256sum "$(basename "$out")" > "$(basename "$out").sha256")
echo "promoted sawectl ${prev} -> ${version} (binary unchanged, built as ${prev})"
