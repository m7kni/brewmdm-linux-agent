#!/usr/bin/env python3
"""Answer one enrolment as the control plane does, for enrol-proof.sh.

    enrol-server.py CERTIFICATE KEY LOG

The token decides the answer. Each request adds one JSON line to LOG, without the token.
"""

import base64
import hashlib
import http.server
import json
import pathlib
import ssl
import sys
import time

CLAIMS = "/agent/v1/enrollment/claims"
CHALLENGES = "/agent/v1/enrollment/challenges"
COMPLETE = "/agent/v1/enrollment/complete"
ROW = {
    "platform": "linux",
    "deviceIdentityCustody": "root-key-file-root-signer/v1",
    "homebrewPrefix": "/home/linuxbrew/.linuxbrew",
}


def encoded(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def identifier(number):
    return f"123e4567-e89b-42d3-a456-42661417400{number}"


def token(byte):
    return encoded(bytes([byte]) * 32)


GOOD, REDIRECTED, OVERSIZE, SILENT = token(1), token(2), token(3), token(4)
SECRET = encoded(bytes(range(32)))
completed = []


def created(claim):
    names = {"claimId": 2, "authorizationUseId": 1, "challengeId": 3, "deviceId": 4, "keyId": 5}
    coordinates = {name: identifier(number) for name, number in names.items()}
    members = ("endpointUpdateVariant", "proposedDeviceName", "publicKey", "platform", "deviceIdentityCustody")
    projection = coordinates | {name: claim[name] for name in members}
    text = json.dumps(projection, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()
    now = int(time.time())
    return coordinates | {
        "messageType": "preauthorized-claim-created",
        "protocolVersion": 2,
        "instanceId": identifier(0),
        "claimSecret": SECRET,
        "expiresAt": now + 600,
        "proofKind": "enrollment-key-possession",
        "challenge": encoded(bytes([9]) * 32),
        "method": "POST",
        "registeredRoute": COMPLETE,
        "issuedAt": now,
        "challengeExpiresAt": now + 300,
        "bodyDigest": encoded(hashlib.sha256(b"brewmdm.pre-authorisation-proof-projection.v1\0" + text).digest()),
    }


def challenge(body):
    now = int(time.time())
    return ROW | {
        "messageType": "enrollment-commitment-challenge",
        "protocolVersion": 2,
        "instanceId": identifier(0),
        "proofKind": "enrollment-commitment",
        "challenge": encoded(bytes([8]) * 32),
        "challengeId": identifier(6),
        "deviceId": identifier(4),
        "keyId": identifier(5),
        "deviceAuthorityVersion": 1,
        "expectedPolicyKeyEpoch": 1,
        "method": "POST",
        "registeredRoute": COMPLETE,
        "issuedAt": now,
        "expiresAt": now + 300,
        "bodyDigest": encoded(hashlib.sha256(body).digest()),
    }


def receipt():
    now = int(time.time())
    return ROW | {
        "protocolVersion": 2,
        "instanceId": identifier(0),
        "claimId": identifier(2),
        "deviceId": identifier(4),
        "keyId": identifier(5),
        "sessionId": identifier(7),
        "deviceName": "Build host",
        "placement": None,
        "deviceAuthorityVersion": 1,
        "expectedPolicyKeyEpoch": 1,
        "enrolledAt": now,
        "sessionIdleExpiresAt": now + 300,
        "sessionAbsoluteExpiresAt": now + 900,
    }


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def note(self, **fields):
        with pathlib.Path(sys.argv[3]).open("a") as log:
            log.write(json.dumps({"path": self.path} | fields) + "\n")

    def reply(self, status, value=None, headers=(), padding=0):
        body = b"" if value is None else json.dumps(value).encode() + b" " * padding
        self.send_response(status)
        for name, text in headers:
            self.send_header(name, text)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.note(step="unexpected")
        self.reply(404)

    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        if self.path == CLAIMS:
            self.claim(json.loads(body))
            return
        allowed = (
            self.headers["BrewMDM-Claim-Id"] == identifier(2) and self.headers["Authorization"] == f"BrewMDM-Claim {SECRET}"
        )
        if not allowed or self.path not in (CHALLENGES, COMPLETE):
            self.note(step="unexpected")
            self.reply(401)
        elif self.path == CHALLENGES:
            self.note(step="challenge")
            self.reply(200, challenge(body))
        elif self.headers["Idempotency-Key"] is None:
            self.note(step="proof")
            self.reply(204)
        else:
            self.complete((self.headers["Idempotency-Key"], body))

    def claim(self, claim):
        self.note(step="claim", version=claim["protocolVersion"], platform=claim.get("platform"))
        kind = claim["preAuthorization"]
        if kind == GOOD:
            self.reply(201, created(claim))
        elif kind == REDIRECTED:
            self.reply(307, headers=[("Location", "/elsewhere")])
        elif kind == OVERSIZE:
            self.reply(201, created(claim), padding=1 << 16)
        elif kind == SILENT:
            time.sleep(20)
        else:
            refusal = {"messageType": "preauthorized-claim-refused", "protocolVersion": 2, "reason": "authorization-refused"}
            self.reply(403, refusal)

    def complete(self, request):
        """Record the first completion and lose its answer. Answer only an exact repeat."""
        if not completed:
            completed.append(request)
            self.note(step="completion-lost")
            self.close_connection = True
            return
        if completed != [request]:
            self.note(step="unexpected")
            self.reply(401)
            return
        self.note(step="completion-repeated")
        self.reply(200, {"credentialState": "not-reissued", "receipt": receipt()})


context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(sys.argv[1], sys.argv[2])
server = http.server.ThreadingHTTPServer(("127.0.0.1", 443), Handler)
server.socket = context.wrap_socket(server.socket, server_side=True)
server.serve_forever()
