.PHONY: help apply destroy restart mysql-logs kong-config kong-reload kong-logs k6-config k6-run k6-logs k6-destroy

help:
	@echo "Targets disponíveis:"
	@echo "  apply       - Aplica todos os recursos no minikube"
	@echo "  destroy     - Remove todos os recursos definidos"
	@echo "  restart     - destroy + apply"
	@echo "  mysql-logs  - Mostra logs do pod MySQL"
	@echo "  kong-config - Aplica o Kong (gateway de autenticação)"
	@echo "  kong-reload - Reaplica a config e reinicia o Kong"
	@echo "  kong-logs   - Mostra logs do Kong"
	@echo "  k6-config   - Aplica a configuração do teste k6"
	@echo "  k6-run      - Inicia o Job de teste de carga k6"
	@echo "  k6-logs     - Acompanha os logs do teste k6"
	@echo "  k6-destroy  - Remove os recursos do teste k6"

encrypt:
	echo -n $(pass) | base64 

start: 
	minikube start
	minikube dashboard &

stop: 
	minikube stop

status:
	minikube status

dashboard:
	minikube dashboard &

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

reload: destroy apply


kong-config:
	kubectl apply -f minikube/kong/

kong-reload: kong-config
	kubectl rollout restart deployment/kong
	kubectl rollout status deployment/kong --timeout=120s

kong-logs:
	kubectl logs -f deployment/kong


k6-run:
	kubectl apply -f minikube/k6/configmap.yaml
	kubectl apply -f minikube/k6/deployment.yaml
	kubectl delete job k6-load-test --ignore-not-found
	kubectl apply -f minikube/k6/job.yaml

k6-logs:
	kubectl logs -f job/k6-load-test

k6-stop:
	kubectl delete -f minikube/k6/ --ignore-not-found

k6-reload: k6-stop k6-run