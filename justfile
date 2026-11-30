set shell := ["bash", "-euo", "pipefail", "-c"]
set positional-arguments

# Show the available task surface.
default:
    @just --list

# Install the pre-push hook, then resolve Swift package dependencies into the local .build cache (network required).
setup:
    @if git rev-parse --git-dir >/dev/null 2>&1; then git config core.hooksPath .githooks; fi
    @swift package resolve

# Format the justfile in place; Swift formatting joins when this repo has sources.
[group('check')]
fmt:
    @just --fmt

# Verify the justfile is formatted; Swift formatting joins when this repo has sources.
[group('check')]
fmt-check:
    @just --fmt --check

# Report that this bootstrap repository has no configured source linter yet.
[group('check')]
lint:
    @echo "no linter configured in this bootstrap repo"

# Run the dependency-policy mutation test suite.
[group('check')]
[no-exit-message]
test filter="":
    @sh Scripts/check-dependency-policy.test.sh

# Verify the immutable dependency policy; optional roots verify the matching checkouts.
[group('check')]
[no-exit-message]
policy-check *args:
    @sh Scripts/check-dependency-policy.sh "$@"

# Parse the dependency-only Swift package manifest.
[group('check')]
[no-exit-message]
manifest-check:
    @swift package dump-package >/dev/null

# Fail on diff conflict markers or trailing whitespace in tracked files.
[group('check')]
[no-exit-message]
hygiene-check:
    @git diff --check
    @! git grep -nI -E '[[:blank:]]+$'

# Sweep the lines this branch adds for identifiers that must not be published.
[group('check')]
[no-exit-message]
privacy:
    @python3 .github/privacy/sweep

# Run the complete local gate.
[group('check')]
check: fmt-check lint test policy-check manifest-check hygiene-check

# Run the fast local gate (no Swift): format, lint, policy tests, policy and hygiene checks.
[group('check')]
check-fast: fmt-check lint test policy-check hygiene-check

# CI-only entry points keep each job's executable step to one Just invocation.
[private]
_ci-host: fmt-check lint test policy-check hygiene-check

# Run the pinned Swift manifest parser in Docker so the runner needs no Swift toolchain. The checkout
# goes in over stdin rather than a bind mount: on a CI fleet host the Docker daemon is the host's,
# which would resolve $PWD on the host rather than in the runner.
[private]
_ci-manifest:
    @tar --exclude=./.build --exclude=./target -cf - . | docker run --rm -i "$SWIFT_MANIFEST_IMAGE" sh -c 'mkdir -p /workspace && tar -xf - -C /workspace && cd /workspace && swift package dump-package >/dev/null'

# Run the tracker tool as the m7kni-tracker App (issues) and the owner (Project).
[group('tracker')]
tracker *args:
    #!/usr/bin/env bash
    set -euo pipefail
    export TRACKER_REPO=m7kni/brewmdm-linux-agent TRACKER_PROJECT_OWNER=m7kni TRACKER_PROJECT=2
    export TRACKER_ISSUE_IDENTITY=app TRACKER_PROJECT_IDENTITY=user
    exec tracker-with-token "$@"

# Print the issue a legacy board id (BML-0001) became.
[group('tracker')]
issue id:
    TRACKER_REPO=m7kni/brewmdm-linux-agent tracker legacy {{ quote(id) }}
