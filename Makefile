.PHONY: help encrypt start stop status dashboard minikube-start mysql-logs apply destroy reload reset \
	provision verify-resources apps seed up \
	kong-config kong-reload kong-logs k6-config k6-run k6-logs k6-stop k6-destroy k6-reload

# Repos de aplicação aplicados por `make apps` (somente os que estiverem no workspace).
APPS ?= auth-api ledger-config ledger-events balances-api balances-worker ledger-worker
# Segredo HS256 compartilhado com o Kong; sobrescreva com JWT_SECRET=... se necessário.
JWT_SECRET ?= super-secret-demo
LOCALSTACK_DEPLOYMENT ?= deployment/localstack

help:
	@echo "Targets disponíveis:"
	@echo "  up               - minikube start + infra + recursos AWS + apps + seed"
	@echo "  apply            - Aplica somente a infraestrutura do infra-local"
	@echo "  provision        - (Re)cria tabelas, tópicos, filas e subscriptions no LocalStack"
	@echo "  verify-resources - Confere se os recursos AWS do lab existem"
	@echo "  apps             - Aplica os manifests dos repos ao redor (APPS=...)"
	@echo "  seed             - (Re)executa o seed de tenants do auth-api"
	@echo "  status           - Minikube, pods, services e recursos AWS"
	@echo "  stop             - minikube stop"
	@echo "  reload           - apply + provision + apps + seed (não apaga dados)"
	@echo "  reset            - destroy + up (APAGA os PVCs, destrutivo)"
	@echo "  destroy          - Remove tudo, inclusive PVCs"
	@echo "  mysql-logs       - Mostra logs do pod MySQL"
	@echo "  kong-config      - Aplica o Kong (gateway de autenticação)"
	@echo "  kong-reload      - Reaplica a config e reinicia o Kong"
	@echo "  kong-logs        - Mostra logs do Kong"
	@echo "  k6-config        - Aplica a configuração do teste k6"
	@echo "  k6-run           - Inicia o Job de teste de carga k6"
	@echo "  k6-logs          - Acompanha os logs do teste k6"
	@echo "  k6-destroy       - Remove os recursos do teste k6"

encrypt:
	echo -n $(pass) | base64

minikube-start:
	minikube start

start:
	minikube start
	minikube dashboard &

stop:
	minikube stop

status:
	minikube status
	kubectl get pods,svc -o wide
	@echo "--- recursos AWS locais ---"
	@cat scripts/localstack/verify.sh | kubectl exec -i $(LOCALSTACK_DEPLOYMENT) -- bash -s || true

dashboard:
	minikube dashboard &

mysql-logs:
	kubectl logs -f deployment/mysql

# ---------------------------------------------------------------------------
# Infraestrutura
# ---------------------------------------------------------------------------

apply:
	kubectl apply -f minikube/localstack/
	kubectl apply -f minikube/stackport/
	kubectl apply -f minikube/mysql/
	kubectl apply -f minikube/redis/
	kubectl apply -f minikube/kong/
	kubectl apply -f minikube/mockserver/
	kubectl apply -f minikube/otel/
	kubectl apply -f minikube/prometheus/
	kubectl apply -f minikube/zipkin/
	kubectl apply -f minikube/loki/
	kubectl apply -f minikube/grafana/

destroy:
	kubectl delete -f minikube/localstack/ --ignore-not-found
	kubectl delete -f minikube/stackport/ --ignore-not-found
	kubectl delete -f minikube/mysql/ --ignore-not-found
	kubectl delete -f minikube/redis/ --ignore-not-found
	kubectl delete -f minikube/kong/ --ignore-not-found
	kubectl delete -f minikube/mockserver/ --ignore-not-found
	kubectl delete -f minikube/otel/ --ignore-not-found
	kubectl delete -f minikube/prometheus/ --ignore-not-found
	kubectl delete -f minikube/grafana/ --ignore-not-found
	kubectl delete -f minikube/loki/ --ignore-not-found
	kubectl delete -f minikube/zipkin/ --ignore-not-found

# `reload` não apaga dados: reaplica manifests e recursos.
reload: apply provision apps seed

# `reset` é destrutivo: o destroy remove os PVCs declarados.
reset: destroy apply provision apps seed

# ---------------------------------------------------------------------------
# Recursos AWS locais (LocalStack)
# ---------------------------------------------------------------------------

# O `awslocal` roda dentro do pod, então o IP do Minikube não importa.
# Usa `cat | kubectl exec -i` porque redirecionar `< arquivo` falha no kubectl atual.
provision:
	kubectl rollout status $(LOCALSTACK_DEPLOYMENT) --timeout=180s
	cat scripts/localstack/provision.sh | kubectl exec -i $(LOCALSTACK_DEPLOYMENT) -- bash -s

verify-resources:
	cat scripts/localstack/verify.sh | kubectl exec -i $(LOCALSTACK_DEPLOYMENT) -- bash -s

# ---------------------------------------------------------------------------
# Aplicações
# ---------------------------------------------------------------------------

apps:
	kubectl create secret generic auth-api-secrets \
		--from-literal=JWT_SECRET=$(JWT_SECRET) \
		--dry-run=client -o yaml | kubectl apply -f -
	@for d in $(APPS); do \
		if [ -d "../$$d/scripts/k8s" ]; then \
			echo "== aplicando $$d"; \
			kubectl apply -f "../$$d/scripts/k8s/"; \
		else \
			echo "== pulando $$d (repo não encontrado)"; \
		fi; \
	done

seed:
	@if [ -f ../auth-api/scripts/k8s/jobs/seed-job.yaml ]; then \
		echo "== seed de tenants do auth-api"; \
		kubectl delete job auth-api-seed --ignore-not-found; \
		kubectl apply -f ../auth-api/scripts/k8s/jobs/seed-job.yaml; \
		kubectl wait --for=condition=complete job/auth-api-seed --timeout=180s; \
	else \
		echo "== seed ignorado (auth-api não encontrado)"; \
	fi

up: minikube-start apply provision apps seed

# ---------------------------------------------------------------------------
# Kong e k6
# ---------------------------------------------------------------------------

kong-config:
	kubectl apply -f minikube/kong/

kong-reload: kong-config
	kubectl rollout restart deployment/kong
	kubectl rollout status deployment/kong --timeout=120s

kong-logs:
	kubectl logs -f deployment/kong

k6-config:
	kubectl apply -f minikube/k6/configmap.yaml
	kubectl apply -f minikube/k6/deployment.yaml

k6-run: k6-config
	kubectl delete job k6-load-test --ignore-not-found
	kubectl apply -f minikube/k6/job.yaml

k6-logs:
	kubectl logs -f job/k6-load-test

k6-stop:
	kubectl delete -f minikube/k6/ --ignore-not-found

k6-destroy: k6-stop

k6-reload: k6-stop k6-run
