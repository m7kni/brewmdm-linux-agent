#!/usr/bin/env bash
set -euo pipefail
trap 'echo "Observation proof failed at line $LINENO" >&2' ERR

test "$(id -u)" = 65534
test "$(uname -m)" = "$1"
brew=/home/linuxbrew/.linuxbrew/bin/brew
observe() { timeout -k 2s 20s ./brewmdm observe "$@" </dev/null; }
outdated=/home/linuxbrew/outdated

echo 'Observe without Homebrew at the default prefix'
test ! -e "$brew"
status=0
observe >unavailable.out 2>unavailable.err || status=$?
test "$status" -eq 1
test ! -s unavailable.out
printf '%s\n' 'unavailable: Homebrew is not executable at the default Linux prefix' | cmp - unavailable.err

# Falsify the stdout verifier using the real unavailable case, before asserting success.
status=0
./verify unavailable.out 0 0 || status=$?
test "$status" -eq 42

echo 'Read only the native Linux lock while Homebrew is absent'
printf '%s' '{"brewfileSourceDigest":"1111111111111111111111111111111111111111111111111111111111111111","createdAt":"2026-12-01T00:00:00Z","formulae":[{"bottles":[{"architecture":"arm64","os":"linux","sha256":"3333333333333333333333333333333333333333333333333333333333333333","tag":"arm64_linux"}],"dependencies":[],"identity":"homebrew/core/tree","platformDetails":[{"architecture":"arm64","dependencies":[],"os":"linux"},{"architecture":"x86_64","dependencies":[],"os":"linux","unavailableReason":"no bottle"}],"revision":1,"version":"2.3.2"}],"generatorVersion":"test","manifestId":"00112233-4455-6677-8899-aabbccddeeff","platforms":[{"architecture":"arm64","os":"linux"},{"architecture":"x86_64","os":"linux"}],"schemaId":"urn:brewmdm:protocol:version-lock-visibility-manifest:v1","schemaVersion":1,"snapshot":{"id":"baseline","tapCommit":"2222222222222222222222222222222222222222"}}' >lock.json
./brewmdm locks <lock.json >lock.out
case "$1" in
    aarch64) grep -Fxq 'homebrew/core/tree 2.3.2_1, bottle listed, dependencies none' lock.out ;;
    x86_64) grep -Fxq 'homebrew/core/tree 2.3.2_1, unavailable (no bottle), dependencies none' lock.out ;;
    *) exit 1 ;;
esac
printf 'x' >>lock.json
status=0
./brewmdm locks <lock.json >bad.out 2>bad.err || status=$?
test "$status" -eq 1
test ! -s bad.out
test ! -e "$brew"

echo 'Install the synthetic probe fixture at the fixed prefix'
mkdir -p "${brew%/*}" /home/linuxbrew/.linuxbrew/Cellar/tree/2.2.1
printf '%s\n' '{"source":{"tap":"fixture_owner/local.tap"}}' >/home/linuxbrew/.linuxbrew/Cellar/tree/2.2.1/INSTALL_RECEIPT.json
cat >"$brew" <<'FIXTURE'
#!/bin/sh
set -eu
if [ "$#" -eq 1 ] && [ "$1" = '--version' ]; then
    printf '%s\n' 'Homebrew 4.6.0'
elif [ "$#" -eq 1 ] && [ "$1" = '--cellar' ]; then
    printf '%s\n' '/home/linuxbrew/.linuxbrew/Cellar'
elif { [ "$#" -eq 3 ] && [ "$1" = info ] && [ "$2" = '--json=v2' ] && [ "$3" = '--installed' ]; } ||
    { [ "$#" -eq 5 ] && [ "$*" = 'info --json=v2 --formula -- fixture_owner/local.tap/tree' ]; }; then
    test "${HOMEBREW_NO_INSTALL_FROM_API:-}" = 1
    test -z "${HOMEBREW_CACHE:-}"
    printf '%s\n' '{"formulae":[{"name":"tree","tap":"fixture_owner/local.tap","installed":[{"version":"2.2.1","installed_on_request":true}],"linked_keg":"2.2.1","keg_only":false,"pinned":false,"outdated":true,"license":"GPL-2.0-only"}],"casks":[]}'
elif [ "$#" -eq 3 ] && [ "$1" = list ] && [ "$2" = '--formula' ] && [ "$3" = '-1' ]; then
    printf '%s\n' 'tree'
elif [ "$#" -eq 2 ] && [ "$1" = outdated ] && [ "$2" = '--json=v2' ]; then
    cat /home/linuxbrew/outdated
else
    exit 64
fi
FIXTURE
chmod 0555 "$brew"

echo 'Reject extra arguments with the fixture present'
status=0
observe install tree >usage.out 2>usage.err || status=$?
test "$status" -eq 2
test ! -s usage.out
printf '%s\n' 'Usage: brewmdm observe' \
    '       brewmdm formulae [--outdated]' \
    '       brewmdm enrol --server URL [--name NAME] [--token-file FILE]' \
    '       brewmdm status [--formula-operations | --ubuntu-updates]' \
    '       brewmdm preview < effective-policy.json' \
    '       brewmdm locks < version-lock.json' | cmp - usage.err

echo 'Check stdout for a fresh, conformant snapshot of the fixture inventory'
before=$(date +%s%3N)
observe >observe.out 2>observe.err
after=$(date +%s%3N)
test ! -s observe.err
./verify observe.out "$before" "$after"
echo 'An incomplete v2 observation must not produce an empty inventory'
status=0
observe --format=v2 >incomplete.out 2>incomplete.err || status=$?
test "$status" -eq 1
test ! -s incomplete.out
printf '%s\n' 'unavailable: Homebrew inventory could not be read or was incomplete' | cmp - incomplete.err

echo 'Check a conformant v2 snapshot of the same inventory'
printf '%s\n' '{"formulae":[{"name":"fixture_owner/local.tap/tree","installed_versions":["2.2.1"],"current_version":"2.2.2","pinned":false,"pinned_version":null}],"casks":[]}' >"$outdated"
before=$(date +%s%3N)
observe --format=v2 >snapshot.out 2>snapshot.err
after=$(date +%s%3N)
test ! -s snapshot.err
./verify snapshot.out "$before" "$after" v2
for option in '' --outdated; do
    timeout -k 2s 20s ./brewmdm formulae ${option:+"$option"} >list.out 2>list.err
    test ! -s list.err
    printf 'FORMULA\tINSTALLED\tAVAILABLE\tSTATE\tBOTTLE\nfixture_owner/local.tap/tree\t2.2.1\t2.2.2\toutdated\tunknown\n' | cmp - list.out
done
status=0
timeout -k 2s 20s ./brewmdm formulae install tree >invalid.out 2>invalid.err || status=$?
test "$status" -eq 2
test ! -s invalid.out
cmp usage.err invalid.err
printf 'Offline observation proof passed on %s (UID %s)\n' "$(uname -m)" "$(id -u)"
