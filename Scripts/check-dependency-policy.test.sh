#!/bin/sh
set -eu

repo_root=$(cd -- "$(dirname -- "$0")/.." && pwd)
checker="$repo_root/Scripts/check-dependency-policy.sh"
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-linux-dependency-policy.XXXXXX")
trap 'rm -rf "$temporary_root"' EXIT

# Hosted checks supply an interpreter; prove the fixtures cannot pass on ambient Python.
if test -n "${BREWMDM_POLICY_PYTHON:-}"; then
    mkdir "$temporary_root/bin"
    printf '%s\n' '#!/bin/sh' 'echo "unexpected ambient python3 in dependency policy" >&2' 'exit 1' \
        > "$temporary_root/bin/python3"
    chmod +x "$temporary_root/bin/python3"
    export PATH="$temporary_root/bin:$PATH"
fi

copy_fixture() {
    fixture="$temporary_root/$1"
    mkdir -p "$fixture/docs" "$fixture/Scripts"
    cp "$repo_root/Package.swift" "$fixture/Package.swift"
    cp "$repo_root/Package.resolved" "$fixture/Package.resolved"
    cp "$repo_root/docs/dependency-pinning.md" "$fixture/docs/dependency-pinning.md"
    cp "$checker" "$fixture/Scripts/check-dependency-policy.sh"
    printf '%s\n' "$fixture"
}

run_checker() {
    fixture=$1
    shift
    (
        cd "$fixture"
        unset BREWMDM_AGENT_CORE_ROOT BREWMDM_PROTOCOL_ROOT
        sh Scripts/check-dependency-policy.sh "$@"
    )
}

check_aligned_dependency_pair() (
    fixture=$(copy_fixture aligned-dependency-pair)
    # Use the protocol revision embedded by the new immutable core release.
    # A partial repin must fail through the same policy entry point used in CI.
    perl -pi -e 's/^(let protocolRevision = ")[0-9a-f]{40}"$/${1}b9f9628880ecf8cb997ad946cd8c864b3a9194be"/' \
        "$fixture/Package.swift"
    run_checker "$fixture"
    echo 'aligned-dependency-pair accepted'
)

case "${1:-}" in
    '') check_aligned_dependency_pair ;;
    aligned-dependency-pair) check_aligned_dependency_pair; exit ;;
    *) printf 'unknown dependency-policy case: %s\n' "$1" >&2; exit 2 ;;
esac

fixture=$(copy_fixture baseline)
run_checker "$fixture" >/dev/null
if test -n "${BREWMDM_POLICY_PYTHON:-}"; then
    echo 'dependency policy passed with ambient python3 blocked'
fi

expect_failure() {
    name=$1
    fixture=$2
    output="$temporary_root/$name.output"
    if run_checker "$fixture" >"$output" 2>&1; then
        echo "check-dependency-policy.test: $name unexpectedly passed" >&2
        exit 1
    fi
    grep -F 'check-dependency-policy:' "$output" >/dev/null || {
        echo "check-dependency-policy.test: $name failed without a policy diagnostic" >&2
        cat "$output" >&2
        exit 1
    }
    echo "$name rejected"
}

fixture=$(copy_fixture changed-protocol)
perl -0pi -e 's/b9f9628880ecf8cb997ad946cd8c864b3a9194be/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/g' \
    "$fixture/Package.swift"
expect_failure changed-protocol "$fixture"

fixture=$(copy_fixture changed-core)
perl -0pi -e 's/3bae121ff0e12219bdb0fe84a536d15c75758c72/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/g' \
    "$fixture/Package.resolved"
expect_failure changed-core "$fixture"

fixture=$(copy_fixture changed-equality-document)
perl -0pi -e 's/b9f9628880ecf8cb997ad946cd8c864b3a9194be/cccccccccccccccccccccccccccccccccccccccc/g' \
    "$fixture/docs/dependency-pinning.md"
expect_failure changed-equality-document "$fixture"

# Make real local Git roots and substitute only the fixture's frozen commit IDs.
# CI need not fetch private dependency source to exercise the roots-mode logic.
core_root="$temporary_root/core"
protocol_root="$temporary_root/protocol"
for root in "$core_root" "$protocol_root"; do
    git init -q --template= "$root"
    git -C "$root" -c user.name=Fixture -c user.email=fixture@example.invalid \
        -c commit.gpgsign=false commit -q --allow-empty -m baseline
done
commit_manifest() {
    git -C "$core_root" add Package.swift
    git -C "$core_root" -c user.name=Fixture -c user.email=fixture@example.invalid \
        -c commit.gpgsign=false commit -q -m 'Embed protocol revision'
}

protocol_sha=$(git -C "$protocol_root" rev-parse HEAD)
printf 'let protocolRevision = "%s"\n' "$protocol_sha" > "$core_root/Package.swift"
commit_manifest
core_sha=$(git -C "$core_root" rev-parse HEAD)
git -C "$core_root" -c tag.gpgsign=false tag v0.1.32

roots_fixture() {
    fixture=$(copy_fixture "$1")
    perl -pi -e "s/b9f9628880ecf8cb997ad946cd8c864b3a9194be/$protocol_sha/g; s/3bae121ff0e12219bdb0fe84a536d15c75758c72/$2/g" \
        "$fixture/Package.swift" "$fixture/Package.resolved" "$fixture/docs/dependency-pinning.md" \
        "$fixture/Scripts/check-dependency-policy.sh"
    printf '%s\n' "$fixture"
}

expect_roots_failure() {
    fixture=$1
    reason=$2
    output="$temporary_root/roots.output"
    if run_checker "$fixture" "$core_root" "$protocol_root" >"$output" 2>&1; then
        echo "roots-mode unexpectedly passed (expected: $reason)" >&2
        exit 1
    fi
    if ! grep -Fx "check-dependency-policy: $reason" "$output"; then
        cat "$output" >&2
        exit 1
    fi
}

fixture=$(roots_fixture matching-roots "$core_sha")
run_checker "$fixture" "$core_root" "$protocol_root"

git -C "$core_root" checkout -q --detach HEAD^
expect_roots_failure "$fixture" 'agent-core checkout HEAD does not match Package.resolved'
git -C "$core_root" checkout -q --detach "$core_sha"

git -C "$protocol_root" -c user.name=Fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -q --allow-empty -m 'Wrong protocol checkout'
expect_roots_failure "$fixture" 'protocol checkout HEAD does not match Package.resolved'
git -C "$protocol_root" checkout -q --detach "$protocol_sha"

# Both the checkout and the immutable commit must embed the protocol pin.
printf 'let protocolRevision = "%s"\n' "$core_sha" > "$core_root/Package.swift"
expect_roots_failure "$fixture" 'agent-core checkout does not embed the frozen protocol revision'
commit_manifest
mismatch_sha=$(git -C "$core_root" rev-parse HEAD)
git -C "$core_root" -c tag.gpgsign=false tag -f v0.1.32 >/dev/null
fixture=$(roots_fixture mismatched-embedded-revision "$mismatch_sha")
expect_roots_failure "$fixture" 'agent-core does not embed the frozen protocol revision'
printf 'let protocolRevision = "%s"\n' "$protocol_sha" > "$core_root/Package.swift"
expect_roots_failure "$fixture" 'agent-core does not embed the frozen protocol revision'

echo 'dependency policy mutation tests passed'
