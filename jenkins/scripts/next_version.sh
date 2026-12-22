#!/usr/bin/env bash
# Prints the semantic version for the current commit (without the "v" prefix).
#
# Engine and CLI share one version, so the git tag is the single source of truth:
#   * HEAD already tagged vX.Y.Z -> reuse it (the other pipeline got there first)
#   * otherwise bump the latest tag from the commit messages since that tag:
#       "BREAKING CHANGE" or "type!:"  -> major
#       "feat:"                        -> minor
#       anything else                  -> patch
#   * no tag yet                       -> 0.1.0
#
# Usage: next_version.sh            # print only
#        next_version.sh --tag      # also create the tag locally
set -euo pipefail

existing=$(git tag --points-at HEAD --list 'v*' | sort -V | tail -n1)
if [ -n "$existing" ]; then
  echo "${existing#v}"
  exit 0
fi

last=$(git describe --tags --abbrev=0 --match 'v*' 2>/dev/null || true)
if [ -z "$last" ]; then
  next="0.1.0"
else
  IFS=. read -r major minor patch <<< "${last#v}"
  log=$(git log "${last}..HEAD" --format=%B)
  if grep -qE 'BREAKING CHANGE|^[a-z]+(\([^)]*\))?!:' <<< "$log"; then
    major=$((major + 1)); minor=0; patch=0
  elif grep -qE '^feat(\([^)]*\))?:' <<< "$log"; then
    minor=$((minor + 1)); patch=0
  else
    patch=$((patch + 1))
  fi
  next="${major}.${minor}.${patch}"
fi

if [ "${1:-}" = "--tag" ]; then
  git tag -a "v${next}" -m "Release ${next}"
fi
echo "$next"
