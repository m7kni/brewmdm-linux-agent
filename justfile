set shell := ["bash", "-euo", "pipefail", "-c"]
set positional-arguments

# The Linux Swift gate's steps, shared by `swift-check` and the CI image run. Arguments: the agent-core
# root, then the protocol root. SwiftPM names a mirrored package after the last component of the
# mirror URL, so the mirrors are symlinks carrying the canonical identities in Package.resolved.
# --force-resolved-versions builds exactly the committed lock and fails rather than re-resolve.
swift_gate := '''
    set -euo pipefail
    core=$(cd "$1" && pwd -P)
    protocol=$(cd "$2" && pwd -P)
    work=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-linux-swift.XXXXXX")
    trap 'rm -rf "$work"' EXIT
    ln -s "$core" "$work/brewmdm-agent-core"
    ln -s "$protocol" "$work/protocol"
    swift package --config-path "$work/config" config set-mirror \
        --original https://github.com/m7kni/brewmdm-agent-core.git --mirror "file://$work/brewmdm-agent-core"
    swift package --config-path "$work/config" config set-mirror \
        --original https://github.com/brewmdm/protocol.git --mirror "file://$work/protocol"
    uname -m
    swift --version
    swiftpm() { swift "$1" --config-path "$work/config" --disable-dependency-cache --force-resolved-versions "${@:2}"; }
    if [[ ${3:-} == observe-proof ]]; then
        cp Package.resolved "$work/Package.resolved"
    fi
    swiftpm test
    swiftpm build -c release
    if [[ ${3:-} == observe-proof ]]; then
        cmp Package.resolved "$work/Package.resolved"
        bin=$(swiftpm build -c release --show-bin-path)
        install -D -m 0555 "$bin/brewmdm" "$work/proof/brewmdm"

        # Build the verifier only after saving the release binary from the unmodified manifest.
        install -D -m 0444 .github/linux-observe/Verify.swift Sources/ObserveProofVerifier/main.swift
        printf '\n%s\n' \
            'package.targets.append(.executableTarget(name: "ObserveProofVerifier", dependencies: [.product(name: "BrewMDMProtocol", package: "protocol")]))' \
            'package.products.append(.executable(name: "ObserveProofVerifier", targets: ["ObserveProofVerifier"]))' >> Package.swift
        swiftpm build -c release --product ObserveProofVerifier
        cmp Package.resolved "$work/Package.resolved"
        install -m 0555 "$bin/ObserveProofVerifier" "$work/proof/verify"
        tar -cf - -C "$work/proof" brewmdm verify -C "$PWD/.github/linux-observe" proof.sh >&3
    fi
'''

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

# Parse the Swift package manifest.
[group('check')]
[no-exit-message]
manifest-check:
    @swift package dump-package >/dev/null

# Build against agent-core and protocol checkouts at the pinned commits (Linux; fetches public packages).
[group('check')]
[no-exit-message]
swift-check core protocol:
    @just policy-check {{ quote(core) }} {{ quote(protocol) }}
    @bash -c {{ quote(swift_gate) }} swift-gate {{ quote(core) }} {{ quote(protocol) }}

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
_ci-policy-python:
    #!/usr/bin/env bash
    set -euo pipefail
    export UV_PYTHON_INSTALL_DIR="$RUNNER_TEMP/policy-interpreters"
    version=$(<.python-version)
    uv venv --no-config --no-project --managed-python --python "$version" "$RUNNER_TEMP/policy-python"
    python="$RUNNER_TEMP/policy-python/bin/python"
    actual=$("$python" -I --version)
    printf 'Policy Python: %s (%s)\n' "$python" "$actual"
    test "$actual" = "Python $version"

[private]
_ci-host: fmt-check lint test policy-check hygiene-check

# Run the pinned Swift manifest parser in Docker so the runner needs no Swift toolchain. The checkout
# goes in over stdin rather than a bind mount: on a CI fleet host the Docker daemon is the host's,
# which would resolve $PWD on the host rather than in the runner.
[private]
_ci-manifest:
    @tar --exclude=./.build --exclude=./target -cf - . | docker run --rm -i "$SWIFT_MANIFEST_IMAGE" sh -c 'mkdir -p /workspace && tar -xf - -C /workspace && cd /workspace && swift package dump-package >/dev/null'

# Print the agent-core and protocol commits Package.resolved pins, as GitHub step outputs.
[private]
_ci-pins:
    #!/usr/bin/env bash
    set -euo pipefail
    exec "$RUNNER_TEMP/policy-python/bin/python" -I - <<'PY'
    import json
    import re
    import sys

    print(f"Pin reader Python: {sys.executable} ({sys.version.split()[0]})", file=sys.stderr)
    with open("Package.resolved", encoding="utf-8") as handle:
        pins = json.load(handle)["pins"]
    for key, identity in (("core", "brewmdm-agent-core"), ("protocol", "protocol")):
        revisions = [pin["state"]["revision"] for pin in pins if pin.get("identity") == identity]
        if len(revisions) != 1 or not re.fullmatch(r"[0-9a-f]{40}", revisions[0]):
            raise SystemExit(f"Package.resolved must pin {identity} to exactly one full commit")
        print(f"{key}={revisions[0]}")
    PY

# Run the dependency checker and Swift gate inside the native image. The pinned Swift/LLDB
# base-image Python is independent of the runner-side policy interpreter. Stdout carries
# only the small proof archive; build and policy logs go to stderr.
[private]
_ci-swift:
    @tar --exclude=./.git --exclude=./.build -cf - . | docker run --rm -i --entrypoint /bin/bash "$SWIFT_IMAGE" -euo pipefail -c 'exec 3>&1 >&2; test "$(uname -m)" = "$2"; mkdir /src; tar --no-same-owner -xf - -C /src; cd /src; python3 --version; core=/src/.private-dependencies/brewmdm-agent-core; protocol=/src/.private-dependencies/protocol; sh Scripts/check-dependency-policy.sh "$core" "$protocol"; exec bash -c "$1" swift-gate "$core" "$protocol" observe-proof' swift-image {{ quote(swift_gate) }} "$EXPECTED_MACHINE"

# Neither the source tree, dependency checkouts, nor runner credentials enter this container.
[private]
_ci-observe:
    @docker run --rm -i --pull=never --network none --read-only --user 65534:65534 --cap-drop ALL --security-opt no-new-privileges --env HOME=/nonexistent --tmpfs /proof:rw,exec,nosuid,nodev,mode=0700,uid=65534,gid=65534 --tmpfs /home/linuxbrew:rw,exec,nosuid,nodev,mode=0700,uid=65534,gid=65534 --entrypoint /bin/bash "$SWIFT_IMAGE" -euo pipefail -c 'cd /proof; tar --no-same-owner -xf -; exec bash proof.sh "$1"' observe-image "$EXPECTED_MACHINE"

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

# Build and exercise native packages from the CLI already built by the hosted Swift gate.
[private]
_ci-packages archive:
    @bash Packaging/ci/check.sh {{ quote(archive) }}
