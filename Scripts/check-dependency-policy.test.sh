#!/bin/sh
set -eu

repo_root=$(cd -- "$(dirname -- "$0")/.." && pwd)
checker="$repo_root/Scripts/check-dependency-policy.sh"
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-linux-dependency-policy.XXXXXX")
trap 'rm -rf "$temporary_root"' EXIT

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
    (
        cd "$fixture"
        sh Scripts/check-dependency-policy.sh
    )
}

fixture=$(copy_fixture baseline)
run_checker "$fixture" >/dev/null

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
perl -0pi -e 's/2e26a989f186d9864895265ca7e572db3bc571f5/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/g' \
    "$fixture/Package.swift"
expect_failure changed-protocol "$fixture"

fixture=$(copy_fixture changed-core)
perl -0pi -e 's/926d80294ad6003e937a5e6ec955212ad85cced5/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/g' \
    "$fixture/Package.resolved"
expect_failure changed-core "$fixture"

fixture=$(copy_fixture changed-equality-document)
perl -0pi -e 's/2e26a989f186d9864895265ca7e572db3bc571f5/cccccccccccccccccccccccccccccccccccccccc/g' \
    "$fixture/docs/dependency-pinning.md"
expect_failure changed-equality-document "$fixture"

echo 'dependency policy mutation tests passed'
