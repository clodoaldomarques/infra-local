# Postman: collections geradas do OpenAPI

Este diretório substitui as collections JSON versionadas nos repos. Em vez de
manter `.postman_collection.json` à mão (que envelhece), o **`api/openapi.yaml`
de cada serviço continua sendo a fonte de verdade** e as collections são
geradas e publicadas no workspace do Postman.

```
openapi.yaml (repo do serviço)
        │  generate.py
        ▼
dist/                                      (descartável, gitignored)
├── collections/*.postman_collection.json
└── environments/environment.*.postman_environment.json
        │  publish.py --apply [--prune]
        ▼
Workspace "Projetos de API's Rest de Estudos"
```

O `dist/` é a **cópia canônica local**. Com `--prune`, o workspace do Postman
passa a conter exatamente as collections/environments que estão em `dist/` —
nada de coleção velha sobrando.

## Como usar

```bash
cd infra-local/scripts/postman

python3 generate.py                 # gera dist/ a partir dos openapi.yaml
python3 publish.py                  # dry-run: mostra create/update/delete
POSTMAN_API_KEY=PMAK-... python3 publish.py --apply --prune --prune-environments
```

Para não repetir a chave no shell, grave-a em `~/.postman_api_key` (fora do
repositório):

```bash
printf '%s' 'PMAK-...' > ~/.postman_api_key
chmod 600 ~/.postman_api_key
```

Crie a chave em <https://go.postman.co/settings/me/api-keys> (não use o token do
app desktop; ele não funciona na API pública).

## Environments

`generate.py` produz dois environments com as mesmas variáveis, para você só
trocar no seletor do Postman:

- **Lab Minikube** (padrão): Kong no node `192.168.67.2:30080`, com um prefixo
  por serviço (`/auth-api`, `/balances-api`, `/balances-worker`,
  `/ledger-config`, `/ledger-events`). Endpoints de `health` continuam em
  `localhost` (portas diretas via port-forward/`make run`), pois os Services
  são `ClusterIP`.
- **Lab Docker**: cada `docker-compose` expõe o serviço direto no host
  (`auth-api:5003`, `balances-api:5002`, `ledger-config:5000`,
  `ledger-events:5001`, workers `5000/5002`, `codereview-agent:8080`).

Variáveis disponíveis:

| Variável | Uso |
|---|---|
| `token` | Bearer token; preenchido pelo request `POST /v1/auth/token` |
| `tenantId` | Tenant padrão (`TN-12345678`); enviado como `x-tenant` no modo direto |
| `tenantId2` | Segundo tenant do seed (`TN-87654321`) |
| `clientId` / `clientSecret` | Credenciais demo do seed do auth-api |
| `clientId2` / `clientSecret2` | Credenciais do segundo tenant |
| `*ApiBaseUrl` | URL de negócio (Kong no Minikube, direta no Docker) |
| `*ApiDirectUrl` | URL direta do serviço, usada por `health` |
| `balancesWorkerDirectUrl` | URL direta do worker (`localhost:5000`) para o health no Minikube |

Todos os requests autenticados enviam `x-tenant: {{tenantId}}`. Pelo Kong esse
header é removido e reinjetado a partir do JWT; no Docker ele é obrigatório,
então a mesma collection funciona nos dois modos.

## O que é gerado

- Uma collection por serviço (`services.yaml`), com pastas por tag,
  `Authorization: Bearer {{token}}` quando o spec exige, bodies/exemplos e
  responses documentadas.
- Endpoints de `health` usam a URL direta (não passam pelo Kong).
- O request `POST /v1/auth/token` grava `token`/`tenantId` no environment
  automaticamente quando roda.
- `publish.py` casa por **nome** dentro do workspace: atualiza (`PUT`) o que já
  existe e cria (`POST`) o que falta, então pode rodar quantas vezes quiser sem
  duplicar.

## Manutenção recomendada (OpenAPI-first)

1. **Nunca** commitar collection JSON nos repos de serviço.
2. Alterou o contrato? Atualize `api/openapi.yaml` no mesmo PR.
3. Rode `generate.py` + `publish.py --apply --prune` localmente, ou deixe um job
   de CI fazer isso no merge para `main` (a API key fica como secret).

Exemplo de passo de CI (GitHub Actions):

```yaml
- uses: actions/setup-python@v5
  with: { python-version: "3.12" }
- run: pip install pyyaml
- run: python3 scripts/postman/generate.py
  working-directory: infra-local
- run: python3 scripts/postman/publish.py --apply --prune --prune-environments
  working-directory: infra-local/scripts/postman
  env:
    POSTMAN_API_KEY: ${{ secrets.POSTMAN_API_KEY }}
```

### "dist como workspace padrão"

O Postman não tem uma opção de "usar esta pasta como workspace padrão" para o
workspace em nuvem; workspaces são entidades do Postman Cloud. O equivalente
prático é o que este diretório faz: `dist/` é a fonte canônica e
`publish.py --apply --prune` espelha exatamente esse conteúdo no workspace
"Projetos de API's Rest de Estudos".

Se você quiser abrir a pasta como workspace local (Local Files / Native Git),
use **Local Files → Open Folder** no app apontando para `dist/` (ou rode
`postman .` dentro dele, com o Postman CLI instalado). Nesse modo o Postman
reorganiza os arquivos no formato YAML dele; o gerador continua sendo a fonte.

### Alternativas consideradas

- **Postman Git integration / Native Git** (planos pagos ou CLI): o Postman puxa
  os elementos de um repo Git. Resolve "versionado", mas trabalha com o formato
  YAML dele e/ou exige o JSON gerado no repo.
- **Export manual do Postman**: workspace como fonte de verdade. Simples, mas
  não versionado e sem revisão em PR.
- **OpenAPI-first + API** (adotado): uma fonte de verdade por serviço, geração
  determinística e publicação idempotente.
