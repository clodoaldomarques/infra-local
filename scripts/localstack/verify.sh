#!/usr/bin/env bash
# Verifica se os recursos AWS do lab existem no LocalStack.
# Roda dentro do pod localstack (awslocal) e sai != 0 se algo estiver faltando.
set -euo pipefail

REGION="us-east-1"
ACCOUNT_ID="000000000000"
export AWS_DEFAULT_REGION="$REGION"

missing=0

ok() { printf 'ok    %s\n' "$*"; }
fail() {
  printf 'FALTA %s\n' "$*" >&2
  missing=1
}

check_table() {
  if awslocal dynamodb describe-table --table-name "$1" >/dev/null 2>&1; then
    ok "dynamodb $1"
  else
    fail "dynamodb $1"
  fi
}

check_topic() {
  local arn="arn:aws:sns:${REGION}:${ACCOUNT_ID}:$1"
  if awslocal sns get-topic-attributes --topic-arn "$arn" >/dev/null 2>&1; then
    ok "sns $1"
  else
    fail "sns $1"
  fi
}

check_queue() {
  local url="http://localhost:4566/${ACCOUNT_ID}/$1"
  if awslocal sqs get-queue-attributes --queue-url "$url" --attribute-names QueueArn >/dev/null 2>&1; then
    ok "sqs $1"
  else
    fail "sqs $1"
  fi
}

check_subscription() {
  local topic_arn="arn:aws:sns:${REGION}:${ACCOUNT_ID}:$1"
  local queue_arn="arn:aws:sqs:${REGION}:${ACCOUNT_ID}:$2"
  local found
  found=$(awslocal sns list-subscriptions-by-topic \
    --topic-arn "$topic_arn" \
    --query "length(Subscriptions[?Endpoint=='$queue_arn'])" \
    --output text 2>/dev/null || true)

  if [ -n "$found" ] && [ "$found" != "0" ]; then
    ok "subscription $1 -> $2"
  else
    fail "subscription $1 -> $2"
  fi
}

check_table ConfigTable
check_table AuthTenants
check_topic balances-sns-topic
check_topic config-sns-topic
check_topic events-sns-topic
check_queue balances-sqs-queue
check_queue script-sqs-queue
check_queue balance-sqs-queue
check_queue balance-sqs-dlq-queue
check_subscription balances-sns-topic balances-sqs-queue
check_subscription balances-sns-topic balance-sqs-queue
check_subscription config-sns-topic script-sqs-queue

if [ "$missing" -ne 0 ]; then
  echo "recursos ausentes; rode: make provision" >&2
  exit 1
fi

echo "todos os recursos do lab existem"
