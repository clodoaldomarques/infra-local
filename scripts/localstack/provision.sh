#!/usr/bin/env bash
# Provisiona os recursos AWS compartilhados do lab no LocalStack.
#
# Roda DENTRO do pod localstack (usa awslocal) e é idempotente: pode ser
# executado a cada `make up`, `make provision` ou após reiniciar o LocalStack.
# Os diretórios scripts/terraform/ dos serviços continuam existindo apenas como
# referência para AWS real; este script é a fonte de verdade do lab.
set -euo pipefail

REGION="us-east-1"
ACCOUNT_ID="000000000000"
export AWS_DEFAULT_REGION="$REGION"

log() { printf '[provision] %s\n' "$*"; }

# ---------------------------------------------------------------------------
# DynamoDB
# ---------------------------------------------------------------------------

table_exists() {
  awslocal dynamodb describe-table --table-name "$1" >/dev/null 2>&1
}

ensure_config_table() {
  if table_exists ConfigTable; then
    log "dynamodb ConfigTable ok"
    return
  fi

  log "criando dynamodb ConfigTable"
  # Mesma forma do Terraform de ledger-config: PROVISIONED 20/20 e GSI 1/1.
  awslocal dynamodb create-table \
    --table-name ConfigTable \
    --attribute-definitions \
      AttributeName=org_id,AttributeType=S \
      AttributeName=config_id,AttributeType=S \
      AttributeName=filters,AttributeType=S \
    --key-schema \
      AttributeName=org_id,KeyType=HASH \
      AttributeName=config_id,KeyType=RANGE \
    --global-secondary-indexes \
      'IndexName=GSI-Index,KeySchema=[{AttributeName=org_id,KeyType=HASH},{AttributeName=filters,KeyType=RANGE}],Projection={ProjectionType=ALL},ProvisionedThroughput={ReadCapacityUnits=1,WriteCapacityUnits=1}' \
    --provisioned-throughput ReadCapacityUnits=20,WriteCapacityUnits=20 >/dev/null
  awslocal dynamodb wait table-exists --table-name ConfigTable
}

ensure_tenants_table() {
  if table_exists AuthTenants; then
    log "dynamodb AuthTenants ok"
    return
  fi

  log "criando dynamodb AuthTenants"
  awslocal dynamodb create-table \
    --table-name AuthTenants \
    --attribute-definitions AttributeName=client_id,AttributeType=S \
    --key-schema AttributeName=client_id,KeyType=HASH \
    --billing-mode PAY_PER_REQUEST >/dev/null
  awslocal dynamodb wait table-exists --table-name AuthTenants
}

seed_config_item() {
  local now ledger_item
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

  ledger_item=$(cat <<'JSON'
{
  "config_id": {"S": "ledger-101"},
  "filters": {"S": "TENANT#LEDGER#PROGRAMID#0000#EVENTTYPEID#101"},
  "org_id": {"S": "LEDGER"},
  "description": {"S": "Compra a vista"},
  "level": {"S": "platform"},
  "enable": {"BOOL": true},
  "version": {"N": "3"},
  "processing_code": {"S": "101"},
  "created_at": {"S": "__NOW__"},
  "updated_at": {"S": "__NOW__"},
  "scripts": {"L": [
    {"M": {
      "expression": {"S": "Amounts.TRANSACTION_AMOUNT + Fees.IOF"},
      "script_id": {"N": "101"},
      "description": {"S": "Compra a vista - Cartão"},
      "flow": {"S": "regular"}
    }},
    {"M": {
      "expression": {"S": "Amounts.TRANSACTION_AMOUNT - Fees.IOF"},
      "script_id": {"N": "101"},
      "description": {"S": "Compra a vista - PIX"},
      "flow": {"S": "migration"}
    }},
    {"M": {
      "expression": {"S": "Sum(Amounts)"},
      "script_id": {"N": "101"},
      "description": {"S": "Compra a vista - Saldo"},
      "flow": {"S": "balances"}
    }}
  ]}
}
JSON
)
  ledger_item="${ledger_item//__NOW__/$now}"

  awslocal dynamodb put-item \
    --table-name ConfigTable \
    --item "$ledger_item" >/dev/null
  log "seed ConfigTable ledger-101 ok"

  seed_balance_config_items "$now"
}

# Configs de teste para as chaves emitidas pela balances-api em impacts[].balance.
# O ledger-worker envia Amounts.<balance> (available, savings, blocked), então
# cada chave recebe um processing_code próprio para gerar lançamentos nos testes.
seed_balance_config_items() {
  local now="$1" code balance description ledger_item

  seed_balance_config_item() {
    code="$1"
    balance="$2"
    description="$3"

    ledger_item=$(cat <<JSON
{
  "config_id": {"S": "ledger-$code"},
  "filters": {"S": "TENANT#LEDGER#PROGRAMID#0000#EVENTTYPEID#$code"},
  "org_id": {"S": "LEDGER"},
  "description": {"S": "$description"},
  "level": {"S": "platform"},
  "enable": {"BOOL": true},
  "version": {"N": "3"},
  "processing_code": {"S": "$code"},
  "created_at": {"S": "$now"},
  "updated_at": {"S": "$now"},
  "scripts": {"L": [
    {"M": {
      "expression": {"S": "Amounts.$balance"},
      "script_id": {"N": "$code"},
      "description": {"S": "$description - regular"},
      "flow": {"S": "regular"}
    }},
    {"M": {
      "expression": {"S": "Amounts.$balance"},
      "script_id": {"N": "$code"},
      "description": {"S": "$description - migration"},
      "flow": {"S": "migration"}
    }},
    {"M": {
      "expression": {"S": "Amounts.$balance"},
      "script_id": {"N": "$code"},
      "description": {"S": "$description - balances"},
      "flow": {"S": "balances"}
    }}
  ]}
}
JSON
)
    awslocal dynamodb put-item \
      --table-name ConfigTable \
      --item "$ledger_item" >/dev/null
    log "seed ConfigTable ledger-$code ok"
  }

  seed_balance_config_item "201" "available" "Saldo disponível"
  seed_balance_config_item "202" "savings" "Saldo poupança"
  seed_balance_config_item "203" "blocked" "Saldo bloqueado"
}

# ---------------------------------------------------------------------------
# SNS + SQS
# ---------------------------------------------------------------------------

topic_arn() {
  awslocal sns create-topic --name "$1" --query TopicArn --output text
}

queue_url() {
  awslocal sqs create-queue --queue-name "$1" --query QueueUrl --output text
}

queue_arn() {
  awslocal sqs get-queue-attributes \
    --queue-url "$1" \
    --attribute-names QueueArn \
    --query 'Attributes.QueueArn' \
    --output text
}

ensure_subscription() {
  local topic="$1" queue="$2" label="$3" attributes="${4:-}" existing
  existing=$(awslocal sns list-subscriptions-by-topic \
    --topic-arn "$topic" \
    --query "Subscriptions[?Endpoint=='$queue'].SubscriptionArn" \
    --output text)

  if [ -n "$existing" ] && [ "$existing" != "None" ] && [ -n "$attributes" ]; then
    awslocal sns unsubscribe --subscription-arn "$existing" >/dev/null
    existing=""
  fi

  if [ -z "$existing" ] || [ "$existing" = "None" ]; then
    if [ -n "$attributes" ]; then
      awslocal sns subscribe \
        --topic-arn "$topic" \
        --protocol sqs \
        --notification-endpoint "$queue" \
        --attributes "$attributes" >/dev/null
    else
      awslocal sns subscribe \
        --topic-arn "$topic" \
        --protocol sqs \
        --notification-endpoint "$queue" >/dev/null
    fi
    log "subscription $label criada"
  else
    log "subscription $label ok"
  fi
}

wait_localstack() {
  local attempts=0
  until awslocal dynamodb list-tables >/dev/null 2>&1; do
    attempts=$((attempts + 1))
    if [ "$attempts" -ge 60 ]; then
      log "localstack não respondeu em 120s"
      exit 1
    fi
    sleep 2
  done
}

main() {
  wait_localstack
  ensure_config_table
  ensure_tenants_table
  seed_config_item

  local balances_topic config_topic
  balances_topic="$(topic_arn balances-sns-topic)"
  config_topic="$(topic_arn config-sns-topic)"
  topic_arn events-sns-topic >/dev/null
  log "sns topics ok"

  local balances_queue script_queue balance_queue balance_dlq
  balances_queue="$(queue_url balances-sqs-queue)"
  script_queue="$(queue_url script-sqs-queue)"
  balance_dlq="$(queue_url balance-sqs-dlq-queue)"
  balance_queue="$(queue_url balance-sqs-queue)"
  log "sqs queues ok"

  # Redrive da fila do ledger-worker (maxReceiveCount=10), como no Compose.
  local balance_dlq_arn
  balance_dlq_arn="$(queue_arn "$balance_dlq")"
  awslocal sqs set-queue-attributes \
    --queue-url "$balance_queue" \
    --attributes "{\"RedrivePolicy\":\"{\\\"deadLetterTargetArn\\\":\\\"$balance_dlq_arn\\\",\\\"maxReceiveCount\\\":\\\"10\\\"}\"}" >/dev/null
  log "redrive balance-sqs-queue -> balance-sqs-dlq-queue ok"

  ensure_subscription "$balances_topic" "$(queue_arn "$balances_queue")" "balances-sns-topic -> balances-sqs-queue"
  ensure_subscription "$balances_topic" "$(queue_arn "$balance_queue")" "balances-sns-topic -> balance-sqs-queue" '{"FilterPolicy":"{\"event_type\":[\"process_entry\"]}","FilterPolicyScope":"MessageBody"}'
  ensure_subscription "$config_topic" "$(queue_arn "$script_queue")" "config-sns-topic -> script-sqs-queue"

  log "recursos prontos (account $ACCOUNT_ID, region $REGION)"
}

main "$@"
