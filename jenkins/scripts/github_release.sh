#!/usr/bin/env bash
# Creates the GitHub release vVERSION (if missing) and uploads files as assets.
# Re-running replaces assets with the same name.
# Usage: GH_TOKEN=... github_release.sh VERSION FILE [FILE...]
set -euo pipefail

version=$1; shift
repo=coperman12/devops-final-project
api="https://api.github.com/repos/${repo}"
auth=(-H "Authorization: Bearer ${GH_TOKEN}" -H "Accept: application/vnd.github+json")

json_get() { python3 -c "import sys, json; print(json.load(sys.stdin).get('$1', ''))"; }

release_id=$(curl -s "${auth[@]}" "${api}/releases/tags/v${version}" | json_get id)
if [ -z "$release_id" ]; then
  release_id=$(curl -s "${auth[@]}" -X POST "${api}/releases" \
    -d "{\"tag_name\": \"v${version}\", \"name\": \"v${version}\"}" | json_get id)
  # Both pipelines may race to create it: if creation failed, read it again.
  if [ -z "$release_id" ]; then
    release_id=$(curl -s -f "${auth[@]}" "${api}/releases/tags/v${version}" | json_get id)
  fi
  echo "release v${version}: id ${release_id}"
fi

for file in "$@"; do
  name=$(basename "$file")
  old=$(curl -s "${auth[@]}" "${api}/releases/${release_id}/assets" | python3 -c \
    "import sys, json; print(next((str(a['id']) for a in json.load(sys.stdin) if a['name'] == '${name}'), ''))")
  if [ -n "$old" ]; then
    curl -s -f "${auth[@]}" -X DELETE "${api}/releases/assets/${old}"
  fi
  curl -s -f "${auth[@]}" -H "Content-Type: application/octet-stream" \
    --data-binary @"$file" -o /dev/null \
    "https://uploads.github.com/repos/${repo}/releases/${release_id}/assets?name=${name}"
  echo "uploaded ${name}"
done
