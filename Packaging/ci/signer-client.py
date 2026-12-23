#!/usr/bin/env python3
"""Stand in for the daemon in signer-proof.sh, and ask for more than the daemon does.

    signer-client.py sign VECTORS   get the key and a signature for every published purpose
    signer-client.py outlive        get the key, then ask the signer that replaces this one
    signer-client.py refused        ask for the key and expect no answer
"""

import hashlib
import json
import os
import pathlib
import socket
import subprocess
import sys
import tempfile
import time

SOCKET = "/run/brewmdm-identity/signer.sock"
FINGERPRINT_FRAME = {"device-enrollment-binding-v5": 7, "version-lock-application-receipt-v1": 5}
# The fixed start of a P-256 public key in DER, before its 65-byte point.
KEY_PREFIX = bytes.fromhex("3059301306072a8648ce3d020106082a8648ce3d030107034200")


def ask(message):
    """Return the payload, b"" for a refusal, or None when the signer gives no answer."""
    with socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET) as connection:
        connection.settimeout(10)
        connection.connect(SOCKET)
        try:
            connection.send(message)
            reply = connection.recv(256)
        except (BrokenPipeError, ConnectionResetError):
            return None
    if not reply:
        return None
    if reply == b"\x01\x01":
        return b""
    if reply[:2] != b"\x01\x00":
        sys.exit("unknown answer")
    return reply[2:]


def public_key():
    point = ask(b"\x01\x01")
    if point is not None and (len(point) != 65 or point[0] != 4):
        sys.exit("the public key is malformed")
    return point


def own(vector, point):
    """Put this key's fingerprint in the frame that names the signing key."""
    data = bytearray.fromhex(vector["signedBytesHex"])
    frame = FINGERPRINT_FRAME.get(vector["purpose"])
    if frame is not None:
        offset = 0
        for _ in range(frame):
            offset += 2 + int.from_bytes(data[offset : offset + 2], "big")
        data[offset + 2 : offset + 34] = hashlib.sha256(point).digest()
    return bytes(data)


def integer(value):
    value = value.lstrip(b"\0")
    if value[0] & 0x80:
        value = b"\0" + value
    return bytes([2, len(value)]) + value


def verify(point, signature, data):
    body = integer(signature[:32]) + integer(signature[32:])
    with tempfile.TemporaryDirectory() as directory:
        root = pathlib.Path(directory)
        (root / "key").write_bytes(KEY_PREFIX + point)
        (root / "signature").write_bytes(bytes([0x30, len(body)]) + body)
        (root / "data").write_bytes(data)
        command = ["openssl", "dgst", "-sha256", "-verify", root / "key", "-keyform", "DER"]
        subprocess.run([*command, "-signature", root / "signature", root / "data"], check=True, stdout=subprocess.DEVNULL)


def request(purpose, data):
    name = purpose.encode()
    return bytes([1, 2, len(name)]) + name + data


def sign(vectors):
    published = json.loads(pathlib.Path(vectors).read_text())
    point = public_key()
    if point is None:
        sys.exit("the signer did not answer the daemon")
    for vector in published["valid"]:
        data = own(vector, point)
        signature = ask(request(vector["purpose"], data))
        if not signature or len(signature) != 64:
            sys.exit(f"no signature for {vector['purpose']}")
        verify(point, signature, data)
    refused = [v for v in published["refused"] if v["name"] != "invalid public key"]
    first = bytes.fromhex(published["valid"][0]["signedBytesHex"])
    requests = [request(v["purpose"], bytes.fromhex(v["signedBytesHex"])) for v in refused]
    requests += [request(purpose, first) for purpose in published["unlisted"]]
    if not requests or any(ask(message) != b"" for message in requests):
        sys.exit("the signer signed bytes that it must refuse")
    print(f"signed {len(published['valid'])} purposes, refused {len(requests)} requests")
    print(f"key={hashlib.sha256(point).hexdigest()}")


def outlive():
    if public_key() is None:
        sys.exit("the signer did not answer the daemon")
    before = os.stat(SOCKET).st_ino, os.stat(SOCKET).st_ctime_ns
    print("paired", flush=True)
    for _ in range(300):
        time.sleep(0.1)
        try:
            now = os.stat(SOCKET).st_ino, os.stat(SOCKET).st_ctime_ns
        except (FileNotFoundError, PermissionError):
            # systemd is making the socket's directory again and has not yet opened it to this group.
            continue
        if now != before:
            time.sleep(1)
            refused()
            return
    sys.exit("the signer was not replaced")


def refused():
    if public_key() is not None:
        sys.exit("the signer answered a caller that it must refuse")
    print("refused")


if __name__ == "__main__":
    {"sign": sign, "outlive": outlive, "refused": refused}[sys.argv[1]](*sys.argv[2:])
