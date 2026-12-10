#!/usr/bin/env bash
# Everything a change must pass, in the order CI runs it. With no arguments it runs every step;
# CI runs the same steps one at a time (RepositoryConventionTests keeps the two in step).
#
#   scripts/check.sh            # all steps
#   scripts/check.sh lint test  # only these
set -euo pipefail
cd "$(dirname "$0")/.."

run_step() {
  case "$1" in
  lint)
    "${SWIFTLINT:-swiftlint}" lint --strict --quiet
    scripts/check_tests_touched.sh
    ;;
  build) swift build ;;
  release) swift build -c release ;;
  test) swift test ;;
  scripts)
    python3 -m unittest discover -s scripts -p 'test_*.py'
    python3 -m unittest discover -s .cursor/skills/verify-superkeet/scripts -p 'test_*.py'
    ;;
  *)
    echo "Unknown step '$1'. Steps: lint build release test scripts" >&2
    exit 2
    ;;
  esac
}

if [ "$#" -eq 0 ]; then set -- lint build release test scripts; fi
for step in "$@"; do
  printf '==> %s\n' "$step"
  run_step "$step"
done
printf '==> all passed: %s\n' "$*"
