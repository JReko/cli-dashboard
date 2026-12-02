#!/usr/bin/env bash
# tests/shellcheck.sh — lint every tracked shell script with shellcheck.
# Exits non-zero on any finding. Run locally or in CI: ./tests/shellcheck.sh
set -eEuo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

main() {
  local -a scripts=()
  cd "$REPO_DIR"
  mapfile -t scripts < <(git ls-files '*.sh')
  if (( ${#scripts[@]} == 0 )); then
    printf 'no shell scripts found\n' >&2
    return 1
  fi
  shellcheck --version | sed -n 's/^version: /shellcheck /p'
  shellcheck --external-sources "${scripts[@]}"
  printf 'shellcheck: %d files clean\n' "${#scripts[@]}"
}

main "$@"
