# AGENTS.md

## Repo shape
- Local-only Minikube/Kubernetes infra: no app code, tests, lint, CI, lockfiles or build/typecheck commands. The Go-ish `.gitignore` is leftover; there is no Go module.
- All manifests are plain YAML under `minikube/<component>/`, in the `default` namespace. No Helm, Kustomize or Compose setup (no `docker-compose.yaml`).

## Lifecycle: trust the Makefile, not the README
- `make apply` applies exactly: localstack, stackport, mysql, redis, kong, mockserver, otel, prometheus, zipkin, loki, grafana. It does not apply `k6/`, `ollama/` or `tempo/`.
- `make up` is the one-command path: `minikube start` + `apply` + `provision` + `apps` + `seed`.
- `make provision` runs `scripts/localstack/provision.sh` inside the LocalStack pod (`awslocal`) and idempotently creates the lab's DynamoDB tables, SNS topics, SQS queues and subscriptions. It runs again on every `up`, because LocalStack community state is ephemeral.
- `make apps` creates `auth-api-secrets` (from `JWT_SECRET`, default `super-secret-demo`) and applies `../<repo>/scripts/k8s/` for the repos listed in `APPS`. Missing repos are skipped.
- `make destroy` deletes the infra and its PVCs (localstack, mysql, prometheus, loki, grafana) — destructive. `make reset` = `destroy` + `up`.
- `make reload` is **not** destructive: `apply` + `provision` + `apps` + `seed`.
- `make start` starts Minikube and launches the dashboard in the background; `make dashboard`, `make stop`, `make status`, `make mysql-logs` exist.
- Application Terraform (`../*/scripts/terraform/`) is reference-only and is no longer part of the lab lifecycle; `make apply` in the app repos only applies Kubernetes manifests.

## Focused workflows
- k6: `make k6-run` applies `k6/configmap.yaml` + `k6/deployment.yaml`, deletes/recreates Job `k6-load-test`; `make k6-logs` tails it; `make k6-stop` removes all k6 resources; `make k6-reload` = stop + run. Note the Deployment also runs the same script continuously, so a run starts both a Deployment and the Job.
- k6 prerequisites: `make provision` creates `balance-sqs-queue`/`balance-sqs-dlq-queue`, so only the `ledger-config` Service on `:5000` (`POST /v1/ledger/org/activate`) must come from `make apps` in the workspace.
- Ollama is manual: `kubectl apply -f minikube/ollama/`, then Job `ollama-setup` pulls `qwen2.5-coder:1.5b` and creates custom model `griphook` from `Modelfile`; the Deployment requests 4Gi and limits 5Gi.
- MySQL init SQL creates `balances` and `ledger` and grants `admin`@`%`; it only runs on a fresh PVC, so ConfigMap edits do not change an existing database.
- LocalStack's init script creates only the `_extension` S3 bucket. `make provision` (part of `make up`) owns the lab's DynamoDB tables (`ConfigTable`, `AuthTenants`), SNS topics and SQS queues; the per-project Terraform is reference for real AWS and is not run by the lab lifecycle.
- `minikube/mockserver/configmap.yaml` carries the union of the ledger expectations: `GET /v1/ledger/config/{101..105}/401` (plus a 404 fallback) for `ledger-events` and `POST /v1/ledger/events` → 201 for `ledger-worker`. Use `mockserver:1080` as the downstream URL when a service runs standalone in the cluster.

## Telemetry wiring
- OTel Collector: OTLP gRPC `:4317` / HTTP `:4318`, MySQL scraper at `mysql:3306` using secret `mysql-credentials` key `root`; traces -> Zipkin `zipkin:9411/api/v2/spans` + debug, metrics -> Prometheus exporter `:8889` + debug. No Loki or Tempo exporter is configured.
- Prometheus scrapes only `otel:8889` and itself. The bundled Kubernetes dashboard queries `kube_*` / `node_*` metrics that nothing here exports, so those panels stay empty without extra exporters.
- Loki is deployed and configured in Grafana, but no log pipeline feeds it. Tempo manifests exist and Grafana has a Tempo datasource, but `make apply` never deploys Tempo.

## Access and static config
- NodePorts (host access, local lab): MySQL 30001, LocalStack 30002 (4566), Redis 30004, StackPort 30006, Ollama 30007, MockServer 30008, Zipkin 30009, Prometheus 30010, Grafana 30011 (admin/admin), Kong proxy 30080. Port 4571/localstack `es` is not exposed. Only application Services and the OTel collector are `ClusterIP`: apps sit behind Kong, and OTel is consumed in-cluster by apps, k6 and Prometheus.
- Grafana provisions datasources from `grafana/configmap.yaml` (`Prometheus` uid `prometheus` is default, plus `tempo` and `loki`) and loads dashboards from ConfigMap `grafana-dashboards`. `dashboards-configmap.yaml` embeds ~2.6k lines of JSON; `dashboards/6417_rev1.json` is the source copy and there is no generator — keep them in sync manually.
- Committed credentials in `mysql/secrets.yaml` and `localstack/secrets.yaml` are base64 demo values, not secret management; `make encrypt` is just `echo -n ... | base64`. Local-only; do not reuse elsewhere.

## Kong (auth na borda)
- `minikube/kong/` is DB-less Kong (`kong:3.7`) and the intended single HTTP ingress: JWT validation, correlation-id and `x-tenant` injection from the consumer `custom_id`, plus rate limiting. Routes point at `balances-app-service:5002`, `ledger-config:5000` and `ledger-events:5001` (default namespace); missing upstreams yield 503.
- Config lives in the `kong-config` ConfigMap; Kong does not hot-reload DB-less files, so use `make kong-reload` (apply + `rollout restart`). Admin API `kong-admin:8001` is ClusterIP on purpose (no auth); use port-forward.
- Tokens are HS256 signed by the `auth-api` (`POST /v1/auth/token`) with `iss = org_id`; `scripts/kong/gen-token.sh` mints an equivalent token for smoke tests, using the shared demo secret. The Kong OSS `jwt` plugin only exposes `X-Consumer-Custom-ID`, so tenant mapping requires one consumer per tenant (see `minikube/kong/README.md`). Application Services are `ClusterIP`; Kong is the single HTTP ingress. The `auth-api` token endpoint is exposed through Kong at `/auth-api/v1/auth/token` without JWT so clients can obtain the first token.
