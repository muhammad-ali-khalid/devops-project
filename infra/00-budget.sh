#!/usr/bin/env bash
#
# 00-budget.sh — AWS Budget with e-mail alerts (required by the project brief:
# "keep your resource usage as low as possible and set an AWS Budget alert").
#
#   Budget ${PROJECT}-monthly-cost: ${BUDGET_LIMIT_USD} USD per month, whole account
#   Alerts to ALERT_EMAIL when:
#     - actual spend   > 50 %, 80 %, 100 % of the limit
#     - forecast spend > 100 % of the limit
#
# Run this FIRST, before creating any billable resource. Re-running updates the
# limit and the alert e-mail.

set -euo pipefail
# shellcheck source=infra/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
init_script

readonly BUDGET_NAME="${PROJECT}-monthly-cost"
# AWS Budgets is a global service served from us-east-1.
readonly BUDGETS_REGION="us-east-1"

notification() {
  local type="$1" threshold="$2"
  printf '{"Notification":{"NotificationType":"%s","ComparisonOperator":"GREATER_THAN","Threshold":%s,"ThresholdType":"PERCENTAGE"},"Subscribers":[{"SubscriptionType":"EMAIL","Address":"%s"}]}' \
    "$type" "$threshold" "$ALERT_EMAIL"
}

main() {
  [[ -n "$ALERT_EMAIL" ]] || die "Set ALERT_EMAIL (e.g. ALERT_EMAIL=you@example.com $0)"
  [[ "$BUDGET_LIMIT_USD" =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "BUDGET_LIMIT_USD must be a number"

  local budget
  budget="$(printf '{"BudgetName":"%s","BudgetLimit":{"Amount":"%s","Unit":"USD"},"TimeUnit":"MONTHLY","BudgetType":"COST"}' \
    "$BUDGET_NAME" "$BUDGET_LIMIT_USD")"

  if aws budgets describe-budget --region "$BUDGETS_REGION" --account-id "$AWS_ACCOUNT_ID" \
    --budget-name "$BUDGET_NAME" >/dev/null 2>&1; then
    log INFO "Budget ${BUDGET_NAME} exists — updating limit to ${BUDGET_LIMIT_USD} USD"
    aws budgets update-budget --region "$BUDGETS_REGION" --account-id "$AWS_ACCOUNT_ID" \
      --new-budget "$budget"
    local existing
    existing="$(aws budgets describe-subscribers-for-notification --region "$BUDGETS_REGION" \
      --account-id "$AWS_ACCOUNT_ID" --budget-name "$BUDGET_NAME" \
      --notification 'NotificationType=ACTUAL,ComparisonOperator=GREATER_THAN,Threshold=80,ThresholdType=PERCENTAGE' \
      --query 'Subscribers[0].Address' --output text 2>/dev/null || true)"
    if [[ -n "$existing" && "$existing" != "None" && "$existing" != "$ALERT_EMAIL" ]]; then
      log WARN "Alerts currently go to ${existing}; delete the budget in the console to change the address"
    fi
  else
    log INFO "Creating budget ${BUDGET_NAME}: ${BUDGET_LIMIT_USD} USD/month, alerts to ${ALERT_EMAIL}"
    aws budgets create-budget --region "$BUDGETS_REGION" --account-id "$AWS_ACCOUNT_ID" \
      --budget "$budget" \
      --notifications-with-subscribers "[
        $(notification ACTUAL 50),
        $(notification ACTUAL 80),
        $(notification ACTUAL 100),
        $(notification FORECASTED 100)
      ]"
  fi
  state_set BUDGET_NAME "$BUDGET_NAME"
  log INFO "Budget alerts: actual > 50/80/100 %, forecast > 100 % of ${BUDGET_LIMIT_USD} USD"
}

main "$@"
