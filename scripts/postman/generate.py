#!/usr/bin/env python3
"""Gera collections Postman a partir dos openapi.yaml dos serviços.

Uso:
    python3 generate.py            # gera em ./dist
    python3 generate.py --out DIR

Fonte de verdade: o api/openapi.yaml de cada repo listado em services.yaml.
Nenhum JSON de collection é versionado; o dist/ é descartável.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import uuid
from pathlib import Path
from typing import Any

try:
    import yaml
except ImportError:  # pragma: no cover
    sys.exit("PyYAML é necessário: pip install pyyaml")

HERE = Path(__file__).resolve().parent
MANIFEST = HERE / "services.yaml"
UUID_NAMESPACE = uuid.UUID("6f9619ff-8b86-d011-b42d-00c04fc964ff")
HTTP_METHODS = ("get", "post", "put", "patch", "delete", "head", "options")


# ---------------------------------------------------------------------------
# JSON Schema / OpenAPI helpers
# ---------------------------------------------------------------------------


def resolve_ref(spec: dict[str, Any], node: Any) -> Any:
    """Resolve um $ref local (#/components/...)."""
    seen = 0
    while isinstance(node, dict) and "$ref" in node:
        ref = node["$ref"]
        if not ref.startswith("#/"):
            return node
        target: Any = spec
        for part in ref[2:].split("/"):
            part = part.replace("~1", "/").replace("~0", "~")
            target = target[part]
        node = target
        seen += 1
        if seen > 32:
            return node
    return node


def merge_all_of(spec: dict[str, Any], schema: dict[str, Any]) -> dict[str, Any]:
    if "allOf" not in schema:
        return schema
    merged: dict[str, Any] = {"type": "object", "properties": {}}
    for part in schema["allOf"]:
        part = resolve_ref(spec, part)
        if not isinstance(part, dict):
            continue
        if "properties" in part:
            merged["properties"].update(part["properties"])
        if "required" in part:
            merged.setdefault("required", []).extend(part["required"])
        for key in ("type", "additionalProperties"):
            if key in part and key not in merged:
                merged[key] = part[key]
    for key, value in schema.items():
        if key != "allOf":
            merged[key] = value
    return merged


def schema_example(spec: dict[str, Any], schema: Any, depth: int = 0) -> Any:
    """Extrai/inventa um exemplo a partir de um schema OpenAPI."""
    if depth > 12 or schema is None:
        return None
    schema = resolve_ref(spec, schema)
    if not isinstance(schema, dict):
        return None

    for key in ("example", "default", "const"):
        if key in schema:
            return schema[key]
    if schema.get("enum"):
        return schema["enum"][0]

    schema = merge_all_of(spec, schema)

    for key in ("oneOf", "anyOf"):
        if schema.get(key):
            return schema_example(spec, schema[key][0], depth + 1)
    if "allOf" in schema:
        return schema_example(spec, merge_all_of(spec, schema), depth + 1)

    stype = schema.get("type")
    if stype == "object" or "properties" in schema:
        props = schema.get("properties", {})
        out: dict[str, Any] = {}
        for name, prop in props.items():
            value = schema_example(spec, prop, depth + 1)
            if value is not None:
                out[name] = value
        return out
    if stype == "array":
        item = schema_example(spec, schema.get("items"), depth + 1)
        return [] if item is None else [item]
    if stype == "string":
        fmt = schema.get("format")
        if fmt == "date-time":
            return "2026-11-21T20:00:00Z"
        if fmt == "date":
            return "2026-11-21"
        if fmt == "uuid":
            return "9f1d3c5a-7b2e-4c8a-9d10-123456789abc"
        if fmt == "email":
            return "user@example.com"
        return ""
    if stype == "integer":
        return 0
    if stype == "number":
        return 0
    if stype == "boolean":
        return False
    return None


def media_examples(spec: dict[str, Any], media: dict[str, Any]) -> list[tuple[str | None, Any]]:
    """Extrai todos os exemplos de um media type, preservando o rótulo."""
    if "example" in media:
        return [(None, media["example"])]
    examples = media.get("examples") or {}
    out: list[tuple[str | None, Any]] = []
    for key, example in examples.items():
        if not isinstance(example, dict) or "value" not in example:
            continue
        label = example.get("summary") or key
        out.append((str(label), example["value"]))
    if out:
        return out
    if "schema" in media:
        return [(None, schema_example(spec, media["schema"]))]
    return []


def media_example(spec: dict[str, Any], media: dict[str, Any]) -> Any:
    examples = media_examples(spec, media)
    return examples[0][1] if examples else None


def json_body_example(spec: dict[str, Any], operation: dict[str, Any]) -> Any:
    content = (operation.get("requestBody") or {}).get("content") or {}
    media = content.get("application/json")
    if media is None:
        return None
    return media_example(spec, media)


# ---------------------------------------------------------------------------
# Postman collection building
# ---------------------------------------------------------------------------


def unique(values: list[str]) -> list[str]:
    seen: set[str] = set()
    out: list[str] = []
    for value in values:
        if value and value not in seen:
            seen.add(value)
            out.append(value)
    return out


def operation_parameters(
    spec: dict[str, Any], path_item: dict[str, Any], operation: dict[str, Any]
) -> list[dict[str, Any]]:
    raw = list(path_item.get("parameters") or []) + list(operation.get("parameters") or [])
    resolved = [resolve_ref(spec, param) for param in raw]
    by_key: dict[tuple[str, str], dict[str, Any]] = {}
    for param in resolved:
        if not isinstance(param, dict) or "name" not in param or "in" not in param:
            continue
        by_key[(param["in"], param["name"])] = param
    return list(by_key.values())


def param_value(param: dict[str, Any]) -> Any:
    for key in ("example", "default"):
        if key in param:
            return param[key]
    return schema_example({}, param.get("schema") or {})


def request_url(
    base_var: str, path: str, params: list[dict[str, Any]]
) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    raw_path = path
    variables: list[dict[str, Any]] = []
    for param in params:
        if param.get("in") != "path":
            continue
        name = param["name"]
        value = param_value(param)
        raw_path = raw_path.replace("{" + name + "}", ":" + name)
        variables.append({"key": name, "value": "" if value is None else str(value)})

    query: list[dict[str, Any]] = []
    for param in params:
        if param.get("in") != "query":
            continue
        value = param_value(param)
        query.append({"key": param["name"], "value": "" if value is None else str(value)})

    raw = "{{" + base_var + "}}" + raw_path
    if query:
        raw += "?" + "&".join(f"{q['key']}={q['value']}" for q in query)

    url: dict[str, Any] = {
        "raw": raw,
        "host": ["{{" + base_var + "}}"],
        "path": [segment for segment in raw_path.split("/") if segment],
    }
    if query:
        url["query"] = query
    if variables:
        url["variable"] = variables
    return url, variables


def build_response_examples(
    spec: dict[str, Any],
    operation: dict[str, Any],
    method: str,
    url: dict[str, Any],
    request_headers: list[dict[str, Any]],
    request_body: dict[str, Any] | None,
) -> list[dict[str, Any]]:
    responses: list[dict[str, Any]] = []
    for status, response in (operation.get("responses") or {}).items():
        if not re.fullmatch(r"\d{3}", str(status)):
            continue
        response = resolve_ref(spec, response)
        content = (response or {}).get("content") or {}
        description = (response or {}).get("description", "")
        media = content.get("application/json")
        headers: list[dict[str, Any]] = []
        examples: list[tuple[str | None, Any]] = []
        if media is not None:
            examples = media_examples(spec, media)
            headers.append({"key": "Content-Type", "value": "application/json"})
        elif content.get("text/plain") is not None:
            examples = media_examples(spec, content["text/plain"])
            headers.append({"key": "Content-Type", "value": "text/plain"})

        for label, body in examples:
            if body is None:
                continue
            original: dict[str, Any] = {
                "method": method.upper(),
                "header": request_headers,
                "url": dict(url),
            }
            if request_body is not None:
                original["body"] = request_body
            name = f"{status} — {description[:60]}".strip()
            if label:
                name = f"{status} — {label}"
            responses.append(
                {
                    "name": name,
                    "originalRequest": original,
                    "status": "OK" if str(status).startswith("2") else "Error",
                    "code": int(status),
                    "header": headers,
                    "body": json.dumps(body, indent=2, ensure_ascii=False) if not isinstance(body, str) else body,
                }
            )

    responses.sort(key=lambda item: item["code"])
    return responses


def build_request(
    spec: dict[str, Any],
    service: dict[str, Any],
    path: str,
    method: str,
    path_item: dict[str, Any],
    operation: dict[str, Any],
) -> dict[str, Any]:
    tags = operation.get("tags") or ["default"]
    is_health = "health" in tags
    base_var = service["directUrlVar"] if is_health else service["baseUrlVar"]

    params = operation_parameters(spec, path_item, operation)
    url, _ = request_url(base_var, path, params)

    security = operation.get("security", spec.get("security") or [])
    use_bearer = any("bearerAuth" in requirement for requirement in (security or []))

    headers: list[dict[str, Any]] = [
        {"key": "Accept", "value": "application/json"},
    ]
    if json_body_example(spec, operation) is not None:
        headers.append({"key": "Content-Type", "value": "application/json"})
    if use_bearer:
        # Necessário ao chamar o serviço direto (Docker/sem Kong). O Kong
        # remove este header e reinjeta o valor confiável, então é seguro
        # enviá-lo também pela borda.
        headers.append({"key": "x-tenant", "value": "{{tenantId}}"})

    # x-tenant/x-cid são injetados pelo Kong; não os enviamos por padrão.
    for param in params:
        if param.get("in") != "header":
            continue
        if param["name"].lower() in {"x-tenant", "x-cid"}:
            continue
        value = param_value(param)
        headers.append(
            {"key": param["name"], "value": "" if value is None else str(value)}
        )

    body = None
    example = json_body_example(spec, operation)
    if example is not None:
        body = {
            "mode": "raw",
            "raw": json.dumps(example, indent=2, ensure_ascii=False),
            "options": {"raw": {"language": "json"}},
        }

    request: dict[str, Any] = {
        "method": method.upper(),
        "header": headers,
        "url": url,
    }
    if body is not None:
        request["body"] = body
    if use_bearer:
        request["auth"] = {
            "type": "bearer",
            "bearer": [{"key": "token", "value": "{{token}}", "type": "string"}],
        }

    description_parts = []
    if operation.get("summary"):
        description_parts.append(operation["summary"])
    if operation.get("description"):
        description_parts.append(str(operation["description"]).strip())
    if is_health:
        description_parts.append(
            "Health check: usa a URL direta do serviço (não passa pelo Kong)."
        )
    if use_bearer:
        description_parts.append(
            "Autenticação: Bearer {{token}}. Gere o token na collection Auth API "
            "(POST /v1/auth/token); o environment é atualizado automaticamente."
        )

    item: dict[str, Any] = {
        "name": operation.get("summary") or operation.get("operationId") or f"{method.upper()} {path}",
        "request": request,
        "response": build_response_examples(
            spec, operation, method, url, headers, body
        ),
    }
    if description_parts:
        item["request"]["description"] = "\n\n".join(description_parts)
    if operation.get("operationId") == "createToken":
        item["event"] = [
            {
                "listen": "test",
                "script": {
                    "type": "text/javascript",
                    "exec": [
                        "const body = pm.response.json();",
                        "if (body && body.access_token) {",
                        "    pm.environment.set('token', body.access_token);",
                        "    pm.environment.set('tenantId', body.org_id);",
                        '    console.log("token atualizado para o tenant " + body.org_id);',
                        "}",
                    ],
                },
            }
        ]
    return item


def build_collection(
    spec: dict[str, Any], service: dict[str, Any], values: dict[str, Any]
) -> dict[str, Any]:
    info = spec.get("info") or {}
    name = info.get("title") or service["key"]

    folders: dict[str, list[dict[str, Any]]] = {}
    for path, path_item in (spec.get("paths") or {}).items():
        path_item = resolve_ref(spec, path_item)
        for method, operation in path_item.items():
            if method.lower() not in HTTP_METHODS or not isinstance(operation, dict):
                continue
            operation = resolve_ref(spec, operation)
            tags = operation.get("tags") or ["default"]
            folder = tags[0]
            folders.setdefault(folder, []).append(
                build_request(spec, service, path, method.lower(), path_item, operation)
            )

    items = [
        {"name": folder, "item": requests}
        for folder, requests in folders.items()
        if requests
    ]

    collection_vars = [
        {"key": service["baseUrlVar"], "value": values.get(service["baseUrlVar"], "")},
        {"key": service["directUrlVar"], "value": values.get(service["directUrlVar"], "")},
    ]
    # Remove variável duplicada quando base e direta são a mesma.
    collection_vars = list({v["key"]: v for v in collection_vars}.values())

    collection: dict[str, Any] = {
        "info": {
            "_postman_id": str(uuid.uuid5(UUID_NAMESPACE, "collection:" + service["key"])),
            "name": name,
            "description": (info.get("description") or info.get("summary") or "").strip(),
            "schema": "https://schema.getpostman.com/json/collection/v2.1.0/collection.json",
        },
        "item": items,
        "variable": collection_vars,
    }
    if spec.get("servers"):
        collection["info"]["description"] = (
            collection["info"]["description"]
            + "\n\nServidores documentados: "
            + ", ".join(str(s.get("url")) for s in spec["servers"])
        ).strip()
    return collection


def build_environment(name: str, values: dict[str, Any]) -> dict[str, Any]:
    secret_keys = {"token", "clientSecret", "clientSecret2"}
    return {
        "name": name,
        "values": [
            {
                "key": key,
                "value": str(value),
                "type": "secret" if key in secret_keys else "default",
                "enabled": True,
            }
            for key, value in values.items()
        ],
        "_postman_variable_scope": "environment",
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", default=str(HERE / "dist"), help="diretório de saída")
    args = parser.parse_args()

    manifest = yaml.safe_load(MANIFEST.read_text(encoding="utf-8"))
    shared = manifest.get("shared") or {}
    environments = manifest.get("environments") or []
    if not environments:
        sys.exit("services.yaml não define nenhum environment")
    default_values = {**shared, **environments[0].get("values", {})}

    out_dir = Path(args.out)
    collections_dir = out_dir / "collections"
    environments_dir = out_dir / "environments"
    collections_dir.mkdir(parents=True, exist_ok=True)
    environments_dir.mkdir(parents=True, exist_ok=True)

    for service in manifest["services"]:
        spec_path = (HERE / service["openapi"]).resolve()
        spec = yaml.safe_load(spec_path.read_text(encoding="utf-8"))
        collection = build_collection(spec, service, default_values)
        target = collections_dir / f"{service['key']}.postman_collection.json"
        target.write_text(
            json.dumps(collection, indent=2, ensure_ascii=False) + "\n",
            encoding="utf-8",
        )
        requests = sum(len(folder["item"]) for folder in collection["item"])
        print(f"  {target.relative_to(out_dir)}: {len(collection['item'])} pastas, {requests} requests")

    for env_spec in environments:
        values = {**shared, **env_spec.get("values", {})}
        env = build_environment(env_spec["name"], values)
        target = environments_dir / f"environment.{env_spec['key']}.postman_environment.json"
        target.write_text(
            json.dumps(env, indent=2, ensure_ascii=False) + "\n", encoding="utf-8"
        )
        print(f"  {target.relative_to(out_dir)}: {len(env['values'])} variáveis")

    print(f"\nGerado em {out_dir}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
