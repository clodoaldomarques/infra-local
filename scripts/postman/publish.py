#!/usr/bin/env python3
"""Publica as collections geradas no workspace do Postman.

Pré-requisitos:
    POSTMAN_API_KEY=PMAK-...   (ou --key-file, ou ~/.postman_api_key)

Uso:
    python3 publish.py                 # dry-run: mostra o que faria
    python3 publish.py --apply         # cria/atualiza collections e environment

O match é por nome dentro do workspace: se já existir uma collection com o
mesmo nome, ela é atualizada (PUT); senão é criada (POST). Assim o script é
idempotente e não duplica collections a cada execução.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any

try:
    import yaml
except ImportError:  # pragma: no cover
    sys.exit("PyYAML é necessário: pip install pyyaml")

HERE = Path(__file__).resolve().parent
MANIFEST = HERE / "services.yaml"
API = "https://api.getpostman.com"


def load_key(args: argparse.Namespace) -> str:
    if args.key_file:
        return Path(args.key_file).expanduser().read_text(encoding="utf-8").strip()
    for candidate in (Path.home() / ".postman_api_key", Path("/tmp/opencode/postman_api_key")):
        if candidate.is_file():
            return candidate.read_text(encoding="utf-8").strip()
    key = os.environ.get("POSTMAN_API_KEY", "").strip()
    if key:
        return key
    sys.exit(
        "API key não encontrada. Defina POSTMAN_API_KEY, use --key-file ou "
        "grave a chave em ~/.postman_api_key."
    )


def call(method: str, path: str, key: str, payload: dict[str, Any] | None = None) -> Any:
    body = None if payload is None else json.dumps(payload).encode("utf-8")
    request = urllib.request.Request(
        API + path,
        data=body,
        method=method,
        headers={
            "X-Api-Key": key,
            "Content-Type": "application/json",
            "Accept": "application/json",
        },
    )
    for attempt in range(4):
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                raw = response.read().decode("utf-8")
                return json.loads(raw) if raw else {}
        except urllib.error.HTTPError as error:
            detail = error.read().decode("utf-8", "replace")
            if error.code == 429 and attempt < 3:
                time.sleep(float(error.headers.get("Retry-After", "2")))
                continue
            raise SystemExit(f"{method} {path} -> {error.code}\n{detail}") from error
    raise SystemExit(f"{method} {path} falhou após retries")


def index_by_name(payload: dict[str, Any], key: str) -> dict[str, dict[str, Any]]:
    return {item["name"]: item for item in payload.get(key, []) if "name" in item}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--apply", action="store_true", help="publica de verdade")
    parser.add_argument("--key-file", help="arquivo com a API key")
    parser.add_argument("--dist", default=str(HERE / "dist"), help="diretório gerado")
    args = parser.parse_args()

    manifest = yaml.safe_load(MANIFEST.read_text(encoding="utf-8"))
    workspace_id = manifest["workspace"]["id"]
    dist = Path(args.dist)

    collections = sorted(dist.glob("*.postman_collection.json"))
    environment = dist / "environment.postman_environment.json"
    if not collections:
        sys.exit(f"Nada em {dist}. Rode generate.py primeiro.")

    key = load_key(args)
    remote_collections = index_by_name(
        call("GET", f"/collections?workspace={workspace_id}", key), "collections"
    )
    remote_environments = index_by_name(
        call("GET", f"/environments?workspace={workspace_id}", key), "environments"
    )

    print(f"Workspace: {manifest['workspace']['name']} ({workspace_id})")
    print(f"API key: {key[:8]}…{key[-4:]}")

    actions: list[tuple[str, str, str, dict[str, Any]]] = []
    for path in collections:
        data = json.loads(path.read_text(encoding="utf-8"))
        name = data["info"]["name"]
        if name in remote_collections:
            actions.append(("PUT", f"/collections/{remote_collections[name]['uid']}", name, {"collection": data}))
        else:
            actions.append(
                ("POST", f"/collections?workspace={workspace_id}", name, {"collection": data})
            )

    if environment.is_file():
        data = json.loads(environment.read_text(encoding="utf-8"))
        name = data["name"]
        if name in remote_environments:
            actions.append(
                ("PUT", f"/environments/{remote_environments[name]['uid']}", name, {"environment": data})
            )
        else:
            actions.append(
                ("POST", f"/environments?workspace={workspace_id}", name, {"environment": data})
            )

    for method, path, name, _ in actions:
        print(f"  {'update' if method == 'PUT' else 'create':6} {name}")

    if not args.apply:
        print("\nDry-run. Rode com --apply para publicar.")
        return 0

    for method, path, name, payload in actions:
        result = call(method, path, key, payload)
        uid = (result.get("collection") or result.get("environment") or {}).get("uid", "")
        print(f"  ok  {name} {uid}")
    print("\nPublicado.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
