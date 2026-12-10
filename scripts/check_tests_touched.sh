#!/usr/bin/env bash
# Fails when a change edits logic under Sources/Superkeet/Models without editing any test.
# It compares the working tree with where the branch left main, so it sees committed and
# uncommitted work alike. With nothing to compare (a shallow CI checkout, main itself) it passes.
#
# In trial runs, six of nine changes to existing model logic arrived with no test; the sentence
# "new pure-logic code must have tests" did not prevent that, and RepositoryConventionTests only
# sees whole files that no test names.
set -euo pipefail
cd "$(dirname "$0")/.."

base="${CHECK_BASE:-}"
if [ -z "$base" ]; then
  for candidate in origin/main main; do
    if git rev-parse --verify --quiet "$candidate" >/dev/null; then
      base="$(git merge-base HEAD "$candidate" 2>/dev/null || true)"
      [ -n "$base" ] && break
    fi
  done
fi
[ -n "$base" ] || base="$(git rev-parse HEAD)"

changed="$( { git diff --name-only "$base" --; git ls-files --others --exclude-standard; } | sort -u)"
models="$(printf '%s\n' "$changed" | grep -E '^Sources/Superkeet/Models/.*\.swift$' || true)"
tests="$(printf '%s\n' "$changed" | grep -E '^Tests/SuperkeetTests/.*\.swift$' || true)"

if [ -n "$models" ] && [ -z "$tests" ]; then
  {
    echo "Model logic changed without a test change:"
    printf '  %s\n' $models
    echo "Add or extend a test under Tests/SuperkeetTests for the behaviour you changed."
    echo "For a change with no behaviour to test (a rename, a comment), run with ALLOW_UNTESTED_MODELS=1."
  } >&2
  [ "${ALLOW_UNTESTED_MODELS:-}" = "1" ] || exit 1
fi
