#!/usr/bin/env bash
# Keep the enabled reader, its fault injection and all output outside the checkout.
set -euo pipefail
work=$1
format=$2
mkdir "$work/src" "$work/payload"
git archive HEAD | tar xf - -C "$work/src"
python3 -I Packaging/ci/lifecycle_build.py "$work/src"
docker run --rm --cap-drop ALL --security-opt no-new-privileges --user "$(id -u):$(id -g)" \
    -e HOME=/tmp -v "$work:/work" -w /work/src "$SWIFT_IMAGE" bash -euc '
    swift build -j 4 -c release --force-resolved-versions -Xlinker --trace -v > /work/build.log 2>&1 || {
        tail -n 30 /work/build.log
        exit 1
    }
    bin=$(swift build -c release --show-bin-path)
    python3 -I Packaging/ci/notices.py /work/build.log "$bin"
    cd "$bin"
    set -o pipefail
    bash /work/src/Packaging/ci/swift-runtime.sh | tar xf - -C /work
    cp THIRD-PARTY-NOTICES /work/runtime/'
docker build --quiet --iidfile "$work/image" - < "Packaging/ci/Dockerfile.$format"
docker run --rm --network none -v "$work:/work" "$(cat "$work/image")" \
    bash /work/src/Packaging/build.sh "$format" 0.0.0 /work/runtime /work/payload
