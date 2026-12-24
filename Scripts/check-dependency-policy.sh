#!/bin/sh
set -eu

repo_root=$(cd -- "$(dirname -- "$0")/.." && pwd)
manifest="$repo_root/Package.swift"
resolved="$repo_root/Package.resolved"
pinning_doc="$repo_root/docs/dependency-pinning.md"

fail() {
    reason=${1:-dependency policy failed}
    echo "check-dependency-policy: $reason" >&2
    exit 1
}

test "$#" -le 2 || fail 'expected at most an agent-core root and a protocol root'

agent_core_root=${BREWMDM_AGENT_CORE_ROOT:-}
protocol_root=${BREWMDM_PROTOCOL_ROOT:-}
if test "$#" -ge 1; then
    agent_core_root=$1
fi
if test "$#" -eq 2; then
    protocol_root=$2
fi

protocol_revision='6db5c3cda055ebb513e7e8233df8672ff34fd1dc'
agent_core_coordinate='v0.1.43'
agent_core_revision='d64a973ca163494e697c2ee3536a162507b94033'
protocol_url='https://github.com/m7kni/brewmdm-protocol.git'
agent_core_url='https://github.com/m7kni/brewmdm-agent-core.git'

test -f "$manifest" || fail "manifest not found: $manifest"
test -f "$resolved" || fail "resolved file not found: $resolved"
test -f "$pinning_doc" || fail "pinning document not found: $pinning_doc"
# The pinned Swift Jammy image has only its LLDB-provided system Python.
python=${BREWMDM_POLICY_PYTHON:-python3}
command -v "$python" >/dev/null 2>&1 || fail "Python interpreter not found: $python"

count=$(grep -Fxc "let protocolRevision = \"$protocol_revision\"" "$manifest" || true)
test "$count" -eq 1 || fail 'manifest protocolRevision is not the frozen revision'

count=$(grep -Fxc "            url: \"$protocol_url\"," "$manifest" || true)
test "$count" -eq 1 || fail 'manifest protocol URL is not the frozen URL'

count=$(grep -Fxc '            revision: protocolRevision' "$manifest" || true)
test "$count" -eq 1 || fail 'manifest does not retain one direct exact protocol revision pin'

count=$(grep -Fxc "            url: \"$agent_core_url\"," "$manifest" || true)
test "$count" -eq 1 || fail 'manifest agent-core URL is not the frozen URL'

count=$(grep -Fxc "            revision: \"$agent_core_coordinate\"" "$manifest" || true)
test "$count" -eq 1 || fail 'manifest does not select the frozen agent-core release coordinate'

# The protocol and agent-core declare this same range, so there is one copy. The lock fixes its commit.
count=$(grep -Fxc '        .package(url: "https://github.com/apple/swift-crypto.git", "5.4.0"..<"6.0.0"),' "$manifest" || true)
test "$count" -eq 1 || fail 'manifest does not declare the shared swift-crypto range'

count=$(grep -Fc '.package(' "$manifest" || true)
test "$count" -eq 3 || fail "expected exactly three package dependencies, found $count"

if grep -Eq 'path:|branch:|from:|exact:|\.upToNext|\.range' "$manifest"; then
    fail 'manifest contains a path or mutable dependency selector'
fi

if ! "$python" -I - "$resolved" "$protocol_url" "$protocol_revision" \
    "$agent_core_url" "$agent_core_coordinate" "$agent_core_revision" <<'PY'
import json
import sys

path, protocol_url, protocol_revision, core_url, core_coordinate, core_revision = sys.argv[1:]
try:
    with open(path, encoding="utf-8") as handle:
        document = json.load(handle)
except (OSError, UnicodeError, json.JSONDecodeError) as error:
    raise SystemExit(f"invalid Package.resolved: {error}")

pins = document.get("pins")
if not isinstance(pins, list):
    raise SystemExit("Package.resolved pins must be a list")


def one(identity):
    matches = [pin for pin in pins if pin.get("identity") == identity]
    if len(matches) != 1:
        raise SystemExit(f"expected exactly one {identity} pin, found {len(matches)}")
    return matches[0]


core = one("brewmdm-agent-core")
if core.get("kind") != "remoteSourceControl":
    raise SystemExit("agent-core pin is not remoteSourceControl")
if core.get("location") != core_url:
    raise SystemExit("agent-core pin has the wrong location")
if core.get("state") != {"branch": core_coordinate, "revision": core_revision}:
    raise SystemExit("agent-core pin is not the frozen release coordinate and commit")

crypto = one("swift-crypto")
if crypto.get("location") != "https://github.com/apple/swift-crypto.git":
    raise SystemExit("swift-crypto pin has the wrong location")
if set(crypto.get("state", {})) != {"revision", "version"}:
    raise SystemExit("swift-crypto pin is not a release and its commit")

protocol = one("brewmdm-protocol")
if protocol.get("kind") != "remoteSourceControl":
    raise SystemExit("protocol pin is not remoteSourceControl")
if protocol.get("location") != protocol_url:
    raise SystemExit("protocol pin has the wrong location")
if protocol.get("state") != {"revision": protocol_revision}:
    raise SystemExit("protocol pin is not the frozen exact revision")
PY
then
    fail 'Package.resolved does not contain the frozen immutable pins'
fi

for required_text in \
    'brewmdm-protocol -> brewmdm-agent-core -> both agent products' \
    "$agent_core_coordinate" \
    "$agent_core_revision" \
    "$protocol_revision" \
    'direct protocol pin' \
    'Repin ownership and order'; do
    grep -F "$required_text" "$pinning_doc" >/dev/null ||
        fail "pinning document is missing: $required_text"
done

if test -n "$agent_core_root"; then
    test -d "$agent_core_root" || fail "agent-core root not found: $agent_core_root"
    test "$(git -C "$agent_core_root" rev-parse HEAD)" = "$agent_core_revision" ||
        fail 'agent-core checkout HEAD does not match Package.resolved'
    test "$(git --no-replace-objects -C "$agent_core_root" rev-parse "$agent_core_coordinate^{commit}")" = "$agent_core_revision" ||
        fail 'agent-core release coordinate does not resolve to Package.resolved'
    core_manifest="$agent_core_root/Package.swift"
    test -f "$core_manifest" || fail "agent-core manifest not found: $core_manifest"
    committed_manifest=$(git --no-replace-objects -C "$agent_core_root" show "$agent_core_revision:Package.swift") ||
        fail 'agent-core manifest not found in the immutable commit'
    count=$(printf '%s\n' "$committed_manifest" | grep -Fxc "let protocolRevision = \"$protocol_revision\"" || true)
    test "$count" -eq 1 || fail 'agent-core does not embed the frozen protocol revision'
    count=$(grep -Fxc "let protocolRevision = \"$protocol_revision\"" "$core_manifest" || true)
    test "$count" -eq 1 || fail 'agent-core checkout does not embed the frozen protocol revision'
fi

if test -n "$protocol_root"; then
    test -d "$protocol_root" || fail "protocol root not found: $protocol_root"
    test "$(git -C "$protocol_root" rev-parse HEAD)" = "$protocol_revision" ||
        fail 'protocol checkout HEAD does not match Package.resolved'
fi

echo 'immutable Linux dependency policy passed'
