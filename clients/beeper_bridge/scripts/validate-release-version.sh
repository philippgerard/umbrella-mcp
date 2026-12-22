#!/usr/bin/env bash
set -euo pipefail

version="${1:-}"

if [[ ! "$version" =~ ^(0|[1-9][0-9]{0,3})\.(0|[1-9][0-9]?)\.(0|[1-9][0-9]?)$ ]]; then
  echo "version must be numeric MAJOR.MINOR.PATCH without leading zeroes; minor and patch are at most 99" >&2
  exit 1
fi

IFS=. read -r major _minor _patch <<<"$version"
if ((10#$major > 9998)); then
  echo "major version must be at most 9998" >&2
  exit 1
fi

printf '%s\n' "$version"
