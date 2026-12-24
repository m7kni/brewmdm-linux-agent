#!/usr/bin/env bash
# Run only on a disposable hosted x86 runner. No guest shell or port forwarding.
set -euo pipefail
[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted && $(uname -m) == x86_64 ]] || {
    echo 'The lifecycle requires a disposable GitHub-hosted x86_64 runner' >&2
    exit 1
}
[[ -c /dev/kvm && -r /dev/kvm && -w /dev/kvm ]] || { echo 'No read/write access to /dev/kvm' >&2; exit 1; }
case "$GUEST" in
    ubuntu)
        format=deb
        url=https://cloud-images.ubuntu.com/releases/resolute/release-20261212/ubuntu-26.04-server-cloudimg-amd64.img
        digest=3deac6366b7ab3a2f0c60e96292362ec707ea245c8a5d3cbdff02f5afaa6f1c0 ;;
    fedora)
        format=rpm
        url=https://download.fedoraproject.org/pub/fedora/linux/releases/44/Cloud/x86_64/images/Fedora-Cloud-Base-Generic-44-1.7.x86_64.qcow2
        digest=28680fe5b371a5a82ebf43a31926e086a168e59949d03969c5093e7071f90b7f ;;
    *) exit 2 ;;
esac
work=$(mktemp -d "$RUNNER_TEMP/lifecycle.XXXXXXXX")
here=$PWD/Packaging/ci
export COMPOSE_FILE=$here/joined/compose.yaml COMPOSE_PROJECT_NAME=joined-lifecycle COMPOSE_PROGRESS=quiet
export BREWMDM_PROOF_WORK=$work/stack
export BREWMDM_PROOF_SERVER_IMAGE=ghcr.io/m7kni/brewmdm-control-plane:main@sha256:ec1e1a89eae86d073bf8a98868e5bead8484241822678149ebd78488067d01a6
stage=setup
step() {
    stage=$1
    echo "$stage"
}
cleanup() {
    local result=$?
    if [[ -f "$work/stack/compose.env" ]]; then docker compose down -v --timeout 5 || result=1; fi
    if ((result == 124)); then echo "Timed out during $stage" >&2; fi
    if ((result != 0)); then
        local log="$RUNNER_TEMP/lifecycle-journal-$GUEST.log"
        echo "$GUEST failed during $stage (exit $result)" | tee "$log" >&2
        python3 -I "$here/lifecycle.py" --journal "$work/serial" | tee -a "$log" | tail -n 20 >&2
    fi
    rm -r -- "$work"
    exit "$result"
}
trap cleanup EXIT

step 'Build a private test package'
time bash "$here/lifecycle-package.sh" "$work" "$format"
step 'Verify the guest disk'
curl --retry 3 --max-time 300 -fsSL "$url" -o "$work/guest"
echo "$digest  $work/guest" | sha256sum -c -
qemu-img resize -f qcow2 "$work/guest" 14G
cp /usr/share/OVMF/OVMF_VARS_4M.fd "$work/vars"

step 'Start the pinned control plane'
mkdir "$work/stack"
bash "$here/joined/settings.sh" "$work/stack"
export COMPOSE_ENV_FILES=$work/stack/compose.env
docker compose up --detach --quiet-pull
step 'Wait for HTTPS readiness'
curl --show-error --retry 90 --retry-delay 2 --retry-all-errors --silent --fail --cacert "$work/stack/certificate.pem" \
    --resolve mdm.example.test:443:127.0.0.1 https://mdm.example.test/readyz -o /dev/null
step 'Activate the test policy'
python3 -I "$here/lifecycle.py" --browser Policy
step 'Issue a test enrolment token'
python3 -I "$here/lifecycle.py" --browser token > "$work/payload/authorisation"
test -s "$work/payload/authorisation"
step 'Prepare the guest ISO and cloud-init seed'
cp "$work/stack/certificate.pem" "$here/lifecycle-guest.sh" "$work/payload/"
genisoimage -quiet -V PROOF -r -o "$work/proof.iso" "$work/payload"
printf 'instance-id: lifecycle\nlocal-hostname: runner\n' > "$work/meta-data"
cloud-localds "$work/seed" "$here/lifecycle-cloud.yaml" "$work/meta-data"
step "Run $GUEST on KVM"
# Leave time to stop Compose and upload diagnostics before the 45-minute job limit.
remaining=$((38 * 60 - SECONDS))
((remaining > 0)) || { echo 'No time left to boot the guest' >&2; exit 1; }
time timeout --kill-after=10s "${remaining}s" python3 -I "$here/lifecycle.py" "$GUEST" qemu-system-x86_64 \
    -machine q35 -accel kvm -cpu host -smp 2 -m 4096 -display none -monitor none \
    -serial "file:$work/serial" -serial stdio -nic user,model=virtio-net-pci \
    -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
    -drive if=pflash,format=raw,file="$work/vars" \
    -drive if=virtio,format=qcow2,file="$work/guest" \
    -drive if=virtio,format=raw,readonly=on,file="$work/seed" \
    -drive if=virtio,format=raw,readonly=on,file="$work/proof.iso"
