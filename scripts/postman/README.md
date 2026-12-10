# Postman: collections geradas do OpenAPI

Este diretório substitui as collections JSON versionadas nos repos. Em vez de
manter `.postman_collection.json` à mão (que envelhece), o **`api/openapi.yaml`
de cada serviço continua sendo a fonte de verdade** e as collections são
geradas e publicadas no workspace do Postman.

```
openapi.yaml (repo do serviço)
        │  generate.py
        ▼
dist/*.postman_collection.json + environment.json   (descartável, gitignored)
        │  publish.py --apply (Postman API)
        ▼
Workspace "Projetos de API's Rest de Estudos"
```

## Como usar

```bash
cd infra-local/scripts/postman

python3 generate.py                 # gera dist/ a partir dos openapi.yaml
python3 publish.py                  # dry-run: mostra create/update
POSTMAN_API_KEY=PMAK-... python3 publish.py --apply
```

Para não repetir a chave no shell, grave-a em `~/.postman_api_key` (fora do
repositório):

```bash
printf '%s' 'PMAK-...' > ~/.postman_api_key
chmod 600 ~/.postman_api_key
```

Crie a chave em <https://go.postman.co/settings/me/api-keys> (não use o token do
app desktop; ele não funciona na API pública).

## O que é gerado

- Uma collection por serviço (`services.yaml`), com pastas por tag,
  `Authorization: Bearer {{token}}` quando o spec exige, bodies/exemplos e
  responses documentadas.
- Um environment `Lab Minikube` com hosts (Kong em `:30080` e portas diretas),
  `token`, `tenantId` e credenciais demo do seed do auth-api.
- Endpoints de `health` usam a URL direta (não passam pelo Kong).
- O request `POST /v1/auth/token` grava `token`/`tenantId` no environment
  automaticamente quando roda.

`publish.py` casa por **nome** dentro do workspace: atualiza (`PUT`) o que já
existe e cria (`POST`) o que falta, então pode rodar quantas vezes quiser sem
duplicar.

## Manutenção recomendada (OpenAPI-first)

1. **Nunca** commitar collection JSON nos repos de serviço.
2. Alterou o contrato? Atualize `api/openapi.yaml` no mesmo PR.
3. Rode `generate.py` + `publish.py --apply` localmente, ou deixe um job de CI
   fazer isso no merge para `main` (a API key fica como secret).

Exemplo de passo de CI (GitHub Actions):

```yaml
- uses: actions/setup-python@v5
  with: { python-version: "3.12" }
- run: pip install pyyaml
- run: python3 scripts/postman/generate.py
  working-directory: infra-local
- run: python3 scripts/postman/publish.py --apply
  working-directory: infra-local/scripts/postman
  env:
    POSTMAN_API_KEY: ${{ secrets.POSTMAN_API_KEY }}
```

Como o job lê os specs de todos os repos, ele precisa de um checkout do
workspace inteiro (ou de um job central que faça checkout de cada repo). Se
preferir isolamento por serviço, mova `generate.py`/`publish.py` para um repo
de tooling e injete o spec como input.

### Alternativas consideradas

- **Postman Git integration** (planos pagos): o Postman puxa a collection de um
  repo Git. Resolve "versionado", mas ainda exige o JSON gerado no repo e não
  parte do OpenAPI — mantém o problema de sincronização.
- **Export manual do Postman**: workspace como fonte de verdade. Simples, mas
  não versionado e sem revisão em PR.
- **OpenAPI-first + API** (adotado): uma fonte de verdade por serviço, geração
  determinística e publicação idempotente.
