#!/usr/bin/env bash
# Gera um JWT HS256 compatível com os consumidores de minikube/kong/configmap.yaml.
#
# Uso:
#   ./scripts/kong/gen-token.sh
#   ./scripts/kong/gen-token.sh TN-87654321 super-secret-demo
#
# Também aceita JWT_ISSUER, JWT_SECRET, JWT_SUBJECT e JWT_TTL via ambiente.
# O `iss` precisa ser a key de um jwt_secret de consumidor no Kong; aqui ele é
# o org_id. O tenant injetado é o custom_id desse consumidor.
set -euo pipefail

ISSUER="${1:-${JWT_ISSUER:-TN-12345678}}"
SECRET="${2:-${JWT_SECRET:-super-secret-demo}}"
SUBJECT="${JWT_SUBJECT:-demo-client}"
TTL="${JWT_TTL:-3600}"

python3 - "$SECRET" "$ISSUER" "$SUBJECT" "$TTL" <<'PY'
import base64
import hashlib
import hmac
import json
import sys
import time

secret, issuer, subject, ttl = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])


def b64(data: bytes) -> bytes:
    return base64.urlsafe_b64encode(data).rstrip(b"=")


def encode(obj) -> bytes:
    return b64(json.dumps(obj, separators=(",", ":")).encode())


header = encode({"alg": "HS256", "typ": "JWT"})
payload = encode({"iss": issuer, "sub": subject, "exp": int(time.time()) + ttl})
signing_input = header + b"." + payload
signature = b64(hmac.new(secret.encode(), signing_input, hashlib.sha256).digest())
print((signing_input + b"." + signature).decode())
PY
