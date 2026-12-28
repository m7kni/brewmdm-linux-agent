#!/usr/bin/env bash
# Exercise the manual overlay and each real installer's runtime extraction.
# This job has read access only. No draft, registry or release writer is involved.
set -euo pipefail
archive=$(realpath "$1")
root=$(git rev-parse --show-toplevel)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/bin" "$work/input"
tar -xf "$archive" -C "$work/input" brewmdm brewmdm-agent brewmdm-signer
# Determine the required Swift libraries from the binaries, independently of
# the helper a retry selects. Use the same isolated image that linked them.
tar -cf - -C "$work/input" brewmdm brewmdm-agent brewmdm-signer |
    docker run --rm -i --pull=never --network none --read-only --user 65534:65534 \
        --cap-drop ALL --security-opt no-new-privileges \
        --tmpfs /work:rw,exec,nosuid,nodev,mode=0700,uid=65534,gid=65534 \
        --entrypoint /bin/bash "$SWIFT_IMAGE" -euo pipefail -c \
        'cd /work; tar --no-same-owner -xf -; ldd ./brewmdm ./brewmdm-agent ./brewmdm-signer' |
    awk '$3 ~ /^\/usr\/lib\/swift\/linux\// {sub(".*/", "", $3); print $3}' | sort -u >"$work/expected"
test -s "$work/expected"

# Let check.sh invoke the actual container and consume its output. Stop at
# that boundary so this proof cannot build or stage an installer.
export REAL_DOCKER
REAL_DOCKER=$(command -v docker)
cat >"$work/bin/docker" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ $1 == compose ]]; then exec "$REAL_DOCKER" "$@"; fi
[[ $1 == run && ${!#} == *'bash swift-runtime.sh' ]]
"$REAL_DOCKER" "$@" | tee "$EXTRACTED"
exit 86
EOF
chmod 0755 "$work/bin/docker"

failed=0
for tag in v0.1.1 v0.1.5; do
    git -c advice.detachedHead=false clone --quiet --no-hardlinks --branch "$tag" "$root" "$work/$tag"
    cd "$work/$tag"
    test "$(git rev-parse HEAD)" = "$(git -C "$root" rev-parse "$tag^{commit}")"
    mkdir .release-harness
    git -C "$root" archive HEAD Packaging/ci | tar -xf - -C .release-harness
    current=.release-harness/Packaging/ci
    # Make the trees observably different even when the files happen to match.
    printf '%s\n' 'mkdir runtime' 'touch runtime/libDispatchOnly.so' 'tar -cf - runtime' >"$current/swift-runtime.sh"
    for name in check.sh lifecycle.sh enrol-proof.sh notices.py Dockerfile.deb; do
        printf '\n# current harness fixture\n' >>"$current/$name"
    done
    touch "$current/unlisted"
    TAG="$tag" bash "$current/retry-harness.sh"
    result=0
    PATH="$work/bin:$PATH" EXTRACTED="$work/$tag.tar" BREWMDM_RELEASE_TAG="$tag" \
        bash Packaging/ci/check.sh "$archive" || result=$?
    test "$result" = 86
    tar -tf "$work/$tag.tar" | sed -n 's|^runtime/\(.*\.so.*\)$|\1|p' | sort >"$work/actual"
    echo "$tag extracted $(wc -l <"$work/actual") libraries on $(uname -m)"
    if ! diff -u "$work/expected" "$work/actual"; then
        echo "$tag selected the wrong runtime" >&2
        failed=1
        continue
    fi
    git diff --exit-code HEAD -- Packaging/build.sh Packaging/ci/{swift-runtime.sh,notices.py,Dockerfile.*}
    test ! -e Packaging/ci/unlisted
    cmp "$current/enrol-proof.sh" Packaging/ci/enrol-proof.sh
    if [[ $tag == v0.1.1 ]]; then
        git diff --exit-code HEAD -- Packaging/ci/{check,lifecycle}.sh
    else
        for name in check.sh lifecycle.sh; do cmp "$current/$name" "Packaging/ci/$name"; done
    fi
    echo "$tag retry kept the tagged runtime and packaging inputs"
done
exit "$failed"
