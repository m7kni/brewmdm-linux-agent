#!/usr/bin/env bash
set -euo pipefail
cp -R .release-harness/Packaging/ci/. Packaging/ci/
# The first published packages predate source-commit and the formula units.
# Keep their own installer and lifecycle checks, including installed notices.
if [[ "$TAG" == v0.1.1 ]]; then
  git archive HEAD Packaging/ci/{check,lifecycle}.sh | tar xf -
fi
