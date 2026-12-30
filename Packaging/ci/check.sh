#!/usr/bin/env bash
set -euo pipefail
archive=$1
: "${SWIFT_IMAGE:?CI must supply the pinned build image}"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
source=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
commit=$(git -C "$source" rev-parse --verify HEAD)
bash "$source/ci/scriptlets-test.sh"
version=${BREWMDM_RELEASE_TAG:-v0.0.2}
version=${version#v}
# Manual retries pair the current tests with the tag's files and recipes.
collector=(brewmdm-ubuntu-updates.service ubuntu-updates.conf)
updater_files=()
updater_tests=()
programs=(brewmdm brewmdm-agent brewmdm-signer)
prove_updates=1
if [[ $version == 0.1.[2345] ]]; then
    collector=()
    prove_updates=0
fi
if [[ -f "$source/ubuntu-apply.py" ]]; then
    programs+=(brewmdm-ubuntu-updater)
    updater_files=(ubuntu-apply.py brewmdm-ubuntu-updater.socket brewmdm-ubuntu-updater.service ubuntu-updater.conf)
    updater_tests=(ubuntu-apply-test.py)
fi

# Exercise the hosted recipe without privilege or machine changes. Model sudo dropping
# the image unless asked to keep it. An invalid override must fail before sudo.
(
    cd "$source/.."
    mkdir "$work/bin"
    cat >"$work/bin/sudo" <<'EOF'
#!/bin/bash
if [[ ${BREWMDM_PROOF_UBUNTU_UPDATES:-0} == 1 && ",${1#--preserve-env=}," != *,BREWMDM_PROOF_UBUNTU_UPDATES,* ]]; then
    echo 'Joined proof lost the Ubuntu assessment check' >&2
    exit 1
fi
case ",${1#--preserve-env=}," in
    *,BREWMDM_PROOF_SERVER_IMAGE,*) echo "${BREWMDM_PROOF_SERVER_IMAGE:-default}" ;;
    *) echo default ;;
esac
EOF
    chmod 0755 "$work/bin/sudo"
    export PATH="$work/bin:$PATH" GITHUB_ACTIONS=false
    image=registry.example.test/control-plane:fixture
    pinned="$image@sha256:$(printf '%064d' 1)"
    test "$(BREWMDM_PROOF_SERVER_IMAGE='' just _ci-systemd test.deb)" = default
    if [[ $(BREWMDM_PROOF_UBUNTU_UPDATES="$prove_updates" BREWMDM_PROOF_SERVER_IMAGE="$pinned" just _ci-systemd test.deb) != "$pinned" ]]; then
        echo 'Joined proof lost the requested control plane digest' >&2
        exit 1
    fi
    if BREWMDM_PROOF_SERVER_IMAGE="$image" just _ci-systemd test.deb >"$work/invalid" 2>&1; then
        echo 'Joined proof accepted an unpinned image' >&2
        exit 1
    fi
    grep -Fq 'expected a control plane image pinned by digest' "$work/invalid"
)

# Render the default used by both joined proofs, without pulling or starting anything.
# A release tag keeps the index when main moves and the edge tag ages out.
# Compose checks the env_file path even when it does not resolve its contents.
: >"$work/server.env"
image=$(BREWMDM_PROOF_SERVER_IMAGE='' BREWMDM_PROOF_WORK="$work" DATABASE_PASSWORD=fixture \
    docker compose --env-file /dev/null -f "$source/ci/joined/compose.yaml" \
        config --no-env-resolution --format json | \
    python3 -c 'import json, sys; print(json.load(sys.stdin)["services"]["control-plane"]["image"])')
release_pin='^ghcr\.io/m7kni/brewmdm-control-plane:v?[0-9]+\.[0-9]+\.[0-9]+@sha256:[0-9a-f]{64}$'
if [[ ! $image =~ $release_pin ]]; then
    echo 'Joined proof default must pin a released control plane image by digest' >&2
    exit 1
fi

mkdir "$work/input"
# The native observation gate emits this archive. Send only its release programs
# to packaging, not the verifier, checkout, private dependencies or credentials.
for program in "${programs[@]}"; do
    tar -xOf "$archive" "$program" > "$work/input/$program"
    test -s "$work/input/$program"
    chmod 0555 "$work/input/$program"
done
tar -cf - -C "$work/input" "${programs[@]}" -C "$source/ci" swift-runtime.sh \
    | docker run --rm -i --pull=never --network none --read-only --user 65534:65534 \
        --cap-drop ALL --security-opt no-new-privileges \
        --tmpfs /work:rw,exec,nosuid,nodev,mode=0700,uid=65534,gid=65534 \
        --entrypoint /bin/bash "$SWIFT_IMAGE" \
        -euo pipefail -c 'cd /work; tar --no-same-owner -xf -; bash swift-runtime.sh' \
    | tar --no-same-owner -xf - -C "$work"

tar -xOf "$archive" source-commit > "$work/runtime/source-commit"
if [[ $(<"$work/runtime/source-commit") != "$commit" ]]; then
    echo 'The executables and the packaging checkout come from different commits.' >&2
    exit 1
fi
if ! tar -xOf "$archive" THIRD-PARTY-NOTICES > "$work/runtime/THIRD-PARTY-NOTICES" ||
    [[ ! -s "$work/runtime/THIRD-PARTY-NOTICES" ]]; then
    echo 'Cannot package this build because its third-party notices are missing.' >&2
    exit 1
fi

# The base images fetch only distro tooling during setup. All lifecycle
# scenarios then run with no network, on the same native CPU as the build.
machine=$(uname -m)
previous=${BREWMDM_PREVIOUS_TAG:-}
mkdir "$work/packages"
if [[ -n "$previous" ]]; then
    # These are the prior release's actual installers, verified before they enter the containers.
    cp "$BREWMDM_PREVIOUS_DIR"/* "$work/packages/"
fi
case ${2:-all} in
    all) venues=(deb rpm deb-resolute) ;;
    packages) venues=(rpm deb-resolute) ;;
    systemd) venues=(deb) ;;
    *) echo 'Unknown package proof' >&2; exit 2 ;;
esac
for venue in "${venues[@]}"; do
    format=${venue%%-*}
    printf 'Package lifecycle venue: %s\n' "$venue"
    # The assessment requires current signed indexes, even on a repeated local run.
    options=()
    if [[ $venue == deb ]]; then options+=(--no-cache); fi
    docker build "${options[@]}" --iidfile "$work/$venue.iid" - < "$source/ci/Dockerfile.$venue"
    image=$(<"$work/$venue.iid")
    # Each Debian venue covers its own release; a base-image bump must not merge them.
    case "$venue" in
        deb) release=24.04 ;;
        deb-resolute) release=26.04 ;;
        *) release= ;;
    esac
    if [[ -n "$release" ]]; then
        docker run --rm --pull=never --network none --read-only --user 65534:65534 \
            --cap-drop ALL --security-opt no-new-privileges --entrypoint /bin/bash "$image" -euo pipefail -c '
            . /etc/os-release
            if [[ "$ID $VERSION_ID" != "ubuntu $1" ]]; then
                echo "package venue must be Ubuntu $1, image is $PRETTY_NAME" >&2
                exit 1
            fi
            ' venue "$release"
    fi
    package=
    if [[ $venue == deb-resolute && -n ${BREWMDM_RELEASE_TAG:-} ]]; then
        # Exercise the exact Debian archive built on the older distribution.
        cp "$BREWMDM_CI_PACKAGE_OUTPUT"/brewmdm_"${version}"_*.deb "$work/packages/"
    fi
    if [[ -n ${BREWMDM_CI_PACKAGE_OUTPUT:-} ]]; then
        case "$venue:$machine" in
            deb:x86_64) package=brewmdm_${version}_amd64.deb ;;
            rpm:x86_64) package=brewmdm-${version}-1.x86_64.rpm ;;
            rpm:aarch64) package=brewmdm-${version}-1.aarch64.rpm ;;
            deb:aarch64) package=brewmdm_${version}_arm64.deb ;;
        esac
    fi
    (
        if [[ -n "$package" ]]; then
            mkdir -p -- "$BREWMDM_CI_PACKAGE_OUTPUT"
            exec > "$BREWMDM_CI_PACKAGE_OUTPUT/$package"
        fi
        tar -cf - -C "$work" runtime packages -C "$work/input" "${programs[@]}" \
            -C "$source" build.sh brewmdm-launcher brewmdm-tar brewmdm.service brewmdm-formula.service brewmdm-inspect.service brewmdm-agent.service brewmdm-signer.service brewmdm-report.service brewmdm-report.timer brewmdm.conf brewmdm-tmpfiles.conf deb-postinst deb-prerm brewmdm.spec \
            'brewmdm-refresh@.service' 'brewmdm-refresh@.timer' brewmdm-refresh-cache brewmdm-refresh-timer updates.py "${collector[@]}" "${updater_files[@]}" \
            -C "$source/ci" lifecycle.sh brew.fixture local.conf.fixture updates-test.py "${updater_tests[@]}" \
            | docker run --rm -i --pull=never --network none --security-opt no-new-privileges \
                --entrypoint /bin/bash "$image" -euo pipefail -c '
                mkdir /work; cd /work; tar --no-same-owner -xf -
                package=$1; shift
                if [[ -z "$package" ]]; then exec bash lifecycle.sh "$@"; fi
                # Keep lifecycle logs separate from the package bytes on stdout.
                bash lifecycle.sh "$@" >&2
                test -s "packages/$package"
                exec cat -- "packages/$package"
                ' package-ci "$package" "$format" "$machine" "$version" "${previous#v}" "$commit"
    )
done
