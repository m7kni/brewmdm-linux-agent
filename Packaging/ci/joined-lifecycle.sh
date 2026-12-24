#!/usr/bin/env bash
# Run only on a disposable hosted x86 runner. No guest shell or port forwarding.
set -euo pipefail
[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted && $(uname -m) == x86_64 ]]
[[ -c /dev/kvm && -r /dev/kvm && -w /dev/kvm ]]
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
cleanup() {
    local result=$?
    if [[ -f "$work/stack/compose.env" ]]; then docker compose down -v || result=1; fi
    rm -r -- "$work"
    exit "$result"
}
trap cleanup EXIT

echo 'Build a private test package'
time bash "$here/lifecycle-package.sh" "$work" "$format"
echo 'Verify the guest disk'
curl --retry 3 --max-time 300 -fsSL "$url" -o "$work/guest"
echo "$digest  $work/guest" | sha256sum -c -
qemu-img resize -f qcow2 "$work/guest" 14G
cp /usr/share/OVMF/OVMF_VARS_4M.fd "$work/vars"

mkdir "$work/stack"
bash "$here/joined/settings.sh" "$work/stack"
export COMPOSE_ENV_FILES=$work/stack/compose.env
docker compose up --detach --quiet-pull
curl --retry 90 --retry-delay 2 --retry-all-errors --silent --fail --cacert "$work/stack/certificate.pem" \
    --resolve mdm.example.test:443:127.0.0.1 https://mdm.example.test/readyz -o /dev/null
echo 'Activate the test policy and issue an enrolment token'
docker compose exec -T browser python3 -I /proof/actions.py Policy 2>"$work/browser.log"
docker compose exec -T browser python3 -I /proof/console.py token > "$work/payload/authorisation" 2>"$work/browser.log"
cp "$work/stack/certificate.pem" "$here/lifecycle-guest.sh" "$work/payload/"
genisoimage -quiet -V PROOF -r -o "$work/proof.iso" "$work/payload"
printf 'instance-id: lifecycle\nlocal-hostname: runner\n' > "$work/meta-data"
cloud-localds "$work/seed" "$here/lifecycle-cloud.yaml" "$work/meta-data"
echo "Start $GUEST on KVM"
time python3 -I "$here/lifecycle.py" "$GUEST" qemu-system-x86_64 \
    -machine q35 -accel kvm -cpu host -smp 2 -m 4096 -display none -monitor none \
    -serial null -serial stdio -nic user,model=virtio-net-pci \
    -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
    -drive if=pflash,format=raw,file="$work/vars" \
    -drive if=virtio,format=qcow2,file="$work/guest" \
    -drive if=virtio,format=raw,readonly=on,file="$work/seed" \
    -drive if=virtio,format=raw,readonly=on,file="$work/proof.iso"
