#!/usr/bin/env bash
# Tags HEAD as vVERSION and pushes the tag to GitHub.
# The engine and CLI pipelines run on the same push, so the other one may have
# pushed the tag already: that is fine if it points at the same commit.
# Usage: GH_USER=... GH_TOKEN=... REPO_URL=github.com/owner/repo.git push_tag.sh VERSION
set -euo pipefail

tag="v$1"
remote="https://${GH_USER}:${GH_TOKEN}@${REPO_URL}"
head=$(git rev-parse HEAD)

# Lightweight tag (needs no git identity)
git tag --points-at HEAD | grep -qx "$tag" || git tag "$tag"

remote_commit=$(git ls-remote "$remote" "refs/tags/${tag}" | cut -f1)
if [ -z "$remote_commit" ]; then
  if git push "$remote" "$tag"; then
    exit 0
  fi
  # Lost the race between ls-remote and push: read the tag again
  remote_commit=$(git ls-remote "$remote" "refs/tags/${tag}" | cut -f1)
fi

if [ "$remote_commit" = "$head" ]; then
  echo "${tag} already on GitHub at ${head}"
else
  echo "${tag} on GitHub points at ${remote_commit:-nothing}, expected ${head}" >&2
  exit 1
fi
