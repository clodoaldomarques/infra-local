# Kong — gateway de autenticação do lab

Kong DB-less rodando no Minikube como **único ingress HTTP** para os serviços de
aplicação. O serviço não valida token: ele recebe `x-tenant` e `x-cid` já
confiáveis do gateway e ainda assim valida o tenant (defesa em profundidade).

```
cliente --(Authorization: Bearer <jwt>)--> Kong :30080
                                              │  jwt: valida iss/exp
                                              │  correlation-id: gera x-cid
                                              │  request-transformer: remove x-tenant do cliente
                                              │                       injeta x-tenant = custom_id
                                              ▼
                     /balances-api/*    -> balances-app-service:5002
                     /ledger-config/*   -> ledger-config:5000
                     /ledger-events/*   -> ledger-events:5001

cliente --(client_id + client_secret)-----> Kong :30080/auth-api/v1/auth/token
                                              │  sem jwt (emite o primeiro token)
                                              ▼
                     /auth-api/*        -> auth-api:5003
```

Cada rota tem um prefixo de serviço (`/auth-api`, `/balances-api`,
`/ledger-config`, `/ledger-events`). O `strip_path: true` remove só esse prefixo,
então o upstream recebe o path original — por exemplo,
`/ledger-events/v1/ledger/events` chega em `ledger-events:5001/v1/ledger/events`.

## Aplicar

```bash
make kong-config          # aplica ConfigMap + Deployment + Services
make kong-reload          # reaplica a config e reinicia (ConfigMap não é hot-reload)
make kong-logs            # acompanha os logs
```

Endereço:

```bash
minikube ip               # ex.: 192.168.49.2
# proxy:  http://<minikube-ip>:30080
```

O Admin API (`kong-admin:8001`) é `ClusterIP` de propósito, porque não tem
autenticação:

```bash
kubectl port-forward svc/kong-admin 8001:8001
curl -s localhost:8001/status
```

## Tokens

O emissor é o `auth-api` (`POST /v1/auth/token`), que assina HS256 com
`iss = org_id`. Para smoke tests sem subir o `auth-api`, o script abaixo gera um
token compatível com o mesmo segredo cadastrado no consumidor.

```bash
# tenant TN-12345678
TOKEN=$(./scripts/kong/gen-token.sh)

# tenant TN-87654321 (mesmo segredo compartilhado; só o iss muda)
TOKEN2=$(./scripts/kong/gen-token.sh TN-87654321 super-secret-demo)

# via auth-api (quando estiver no cluster); rota pública no Kong, sem JWT
TOKEN=$(curl -s -X POST "http://$(minikube ip):30080/auth-api/v1/auth/token" \
  -H 'Content-Type: application/json' \
  -d '{"client_id":"demo-client","client_secret":"demo-secret"}' | jq -r .access_token)
```

| Consumidor | custom_id (x-tenant) | iss / key | secret |
|---|---|---|---|
| `tenant-demo` | `TN-12345678` | `TN-12345678` | `super-secret-demo` |
| `tenant-demo-2` | `TN-87654321` | `TN-87654321` | `super-secret-demo` |

O segredo HS256 é compartilhado entre os tenants nesta fase. Isso é aceitável
**apenas no lab**: qualquer cliente que conheça o segredo pode forjar um token
para outro tenant. Em produção use um segredo por tenant ou RS256. As
credenciais são de demonstração e estão versionadas; não reutilize fora do lab.

## Testar

```bash
BASE=http://$(minikube ip):30080

# 1) sem token -> 401 do Kong
curl -i -X POST "$BASE/balances-api/v1/balances/accounts" -H 'Content-Type: application/json' -d '{}'

# 2) com token -> chega ao serviço com x-tenant do consumidor
curl -i -X POST "$BASE/balances-api/v1/balances/accounts" \
  -H "Authorization: Bearer $TOKEN" \
  -H 'Content-Type: application/json' \
  -d '{"account_id":"00000000-0000-4000-8000-000000000001","org_id":"TN-12345678","limits":{"max_limit":100,"total_limit":100,"overdraft_limit":10},"balances":{"available":100,"savings":0,"blocked":0}}'

# 3) forjando o tenant -> o Kong remove e reinjeta o do token
curl -i -X POST "$BASE/balances-api/v1/balances/accounts" \
  -H "Authorization: Bearer $TOKEN" \
  -H 'x-tenant: TN-ATACANTE' \
  -H 'Content-Type: application/json' \
  -d '{"account_id":"00000000-0000-4000-8000-000000000001","org_id":"TN-12345678","limits":{"max_limit":100,"total_limit":100,"overdraft_limit":10},"balances":{"available":100,"savings":0,"blocked":0}}'

# 4) token do tenant 2 tentando escrever no tenant 1 -> 403 do serviço
curl -i -X POST "$BASE/balances-api/v1/balances/accounts" \
  -H "Authorization: Bearer $TOKEN2" \
  -H 'Content-Type: application/json' \
  -d '{"account_id":"00000000-0000-4000-8000-000000000001","org_id":"TN-12345678",...}'

# 5) consulta de saldo diário do próprio tenant (read model servido pelo balances-api)
curl -i "$BASE/balances-api/v1/balances/daily?account_id=00000000-0000-4000-8000-000000000001&from=2024-12-01&to=2024-12-05" \
  -H "Authorization: Bearer $TOKEN"

# 6) sem token -> 401 do Kong, sem chegar ao balances-api
curl -i "$BASE/balances-api/v1/balances/daily?account_id=00000000-0000-4000-8000-000000000001&from=2024-12-01&to=2024-12-05"
```

Se os serviços ainda não estiverem no cluster, o Kong responde `503` (upstream
não resolvido). Aplique os manifests de cada projeto (`scripts/k8s/`) antes.

## Limitações e próximos passos

- **Um consumidor por tenant.** O plugin `jwt` do Kong OSS não expõe claims como
  header; o tenant só pode vir do `custom_id` do consumidor. Para muitos tenants
  isso precisa ser provisionado por automação.
- **Um emissor de token existe.** O `auth-api` emite JWT via `POST /v1/auth/token`
  (exposto pelo Kong em `/auth-api/v1/auth/token`), rota pública sem `jwt` para
  o cliente obter o primeiro token. O script local continua útil para smoke
  tests sem subir o `auth-api`.
- **Rotação/RS256.** Para produção, troque HS256 por RS256 com JWKS e um IdP,
  mantendo o mesmo contrato (`x-tenant` + `x-cid` na borda).
- **Admin API** não deve ser exposta fora do cluster.
