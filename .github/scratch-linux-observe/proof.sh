#!/usr/bin/env bash
set -euo pipefail

build() {
    cd /tmp
    mkdir -p product mirrors /proof-out "$HOME"
    mv /tmp/build-input/{core.bundle,protocol.bundle,product.tar,Verify.swift} /tmp/
    test "$(uname -m)" = "$1"
    uname -m
    swift --version

    # Recreate local mirrors from Git objects, not the runner's Git config or environment.
    git init --bare --quiet --initial-branch=observe-proof-pin mirrors/brewmdm-agent-core
    git init --bare --quiet --initial-branch=observe-proof-pin mirrors/protocol
    git -C mirrors/brewmdm-agent-core fetch --quiet /tmp/core.bundle \
        HEAD:refs/heads/observe-proof-pin refs/tags/v0.1.16:refs/tags/v0.1.16
    git -C mirrors/protocol fetch --quiet /tmp/protocol.bundle HEAD:refs/heads/observe-proof-pin
    git clone --quiet --no-local mirrors/brewmdm-agent-core core-checkout
    git clone --quiet --no-local mirrors/protocol protocol-checkout
    test "$(git -C core-checkout rev-parse HEAD)" = "$2"
    test "$(git -C protocol-checkout rev-parse HEAD)" = "$3"
    tar -xf product.tar -C product
    cd product
    sh Scripts/check-dependency-policy.sh /tmp/core-checkout /tmp/protocol-checkout
    swift package --config-path /tmp/swift-config config set-mirror \
        --original https://github.com/m7kni/brewmdm-agent-core.git --mirror file:///tmp/mirrors/brewmdm-agent-core
    swift package --config-path /tmp/swift-config config set-mirror \
        --original https://github.com/brewmdm/protocol.git --mirror file:///tmp/mirrors/protocol
    cp Package.resolved /tmp/locked.resolved
    swiftpm() {
        local command=$1
        shift
        swift "$command" --config-path /tmp/swift-config --disable-dependency-cache --force-resolved-versions "$@"
    }
    swiftpm test
    swiftpm build -c release --product brewmdm
    local bin
    bin=$(swiftpm build -c release --show-bin-path)
    install -m 0555 "$bin/brewmdm" /proof-out/brewmdm
    cmp Package.resolved /tmp/locked.resolved

    # Only now overlay the verifier on the disposable build tree. The copied
    # release binary above was built with the original manifest and lock.
    mkdir -p Sources/ObserveProofVerifier
    cp /tmp/Verify.swift Sources/ObserveProofVerifier/main.swift
    printf '\n%s\n' \
        'package.targets.append(.executableTarget(name: "ObserveProofVerifier", dependencies: [.product(name: "BrewMDMProtocol", package: "protocol")]))' \
        'package.products.append(.executable(name: "ObserveProofVerifier", targets: ["ObserveProofVerifier"]))' >> Package.swift
    swiftpm build -c release --product ObserveProofVerifier
    bin=$(swiftpm build -c release --show-bin-path)
    install -m 0555 "$bin/ObserveProofVerifier" /proof-out/verify
    cmp Package.resolved /tmp/locked.resolved
}

project() {
    test "$(uname -m)" = "$1"
    cd /home/linuxbrew/proof
    local target=/home/linuxbrew/.linuxbrew/bin/brew
    local before after status
    ulimit -f 2048
    unprivileged() {
        timeout -k 2s 20s setpriv --reuid 65534 --regid 65534 --clear-groups --no-new-privs \
            env -i PATH=/usr/bin:/bin HOME=/nonexistent LC_ALL=C.UTF-8 "$@" </dev/null
    }
    test "$(unprivileged id -u)" = 65534
    test "$(unprivileged id -g)" = 65534

    # No Homebrew is present when the same binary checks its fixed prefix.
    test ! -e "$target"
    status=0
    unprivileged ./brewmdm observe >/tmp/unavailable.out 2>/tmp/unavailable.err || status=$?
    test "$status" -eq 1
    test ! -s /tmp/unavailable.out
    printf '%s\n' 'unavailable: Homebrew is not executable at the default Linux prefix' | cmp - /tmp/unavailable.err

    install -D -m 0555 fixture "$target"
    unprivileged test ! -w "$target"
    unprivileged test ! -w "${target%/*}"
    unprivileged test ! -w /home/linuxbrew/.linuxbrew
    unprivileged test ! -w /home/linuxbrew
    unprivileged test ! -w ./brewmdm
    unprivileged test ! -w ./verify

    status=0
    unprivileged ./brewmdm observe install tree >/tmp/usage.out 2>/tmp/usage.err || status=$?
    test "$status" -eq 2
    test ! -s /tmp/usage.out
    printf '%s\n' 'Usage: brewmdm observe' | cmp - /tmp/usage.err

    # Red for the stdout witness, not an alternate product build. Require the
    # verifier's dedicated assertion before trusting the positive fixture.
    status=0
    unprivileged ./verify /dev/null 0 0 >/tmp/red.out 2>/tmp/red.err || status=$?
    test "$status" -eq 42
    test ! -s /tmp/red.out
    printf '%s\n' 'missing or invalid stdout frame' | cmp - /tmp/red.err
    printf '%s\n' 'RED control: missing stdout rejected by the framing assertion'

    before=$(date -u +%s%3N)
    unprivileged ./brewmdm observe >/tmp/observe.out 2>/tmp/observe.err
    after=$(date -u +%s%3N)
    test ! -s /tmp/observe.err
    unprivileged ./verify /tmp/observe.out "$before" "$after"
    printf 'PASS on %s: explicit absence, argv refusal, and conformant fixture projection\n' "$(uname -m)"
}

host() {
    : "${SOURCE:?}" "${CORE:?}" "${PROTOCOL:?}" "${SWIFT_IMAGE:?}" "${EXPECTED_MACHINE:?}" "${RUNNER_TEMP:?}"
    case "$EXPECTED_MACHINE:$(docker version --format '{{.Server.Arch}}')" in
        x86_64:amd64|aarch64:arm64) ;;
        *) echo 'Docker server is not native to the matrix leg' >&2; exit 1 ;;
    esac
    local proof_dir
    proof_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
    # The EXIT trap runs after host() returns, so this path is intentionally not local.
    scratch=$(mktemp -d "$RUNNER_TEMP/d76-linux-observe.XXXXXXXX")
    trap cleanup EXIT
    trap 'exit 124' INT TERM
    mkdir -m 0700 "$scratch/git-home" "$scratch/build" "$scratch/runtime"
    local product=exact-product core=.private-dependencies/brewmdm-agent-core protocol=.private-dependencies/protocol
    clean_git() {
        env -i PATH=/usr/bin:/bin HOME="$scratch/git-home" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
            git --no-replace-objects "$@"
    }
    local checkout rc
    for checkout in . "$product" "$core" "$protocol"; do
        # checkout's persist-credentials:false removes auth before this step.
        # Fail closed if a local auth or include key remains; never print values.
        rc=0
        clean_git -C "$checkout" config --local --no-includes --name-only --get-regexp \
            '^(core\.sshcommand|http\..*extraheader|credential\.|include(if)?\.|url\.)' >/dev/null || rc=$?
        if [[ "$rc" != 1 ]]; then
            echo 'Checkout auth cleanup could not be verified' >&2
            exit 1
        fi
    done
    test "$(clean_git -C "$product" rev-parse HEAD)" = "$SOURCE"
    test "$(clean_git -C "$core" rev-parse HEAD)" = "$CORE"
    test "$(clean_git -C "$protocol" rev-parse HEAD)" = "$PROTOCOL"
    test "$(clean_git -C "$core" rev-parse 'refs/tags/v0.1.16^{commit}')" = "$CORE"
    printf 'Verified checkout auth cleanup; source %s; core %s; protocol %s\n' "$SOURCE" "$CORE" "$PROTOCOL"
    clean_git -C "$product" archive --format=tar --output="$scratch/build/product.tar" "$SOURCE"
    clean_git -C "$core" bundle create "$scratch/build/core.bundle" HEAD refs/tags/v0.1.16
    clean_git -C "$protocol" bundle create "$scratch/build/protocol.bundle" HEAD
    install -m 0444 "$proof_dir/Verify.swift" "$scratch/build/Verify.swift"
    install -m 0444 "$proof_dir/proof.sh" "$scratch/build/proof.sh"
    # Public packages can resolve from the committed lock. No Git configs, key
    # files, checkout directories, runner environment or sockets enter the build.
    tar -cf - -C "$scratch/build" . | docker run -i --cidfile "$scratch/build.cid" \
        --entrypoint /usr/bin/env "$SWIFT_IMAGE" -i PATH=/usr/bin:/bin HOME=/tmp/proof-home LC_ALL=C.UTF-8 \
        bash -euo pipefail -c 'umask 022; mkdir /tmp/build-input; tar -xf - -C /tmp/build-input; exec bash /tmp/build-input/proof.sh build "$@"' \
        build "$EXPECTED_MACHINE" "$CORE" "$PROTOCOL"
    local build_id
    build_id=$(<"$scratch/build.cid")
    docker cp "$build_id:/proof-out/brewmdm" "$scratch/runtime/brewmdm"
    docker cp "$build_id:/proof-out/verify" "$scratch/runtime/verify"
    docker rm "$build_id" >/dev/null
    rm "$scratch/build.cid"
    rm -rf -- "$scratch/build"
    install -m 0444 "$proof_dir/proof.sh" "$scratch/runtime/proof.sh"
    install -m 0444 "$proof_dir/brew.fixture" "$scratch/runtime/fixture"
    (cd "$scratch/runtime" && sha256sum brewmdm verify)

    # Only the two binaries, static fixture and scratch driver cross this hand-off.
    # Staging uses a root-owned tmpfs. Observation and verifier run as nobody.
    tar -cf - -C "$scratch/runtime" brewmdm verify fixture proof.sh | docker run -i --cidfile "$scratch/projection.cid" \
        --network none --ipc none --read-only --cap-drop ALL --cap-add SETUID --cap-add SETGID \
        --security-opt no-new-privileges --pids-limit 64 \
        --tmpfs /home/linuxbrew:rw,exec,nosuid,nodev,mode=0755,size=96m \
        --tmpfs /tmp:rw,noexec,nosuid,nodev,mode=1777,size=8m \
        --entrypoint /usr/bin/env "$SWIFT_IMAGE" -i PATH=/usr/bin:/bin HOME=/nonexistent LC_ALL=C.UTF-8 \
        bash -euo pipefail -c 'umask 022; mkdir /home/linuxbrew/proof; tar --no-same-owner --no-same-permissions -xf - -C /home/linuxbrew/proof; chmod 0555 /home/linuxbrew/proof/{brewmdm,verify}; exec bash /home/linuxbrew/proof/proof.sh project "$@"' \
        project "$EXPECTED_MACHINE"
}

cleanup() {
    local cid
    for cid in "$scratch"/*.cid; do
        if [[ -s "$cid" ]]; then docker rm -f "$(<"$cid")" >/dev/null || true; fi
    done
    rm -rf -- "$scratch"
}

case "${1:-host}" in
    build) shift; build "$@" ;;
    project) shift; project "$@" ;;
    host) host ;;
    *) exit 2 ;;
esac
