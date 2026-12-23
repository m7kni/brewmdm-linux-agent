#!/usr/bin/env python3
"""An OpenID Connect provider that signs one person in without a question, for joined-proof.sh.

    provider.py KEY
"""

import base64
import hashlib
import http.server
import json
import secrets
import subprocess
import sys
import time
import urllib.parse

ISSUER = "https://id.example.test"
CLIENT = "joined-proof"
codes = {}


def encoded(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def openssl(*arguments, data=b""):
    return subprocess.run(["openssl", *arguments], input=data, capture_output=True, check=True).stdout


modulus = bytes.fromhex(openssl("rsa", "-in", sys.argv[1], "-noout", "-modulus").decode().strip().partition("=")[2])
KEYS = {"keys": [{"kty": "RSA", "use": "sig", "alg": "RS256", "kid": "1", "n": encoded(modulus), "e": "AQAB"}]}
DISCOVERY = {
    "issuer": ISSUER,
    "authorization_endpoint": f"{ISSUER}/authorize",
    "token_endpoint": f"{ISSUER}/token",
    "jwks_uri": f"{ISSUER}/keys",
    "response_types_supported": ["code"],
    "subject_types_supported": ["public"],
    "id_token_signing_alg_values_supported": ["RS256"],
    "code_challenge_methods_supported": ["S256"],
    "token_endpoint_auth_methods_supported": ["client_secret_basic"],
}


def id_token(nonce):
    # A second early, so that a clock that rounds differently does not see a token from the future.
    now = int(time.time()) - 1
    claims = {"iss": ISSUER, "aud": CLIENT, "sub": "owner", "nonce": nonce, "iat": now, "auth_time": now, "exp": now + 300}
    claims |= {"email": "owner@example.test", "email_verified": True, "name": "Proof Owner"}
    signed = ".".join(encoded(json.dumps(part).encode()) for part in ({"alg": "RS256", "kid": "1"}, claims))
    return signed + "." + encoded(openssl("dgst", "-sha256", "-sign", sys.argv[1], data=signed.encode()))


class Handler(http.server.BaseHTTPRequestHandler):
    def reply(self, status, value=None, headers=()):
        body = b"" if value is None else json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        for name, text in headers:
            self.send_header(name, text)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        path, _, query = self.path.partition("?")
        if path == "/.well-known/openid-configuration":
            self.reply(200, DISCOVERY)
        elif path == "/keys":
            self.reply(200, KEYS)
        elif path == "/authorize":
            asked = dict(urllib.parse.parse_qsl(query))
            code = secrets.token_urlsafe(32)
            codes[code] = asked
            answer = urllib.parse.urlencode({"code": code, "state": asked["state"]})
            self.reply(302, headers=[("Location", f"{asked['redirect_uri']}?{answer}")])
        else:
            self.reply(404)

    def do_POST(self):
        form = dict(urllib.parse.parse_qsl(self.rfile.read(int(self.headers["Content-Length"])).decode()))
        asked = codes.pop(form.get("code"), None)
        verifier = encoded(hashlib.sha256(form.get("code_verifier", "").encode()).digest())
        if self.path != "/token" or asked is None or asked["code_challenge"] != verifier:
            self.reply(400, {"error": "invalid_grant"})
            return
        token = {"access_token": secrets.token_urlsafe(32), "token_type": "Bearer", "expires_in": 300}
        self.reply(200, token | {"id_token": id_token(asked["nonce"])}, [("Cache-Control", "no-store")])


http.server.ThreadingHTTPServer(("0.0.0.0", 8000), Handler).serve_forever()
