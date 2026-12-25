#!/usr/bin/env bash
# Decides what the current commit releases. Prints KEY=value lines:
#   PREV_VERSION    last release before this commit (empty if none)
#   ENGINE_CHANGED  engine sources differ from PREV_VERSION
#   CLI_CHANGED     CLI sources differ from PREV_VERSION
#   RAG_CHANGED     RAG assistant sources differ from PREV_VERSION
#   RELEASE         true when at least one component changed
#
# Comparing against the previous release (not the previous build) keeps the
# answer the same for all three pipelines and for re-runs of the same commit.
set -euo pipefail

ENGINE_PATHS=(engine docker/Dockerfile.engine)
CLI_PATHS=(cli docker/Dockerfile.cli)
RAG_PATHS=(rag docker/Dockerfile.rag)

# Latest release tag reachable from HEAD, ignoring tags on HEAD itself.
head_tags=$(git tag --points-at HEAD --list 'v*')
prev=$(git tag --merged HEAD --list 'v*' \
  | grep -vxF -e "${head_tags:-__none__}" \
  | sort -V | tail -n1 || true)

changed() {
  if [ -z "$prev" ]; then echo true; return; fi
  if git diff --quiet "$prev" HEAD -- "$@"; then echo false; else echo true; fi
}

engine=$(changed "${ENGINE_PATHS[@]}")
cli=$(changed "${CLI_PATHS[@]}")
rag=$(changed "${RAG_PATHS[@]}")
release=false
if [ "$engine" = true ] || [ "$cli" = true ] || [ "$rag" = true ]; then release=true; fi

echo "PREV_VERSION=${prev#v}"
echo "ENGINE_CHANGED=${engine}"
echo "CLI_CHANGED=${cli}"
echo "RAG_CHANGED=${rag}"
echo "RELEASE=${release}"
