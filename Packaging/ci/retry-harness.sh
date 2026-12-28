#!/usr/bin/env bash
# Run in the tag checkout. Only these test files may come from the dispatch
# checkout. The runtime selector, notices and package build images stay put.
set -euo pipefail
tests=(
    brew.fixture local.conf.fixture updates-test.py
    systemd-proof.sh signer-proof.sh signer-client.py enrol-proof.sh enrol-server.py
    joined-proof.sh joined/actions.py joined/compose.yaml joined/console.py
    joined/provider.py joined/proxy.conf joined/roles.sh joined/settings.sh
)
# The first published installers predate source-commit and the formula units.
# They need their original packaging and lifecycle checks, including notices.
if [[ $TAG != v0.1.1 ]]; then
    tests+=(check.sh lifecycle.sh scriptlets-test.sh)
fi
for file in "${tests[@]}"; do
    cp -- ".release-harness/Packaging/ci/$file" "Packaging/ci/$file"
done
