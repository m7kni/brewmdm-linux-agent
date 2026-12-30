set shell := ["bash", "-euo", "pipefail", "-c"]
set positional-arguments

# Use the same read-only checks locally and in the hosted tool images.
swiftlint_image := env('SWIFTLINT_IMAGE', 'ghcr.io/realm/swiftlint:0.65.1@sha256:f47e083201e47a136cda5ae847595bfe00226c444ca226fa74fa5dc648a9b057')
swift_format_image := env('SWIFT_IMAGE', 'docker.io/library/swift:6.4.3-jammy@sha256:a76121ceda0315af40b7c15e71a8447248a318787b0d8b41b212a2812279542f')
swift_lint_paths := 'Sources Tests .github/linux-observe/Verify.swift'
swiftlint_check := 'swiftlint lint --strict --no-cache --config .swiftlint.yml Sources Tests .github/linux-observe/Verify.swift'
swift_format_check := 'swift format lint --strict --recursive --configuration .swift-format Sources Tests .github/linux-observe/Verify.swift'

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
    ln -s "$protocol" "$work/brewmdm-protocol"
    swift package --config-path "$work/config" config set-mirror \
        --original https://github.com/m7kni/brewmdm-agent-core.git --mirror "file://$work/brewmdm-agent-core"
    swift package --config-path "$work/config" config set-mirror \
        --original https://github.com/m7kni/brewmdm-protocol.git --mirror "file://$work/brewmdm-protocol"
    uname -m
    swift --version
    cache=(--disable-dependency-cache)
    if [[ -d /swift-cache/repositories && ${3:-} == observe-proof ]]; then
        # Restored Git repositories belong to the runner, not the container user.
        chown -R 0:0 /swift-cache/repositories
        cache=(--cache-path /swift-cache)
    fi
    swiftpm() { swift "$1" --config-path "$work/config" "${cache[@]}" --force-resolved-versions "${@:2}"; }
    if [[ ${3:-} == observe-proof ]]; then
        cp Package.resolved "$work/Package.resolved"
        if [[ -d /swift-cache/repositories ]]; then
            # Retry only dependency retrieval, never tests or compilation.
            swiftpm package resolve || { sleep 3; swiftpm package resolve; }
            cmp Package.resolved "$work/Package.resolved"
        fi
    fi
    swiftpm test
    if [[ ${3:-} == observe-proof ]]; then
        # The worker refuses root before reaching the final launch deadline.
        # Run the same suite as an ordinary user too, using the pinned Swift image.
        if [[ $(id -u) == 0 ]]; then
            tests=$(swiftpm build --show-bin-path)
            setpriv --reuid=65534 --regid=65534 --clear-groups --no-new-privs \
                "$tests/BrewMDMLinuxEnrolmentTests-test-runner" --testing-library swift-testing --filter FormulaExecutorTests
        fi
        # Swift writes verbose commands to stdout and linker traces to stderr.
        # Mixing the streams can splice a compiler command into an input path.
        mkdir "$work/traces"
        for exe in brewmdm brewmdm-agent brewmdm-signer brewmdm-ubuntu-updater; do
            swiftpm build -c release --product "$exe" -Xlinker --trace -v > "$work/build.log" 2> "$work/traces/$exe" || {
                tail -n 80 "$work/build.log" "$work/traces/$exe" >&2
                exit 1
            }
        done
        cmp Package.resolved "$work/Package.resolved"
        bin=$(swiftpm build -c release --show-bin-path)
        install -D -m 0555 "$bin/brewmdm" "$work/proof/brewmdm"
        install -m 0555 "$bin/brewmdm-agent" "$bin/brewmdm-signer" "$bin/brewmdm-ubuntu-updater" "$work/proof/"

        # Preserve the checkout that supplied the binaries, even if packaging happens later.
        printf '%s\n' "$4" > "$work/proof/source-commit"
        python3 -I Packaging/ci/notices.py "$work/traces" "$work/proof"

        # Build the verifier only after saving the release binary from the unmodified manifest.
        install -D -m 0444 .github/linux-observe/Verify.swift Sources/ObserveProofVerifier/main.swift
        printf '\n%s\n' \
            'package.targets.append(.executableTarget(name: "ObserveProofVerifier", dependencies: [.product(name: "BrewMDMProtocol", package: "brewmdm-protocol")]))' \
            'package.products.append(.executable(name: "ObserveProofVerifier", targets: ["ObserveProofVerifier"]))' >> Package.swift
        swiftpm build -c release --product ObserveProofVerifier
        cmp Package.resolved "$work/Package.resolved"
        install -m 0555 "$bin/ObserveProofVerifier" "$work/proof/verify"
        # In this disposable image only, build an enrolment probe after saving the package inputs.
        mkdir "$work/probe"
        cp -R Sources "$work/probe/"
        python3 -I Packaging/ci/lifecycle_build.py "$work/probe" bootstrap
        cp "$work/probe/Sources/BrewMDMLinuxEnrolment/LinuxEnrolment.swift" Sources/BrewMDMLinuxEnrolment/
        cp "$work/probe/Sources/BrewMDMLinuxEnrolmentHTTP/EnrolmentHTTPClient.swift" Sources/BrewMDMLinuxEnrolmentHTTP/
        swiftpm build -c release --product brewmdm-agent
        cmp Package.resolved "$work/Package.resolved"
        install -m 0555 "$bin/brewmdm-agent" "$work/proof/bootstrap-probe"
        tar -cf - -C "$work/proof" brewmdm brewmdm-agent brewmdm-signer brewmdm-ubuntu-updater source-commit THIRD-PARTY-NOTICES verify bootstrap-probe -C "$PWD/.github/linux-observe" proof.sh >&3
    else
        swiftpm build -c release
    fi
'''

# Show the available task surface.
default:
    @just --list

# Install the pre-push hook, then resolve Swift package dependencies into the local .build cache (network required).
setup:
    @if git rev-parse --git-dir >/dev/null 2>&1; then git config core.hooksPath .githooks; fi
    @swift package resolve

# Format the justfile and Swift sources in place.
[group('check')]
fmt:
    @just --fmt
    @swift format format --in-place --recursive --configuration .swift-format {{ swift_lint_paths }}

# Verify the justfile is formatted without needing a Swift toolchain.
[group('check')]
fmt-check:
    @just --fmt --check

# Check Swift source and test style with SwiftLint and swift-format.
[group('check')]
[no-exit-message]
lint:
    #!/usr/bin/env bash
    set -euo pipefail
    if command -v swiftlint >/dev/null 2>&1; then
        {{ swiftlint_check }}
    elif command -v docker >/dev/null 2>&1; then
        just _ci-swiftlint
    else
        echo 'just lint requires swiftlint on PATH or Docker' >&2
        exit 1
    fi
    if swift format --version >/dev/null 2>&1; then
        {{ swift_format_check }}
    elif command -v docker >/dev/null 2>&1; then
        just _ci-swift-format
    else
        echo 'just lint requires swift format on PATH or Docker' >&2
        exit 1
    fi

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

# Exercise release assembly, interruption and retries without contacting GitHub.
[group('check')]
test-release:
    @python3 -B Packaging/ci/release_test.py

# Exercise the package notice gate without downloading sources.
[group('check')]
test-notices:
    @python3 -I Packaging/ci/notices.py check
    @python3 -B Packaging/ci/notices_test.py

# Check the joined proof's verdict without starting a guest.
[group('check')]
test-lifecycle:
    @python3 -B Packaging/ci/lifecycle_test.py

# Exercise the Ubuntu security update solver, applier refusals and packaging boundaries.
[group('check')]
test-ubuntu-apply:
    @python3 -B Packaging/ci/ubuntu-apply-test.py

# Run the two-boot proof on one disposable hosted runner.
[private]
_ci-joined-lifecycle: test-lifecycle
    @SWIFT_IMAGE={{ quote(swift_format_image) }} bash Packaging/ci/joined-lifecycle.sh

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
check: fmt-check lint test policy-check manifest-check hygiene-check test-release test-notices test-lifecycle test-ubuntu-apply

# Run the fast local gate (no Swift): justfile format, policy tests, policy and hygiene checks.
[group('check')]
check-fast: fmt-check test policy-check hygiene-check test-release test-notices test-lifecycle test-ubuntu-apply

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
_ci-host: fmt-check test policy-check hygiene-check test-release test-notices test-lifecycle test-ubuntu-apply

# Stream only lint inputs; no runner paths, dependency checkouts or credentials enter the containers.
[private]
_ci-swiftlint:
    @tar -cf - .swiftlint.yml {{ swift_lint_paths }} | docker run --rm -i --network none --user 65534:65534 --cap-drop ALL --security-opt no-new-privileges --entrypoint /bin/sh {{ quote(swiftlint_image) }} -ec 'cd "$(mktemp -d)"; tar --no-same-owner -xf -; swiftlint version; exec /bin/sh -ec "$1"' swift-lint {{ quote(swiftlint_check) }}

[private]
_ci-swift-format:
    @tar -cf - .swift-format {{ swift_lint_paths }} | docker run --rm -i --network none --user 65534:65534 --cap-drop ALL --security-opt no-new-privileges --entrypoint /bin/sh {{ quote(swift_format_image) }} -ec 'cd "$(mktemp -d)"; tar --no-same-owner -xf -; swift --version; exec /bin/sh -ec "$1"' swift-format-lint {{ quote(swift_format_check) }}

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
    for key, identity in (("core", "brewmdm-agent-core"), ("protocol", "brewmdm-protocol")):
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
    #!/usr/bin/env bash
    set -euo pipefail
    mounts=()
    if [[ -n ${SWIFT_REPOSITORIES:-} ]]; then
        mkdir -p "$SWIFT_REPOSITORIES"
        mounts+=(--mount "type=bind,src=$SWIFT_REPOSITORIES,dst=/swift-cache/repositories")
        just _ci-pull-swift
    fi
    tar --exclude=./.git --exclude=./.build --exclude=./codex -cf - . | docker run --rm -i "${mounts[@]}" --entrypoint /bin/bash "$SWIFT_IMAGE" -euo pipefail -c 'exec 3>&1 >&2; test "$(uname -m)" = "$2"; mkdir /src; tar --no-same-owner -xf - -C /src; cd /src; python3 --version; core=/src/.private-dependencies/brewmdm-agent-core; protocol=/src/.private-dependencies/protocol; sh Scripts/check-dependency-policy.sh "$core" "$protocol"; exec bash -c "$1" swift-gate "$core" "$protocol" observe-proof "$3"' swift-image {{ quote(swift_gate) }} "$EXPECTED_MACHINE" "$(git rev-parse --verify HEAD)"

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

# Compare the Swift libraries that two tagged retries would package. No release writes.
[private]
_ci-retry-proof archive:
    @bash Packaging/ci/retry-proof.sh {{ quote(archive) }}

# Build and exercise native packages from the CLI already built by the hosted Swift gate.
[private]
_ci-packages archive proof="all":
    @if [[ {{ quote(proof) }} != all ]]; then just _ci-pull-swift; fi
    @bash Packaging/ci/check.sh {{ quote(archive) }} {{ quote(proof) }}

# Fresh hosted runners need the pinned image before the offline runtime collector.
[private]
_ci-pull-swift:
    @docker pull "$SWIFT_IMAGE" >&2 || { sleep 3; docker pull "$SWIFT_IMAGE" >&2; }

# Start the packaged unit under the hosted runner's systemd against a fresh Homebrew. The script
# changes the machine it runs on, so it refuses anything but a GitHub-hosted runner.
[private]
_ci-systemd package:
    @if [[ -n "${BREWMDM_PROOF_SERVER_IMAGE:-}" && ! "$BREWMDM_PROOF_SERVER_IMAGE" =~ ^[a-z0-9][a-zA-Z0-9._:/-]*@sha256:[0-9a-f]{64}$ ]]; then echo 'expected a control plane image pinned by digest' >&2; exit 2; fi
    @sudo --preserve-env=GITHUB_ACTIONS,RUNNER_ENVIRONMENT,BREWMDM_PROOF_SERVER_IMAGE,BREWMDM_PROOF_UBUNTU_UPDATES bash Packaging/ci/systemd-proof.sh {{ quote(package) }}

# Resolve the source tag, prepare checksums or publish the verified packages.
[private]
_release *args:
    @python3 -I Packaging/ci/release.py "$@"
