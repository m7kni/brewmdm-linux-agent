#!/usr/bin/env bash
set -euo pipefail
# Resolve the runtime from the same pinned image that linked the executables.
# Do not bundle the distribution's C libraries: the packages depend on them.
ldd ./brewmdm ./brewmdm-agent ./brewmdm-signer ./brewmdm-ubuntu-updater > linkage
if grep -F 'not found' linkage; then
    exit 1
fi
awk '$3 ~ /^\/usr\/lib\/swift\/linux\// {print $3}' linkage | sort -u > libraries
test -s libraries
mkdir runtime
install -m 0755 brewmdm brewmdm-agent brewmdm-signer brewmdm-ubuntu-updater runtime/
while IFS= read -r lib; do
    install -m 0644 "$lib" runtime/
done < libraries
tar -cf - runtime
