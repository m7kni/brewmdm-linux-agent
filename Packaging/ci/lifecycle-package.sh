#!/usr/bin/env bash
# Keep the enabled reader, its fault injection and all output outside the checkout.
set -euo pipefail
work=$1
format=$2
mkdir "$work/src" "$work/payload"
commit=$(git rev-parse --verify HEAD)
git archive "$commit" | tar xf - -C "$work/src"
python3 -I Packaging/ci/lifecycle_build.py "$work/src"
docker run --rm --cap-drop ALL --security-opt no-new-privileges --user "$(id -u):$(id -g)" \
    -e HOME=/tmp -v "$work:/work" -w /work/src "$SWIFT_IMAGE" bash -euc '
    mkdir /work/traces
    for exe in brewmdm brewmdm-agent brewmdm-signer brewmdm-ubuntu-updater; do
        swift build -j 4 -c release --force-resolved-versions --product "$exe" -Xlinker --trace -v > /work/build.log 2> "/work/traces/$exe" || {
            tail -n 30 /work/build.log "/work/traces/$exe" >&2
            exit 1
        }
    done
    bin=$(swift build -c release --show-bin-path)
    python3 -I Packaging/ci/notices.py /work/traces "$bin"
    cd "$bin"
    set -o pipefail
    bash /work/src/Packaging/ci/swift-runtime.sh | tar xf - -C /work
    cp THIRD-PARTY-NOTICES /work/runtime/'
printf '%s\n' "$commit" > "$work/runtime/source-commit"
docker build --quiet --iidfile "$work/image" - < "Packaging/ci/Dockerfile.$format"
docker run --rm --network none -v "$work:/work" "$(cat "$work/image")" \
    bash /work/src/Packaging/build.sh "$format" 0.0.0 /work/runtime /work/payload
# A successful packager must supply exactly one non-empty installer for this guest.
set -- "$work/payload/"*."$format"
if [[ $# != 1 || ! -f $1 || ! -s $1 ]]; then
    echo "Expected one non-empty $format installer for the lifecycle guest" >&2
    exit 1
fi
