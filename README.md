# Infra Local

> Reusable local cloud-native infrastructure for development and testing with Minikube, Kubernetes, AWS-compatible services and observability tools.

## Overview

Infra Local is a reusable local development environment that centralizes the shared infrastructure used by backend services and distributed applications.

It runs on Minikube and brings together databases, AWS-compatible services, caching, API mocking, a Kong API gateway, observability, load testing and a local model runtime. The goal is to avoid duplicating infrastructure configuration across individual application repositories and to provide a consistent environment for developing and testing distributed systems.

Everything is plain YAML under `minikube/<component>/`, in the `default` namespace. There is no Helm, Kustomize or Docker Compose setup.

## What is available

| Component | Purpose | Applied by `make apply` |
|---|---|---|
| Minikube | Local Kubernetes cluster | cluster itself |
| LocalStack | AWS-compatible services (SQS, SNS, DynamoDB, S3) | yes |
| Kong | DB-less API gateway: JWT validation, rate limiting, `x-cid` and trusted `x-tenant` injection | yes |
| MySQL 8.0 | Relational database (`balances`, `ledger`) | yes |
| Redis | In-memory store / cache | yes |
| MockServer | HTTP service mocking | yes |
| StackPort | Local AWS stack access | yes |
| OpenTelemetry Collector | OTLP receivers, MySQL scraper, telemetry routing | yes |
| Prometheus | Metrics collection | yes |
| Zipkin | Trace storage/UI (current traces backend) | yes |
| Loki | Log storage | yes |
| Grafana | Dashboards and datasources | yes |
| Ollama | Local LLM runtime | no — manual |
| k6 | Load testing | no — on demand |
| Tempo | Distributed tracing backend | no — manifests only |

## Architecture

```text
                         ┌───────────────────────────────┐
                         │            Minikube           │
                         │          (default ns)         │
                         └───────────────┬───────────────┘
          ┌──────────────────────────────┼──────────────────────────────┐
          ▼                              ▼                              ▼
 ┌──────────────────┐          ┌──────────────────┐          ┌──────────────────┐
 │ Stateful (PVCs)  │          │ AWS emulation    │          │ Tooling          │
 │ MySQL, LocalStack│          │ LocalStack       │          │ Redis, MockServer│
 │ Prometheus, Loki │          │ StackPort        │          │ Kong, Ollama*, k6*│
 │ Grafana          │          └──────────────────┘          └────────┬─────────┘
 └──────────────────┘                                                 │ OTLP
                                                                      ▼
                                                        ┌──────────────────────────┐
                                                        │       Observability      │
                                                        │  OTel ──▶ Zipkin         │
                                                        │       └─▶ Prometheus     │
                                                        │  Grafana                │
                                                        │  Loki (no pipeline)*     │
                                                        │  Tempo (not deployed)*   │
                                                        └──────────────────────────┘

 * not part of `make apply`
```

### Telemetry flow

```text
 applications ──OTLP gRPC :4317 / HTTP :4318──▶ OTel Collector
 MySQL (mysql:3306, root) ──MySQL scraper──────▶      │
                                                     ├─ traces ──▶ Zipkin :9411 (+ debug)
                                                     └─ metrics ─▶ Prometheus exporter :8889 (+ debug)
                                                                          │
                                              Prometheus ──scrape──────────┘
                                              (also scrapes itself)
                                                     │
                                                  Grafana
```

The collector uses `memory_limiter` + `batch` processors, exports traces to `http://zipkin:9411/api/v2/spans` and exposes Prometheus-format metrics on `0.0.0.0:8889`. Prometheus scrapes `otel:8889` and `prometheus:9090` every 15s. There is **no** Loki or Tempo exporter configured in the collector.

## Kubernetes resources

All manifests live under `minikube/`:

```text
minikube/
├── grafana/        # Deployment, Service, PVC, datasource/dashboard ConfigMaps
├── k6/             # ConfigMaps, Deployment and Job (on demand)
├── kong/           # DB-less Kong Deployment, ConfigMap (consumers/routes/plugins), proxy/admin Services
├── localstack/     # Deployment, Service, PVC, credentials, init script
├── loki/           # Deployment, Service, PVC, ConfigMap
├── mockserver/     # Deployment, Service, expectations ConfigMap
├── mysql/          # Deployment, Service, PVC, credentials, init SQL
├── ollama/         # Deployment, Service, PVC, setup Job, Modelfile ConfigMap
├── otel/           # Deployment, Service, collector ConfigMap
├── prometheus/     # Deployment, Service, PVC, scrape ConfigMap
├── redis/          # Deployment, Service
├── stackport/      # Deployment, Service
├── tempo/          # Deployment, Service, PVC, ConfigMap (not applied by the Makefile)
└── zipkin/         # Deployment, Service
```

## Components

### LocalStack

LocalStack 3.7 emulates `sqs,sns,dynamodb,s3` in `us-east-1` and is reachable at `localstack:4566` (NodePort `30002`). Elasticsearch is not in `SERVICES`, so port `4571` is not exposed.

The ready-script in `minikube/localstack/configmap.yaml` only creates the S3 bucket `_extension`. The lab resources are owned by this repo and provisioned by `make provision` (also part of `make up`), which runs `scripts/localstack/provision.sh` inside the LocalStack pod with `awslocal`:

| Type | Resources |
|---|---|
| DynamoDB | `ConfigTable` (+ `GSI-Index`, itens `ledger-101` e `ledger-201..203` para `Amounts.available`/`savings`/`blocked`), `AuthTenants` |
| SNS | `balances-sns-topic`, `config-sns-topic`, `events-sns-topic` |
| SQS | `balances-sqs-queue`, `script-sqs-queue`, `balance-sqs-queue`, `balance-sqs-dlq-queue` (redrive 10) |
| Subscriptions | `balances-sns-topic` → `balances-sqs-queue` e `balance-sqs-queue` (envelope SNS, filtro `process_entry` no corpo), `config-sns-topic` → `script-sqs-queue` |

The script is idempotent (`describe-table`/`create-queue`/`list-subscriptions` guards), so running it repeatedly neither fails nor duplicates resources. LocalStack community does not persist DynamoDB/SQS/SNS state across restarts, which is why `make up` re-provisions every time. `make verify-resources` checks that everything exists and exits non-zero otherwise.

### Kong (DB-less gateway)

`minikube/kong/` deploys Kong 3.7 in DB-less mode as the single HTTP ingress for application services. It is applied by `make apply` and listens on `kong-proxy:8000` (NodePort `30080`); the Admin API at `kong-admin:8001` is `ClusterIP` on purpose and should be reached via `kubectl port-forward`.

The declarative `kong-config` ConfigMap configures:

| Route prefix | Upstream | Auth |
|---|---|---|
| `/auth-api` | `auth-api:5003` | JWT plugin disabled so clients can obtain the first token (`POST /auth-api/v1/auth/token`) |
| `/balances-api` | `balances-app-service:5002` | JWT + `request-transformer` |
| `/ledger-config` | `ledger-config:5000` | JWT + `request-transformer` |
| `/ledger-events` | `ledger-events:5001` | JWT + `request-transformer` |

`strip_path: true` removes only the service prefix, so the upstream receives the original path (for example `/v1/balances/accounts`). The JWT plugin validates HS256 tokens (`iss` must match a consumer `jwt_secret` key and `exp` is verified), strips client-supplied `x-tenant`/`x-caller`/`x-version`, and injects `x-tenant` from the authenticated consumer `custom_id` plus `x-caller: kong`. Global plugins generate/propagate `x-cid` and apply rate limiting (120 requests/minute, local policy). Demo consumers `tenant-demo` (`TN-12345678`) and `tenant-demo-2` (`TN-87654321`) share the lab HS256 secret; see [`minikube/kong/README.md`](minikube/kong/README.md) for tokens, curl tests and production caveats.

Kong does not hot-reload a DB-less config file: edit `minikube/kong/configmap.yaml`, then run `make kong-reload` (or `make kong-config` for manifests only). Applications remain `ClusterIP` services behind the gateway.

### Postman collections (OpenAPI-first)

Collections are not committed to the service repositories. `scripts/postman/generate.py` reads each service's `api/openapi.yaml` (listed in `scripts/postman/services.yaml`; `codereview-agent` uses the local `specs/codereview-agent.yaml`) and writes collections/environments to `scripts/postman/dist/` (gitignored). `scripts/postman/publish.py` then mirrors that directory into the Postman workspace **"Projetos de API's Rest de Estudos"** (`--apply --prune --prune-environments`), matching collections by name.

```bash
cd scripts/postman
python3 generate.py
POSTMAN_API_KEY=PMAK-... python3 publish.py --apply --prune --prune-environments
```

Two environments are generated: **Lab Minikube** (Kong at `192.168.67.2:30080`, with per-service prefixes) and **Lab Docker** (direct service ports with no gateway). The auth-token request saves `token` and `tenantId` in the environment. Full details and maintenance guidance are in [`scripts/postman/README.md`](scripts/postman/README.md).

### MySQL

MySQL 8.0 stores its data in PVC `mysql-pv-claim`. The init script in `minikube/mysql/configmap.yaml` creates the databases `balances` and `ledger` and grants privileges to `admin`@`%`. It only runs when the PVC is fresh, so editing the ConfigMap does not change an existing database.

### Redis, MockServer and StackPort

- **Redis** listens on `redis:6379` (NodePort `30004`).
- **MockServer** listens on `mockserver:1080` (NodePort `30008`) and loads the expectations from `minikube/mockserver/configmap.yaml` (`/api/health`, `/api/users`, Ledger Config `GET /v1/ledger/config/{101..105}/401` and Ledger Events `POST /v1/ledger/events`).
- **StackPort** listens on `stackport:8080` (NodePort `30006`) and is configured to use `http://localstack:4566`.

### Grafana

Grafana is available on NodePort `30011` with `admin` / `admin`. Datasources are provisioned from `minikube/grafana/configmap.yaml`:

- `prometheus` — `http://prometheus:9090` (default)
- `tempo` — `http://tempo:3200`
- `loki` — `http://loki:3100`

Dashboards are loaded from ConfigMap `grafana-dashboards`, which embeds the JSON from `minikube/grafana/dashboards/6417_rev1.json`. There is no generator, so keep both in sync manually. Some bundled panels query `kube_*` / `node_*` metrics that nothing in this repo exports, so they stay empty without additional exporters.

### Ollama (manual)

Ollama is **not** part of `make apply`. Deploy it explicitly:

```bash
kubectl apply -f minikube/ollama/
kubectl logs -f job/ollama-setup
```

The `ollama-setup` Job pulls `qwen2.5-coder:1.5b`, copies the `Modelfile` from the ConfigMap and creates the custom model `griphook` (a JSON-only business-rules validator). Models are persisted in PVC `ollama-pv-claim` (10Gi), shared with the Deployment. The service exposes `ollama:11434` on NodePort `30007`; the Deployment requests 4Gi and is limited to 5Gi of memory.

### k6 load test (on demand)

```bash
make k6-run       # apply ConfigMaps + Deployment, recreate Job k6-load-test
make k6-logs      # tail the Job logs
make k6-stop      # remove all k6 resources
make k6-reload    # k6-stop + k6-run
```

The script publishes transaction messages to SQS and sends metrics to `otel:4317` with the `k6_` prefix, so they end up in Prometheus through the collector. `make k6-run` starts **both** a Deployment (which runs the same script continuously) and the `k6-load-test` Job.

`make provision` creates `balance-sqs-queue` and `balance-sqs-dlq-queue`. The only prerequisite left is a Service named `ledger-config` on port `5000` with `POST /v1/ledger/org/activate` — `setup()` calls it before the test starts; it comes from `make apps` when the `ledger-config` repo is in the workspace.

### Loki and Tempo — current status

Loki is deployed and configured in Grafana, but no log pipeline feeds it: the OTel collector has no Loki exporter. Tempo manifests exist and Grafana has a Tempo datasource, but `make apply` never creates the Tempo Deployment/Service/PVC. Traces are currently sent to Zipkin instead.

## Accessing the environment

The infrastructure Services used from the host (MySQL, Redis, observability UIs
and mocks) are exposed on NodePorts. The **OTel collector** and the
**application** Services stay `ClusterIP`: apps are reached only through Kong,
and OTel is consumed in-cluster by apps, k6 and Prometheus. This is a local,
controlled lab: the infra NodePorts are not meant to be exposed outside the
machine.

| Service | In-cluster address | Host access |
|---|---|---|
| Kong proxy | `kong-proxy:8000` | NodePort `30080` (single HTTP ingress for apps) |
| Kong Admin API | `kong-admin:8001` | `ClusterIP` only (use `kubectl port-forward`) |
| LocalStack | `localstack:4566` | NodePort `30002` |
| MySQL | `mysql:3306` | NodePort `30001` |
| Redis | `redis:6379` | NodePort `30004` |
| OTel Collector (OTLP gRPC / HTTP / metrics) | `otel:4317` / `otel:4318` / `otel:8889` | `ClusterIP` only |
| StackPort | `stackport:8080` | NodePort `30006` |
| Ollama (manual) | `ollama:11434` | NodePort `30007` |
| MockServer | `mockserver:1080` | NodePort `30008` |
| Zipkin | `zipkin:9411` | NodePort `30009` |
| Prometheus | `prometheus:9090` | NodePort `30010` |
| Grafana | `grafana:3000` | NodePort `30011` |
| Loki | `loki:3100` | no NodePort; use `kubectl port-forward svc/loki 3100:3100` |
| Tempo (not deployed) | `tempo:3200` (if applied manually) | — (no Service from `make apply`) |

Examples:

```bash
IP=$(minikube ip)
echo "Kong:       http://$IP:30080"
echo "LocalStack: http://$IP:30002"
echo "MySQL:      $IP:30001"
echo "Grafana:    http://$IP:30011"    # admin / admin
echo "Zipkin:     http://$IP:30009"
echo "Prometheus: http://$IP:30010"
```

## Makefile commands

| Target | Description |
|---|---|
| `make up` | The full lab: `minikube start` + `apply` + `provision` + `apps` + `seed` |
| `make apply` | Apply localstack, stackport, mysql, redis, kong, mockserver, otel, prometheus, zipkin, loki, grafana |
| `make provision` | (Re)create DynamoDB tables, SNS topics, SQS queues and subscriptions in LocalStack |
| `make verify-resources` | Check that every lab resource exists (non-zero exit if not) |
| `make apps` | Create `auth-api-secrets` and apply `../<repo>/scripts/k8s/` for `APPS` (default: `auth-api ledger-config ledger-events balances-api balances-worker ledger-worker`) |
| `make seed` | (Re)run the `auth-api` demo-tenant seed Job |
| `make reload` | `apply` + `provision` + `apps` + `seed` (keeps data) |
| `make reset` | `destroy` + `up` (**destructive**) |
| `make destroy` | Delete the infra and its PVCs (`--ignore-not-found`) |
| `make start` / `make stop` / `make dashboard` | Minikube lifecycle and dashboard |
| `make status` | Minikube status, pods/services and a resource check |
| `make mysql-logs` | Tail the MySQL pod logs |
| `make kong-config` / `make kong-reload` / `make kong-logs` | Kong gateway manifests and restart/logs |
| `make k6-config` / `make k6-run` / `make k6-logs` / `make k6-stop` / `make k6-reload` | Manage the k6 resources |
| `make encrypt pass=<value>` | Print a base64 value (used for the demo Secrets) |

`make destroy` and `make reset` also **delete the PVCs** for LocalStack, MySQL, Prometheus, Loki and Grafana. `make reload` does not touch data.

## Getting started

### Requirements

- Docker
- Minikube
- kubectl
- Make

Optional: Python 3 + PyYAML to generate/publish Postman collections from `scripts/postman/`.

### Clone and deploy

```bash
git clone https://github.com/clodoaldomarques/infra-local.git
cd infra-local

make up
kubectl get pods -A
kubectl get services -A
```

`make up` provisions the lab resources and applies the Kubernetes manifests of the sibling repos that are present in the workspace. Build and push the application images first, since the Deployments use `imagePullPolicy: Always`. To run only part of the flow, use `make apply`, `make provision`, `make apps` or `make seed` individually.

Then open Grafana (`http://$(minikube ip):30011`, `admin`/`admin`) or Zipkin (`http://$(minikube ip):30009`).

Deploy Ollama and k6 separately as described above; Tempo is not deployed by the Makefile.

## Credentials

All credentials are committed base64 **demo values for local use only** (`root`/`rootpassword`, `admin`/`adminpassword`, AWS `test`/`test`, Grafana `admin`/`admin`). Do not reuse them outside this local environment.

## Known gaps

- Tempo is not deployed by `make apply`, even though Grafana provisions a Tempo datasource.
- Loki has no log pipeline; no collector exporter or Promtail/Fluent Bit ships logs to it.
- The bundled Grafana dashboard expects `kube_*` / `node_*` metrics that are not exported here.
- k6 needs an external `ledger-config` Service (provided by `make apps` when that repo is present).
- `minikube/grafana/dashboards-configmap.yaml` and `dashboards/6417_rev1.json` must be kept in sync by hand.

## Design goals

- **Centralization** — shared infrastructure should not be duplicated across application repositories.
- **Reproducibility** — developers should be able to recreate the same local environment.
- **Automation** — the lifecycle is driven by simple Make targets.
- **Isolation** — each component owns its Kubernetes resources.
- **Cloud-native development** — applications are developed against patterns similar to production.
- **Observability by default** — traces and metrics are available during local development.
- **Local-first experimentation** — cloud services, load testing and AI models run without external environments.

## Use cases

Developing and testing Go backend services, microservices, event-driven applications, AWS integrations, asynchronous workers, distributed systems, REST APIs, observability instrumentation, Kubernetes workloads and local AI integrations.

## Relationship with the Ledger projects

This repository acts as shared infrastructure for local development and can support the other backend projects in the Ledger ecosystem (Auth API, Balances API, Balances Worker, Ledger Config, Ledger Events and Ledger Worker). Application repositories stay focused on business logic while infrastructure, gateway configuration, LocalStack provisioning and Postman generation are maintained independently. Note that the k6 test specifically depends on a `ledger-config` Service being available in the cluster.

## Project status

This project is part of a backend engineering portfolio and serves as a reusable local infrastructure environment for experimenting with cloud-native applications, distributed systems, API gateways (Kong/JWT), observability and Kubernetes. It is intentionally designed for local development and experimentation rather than production deployment.

## Author

**Clodoaldo Marques**

Backend Software Engineer focused on Go, Microservices, Distributed Systems and Cloud-Native architectures.

- GitHub: https://github.com/clodoaldomarques
- LinkedIn: https://www.linkedin.com/in/clodoaldomarques/
