#!/usr/bin/env bash
# Spending guard test. Run after the stack is up.
#   bash scripts/budget-test.sh
#
#   1. Before: the pipeline role is allowed to push images (policy simulator says "allowed").
#   2. The guard is fired by hand (the budget service refreshes spend only a few times a day, so
#      waiting for a natural breach would take hours): time how long until the deny policy is attached.
#   3. After: the same simulation says "denied" for every image-push action.
#   4. Reverse the action and confirm pushing is allowed again.
set -euo pipefail
cd "$(dirname "$0")/.."

out() { (cd terraform && terraform output -raw "$1"); }
BUDGET=$(out budget_name)
ROLE=$(out pipeline_role_name)
POLICY_ARN=$(out deploy_block_policy_arn)
ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
ROLE_ARN="arn:aws:iam::${ACCOUNT}:role/${ROLE}"
ACTIONS="ecr:PutImage ecr:InitiateLayerUpload ecr:UploadLayerPart ecr:CompleteLayerUpload"

verdicts() {
  aws iam simulate-principal-policy --policy-source-arn "$ROLE_ARN" --action-names $ACTIONS \
    --resource-arns "*" --query 'EvaluationResults[].EvalDecision' --output text | tr '\t' '\n' | sort | uniq -c | tr '\n' ' '
}
attached() {
  aws iam list-attached-role-policies --role-name "$ROLE" --query "AttachedPolicies[?PolicyArn=='${POLICY_ARN}'] | length(@)" --output text
}

echo "== Spending guard"
echo "budget: monthly limit $(aws budgets describe-budget --account-id "$ACCOUNT" --budget-name "$BUDGET" --query 'Budget.BudgetLimit.Amount' --output text) USD"
echo "spend so far this month (usage at normal prices, as the budget sees it): $(aws budgets describe-budget --account-id "$ACCOUNT" --budget-name "$BUDGET" --query 'Budget.CalculatedSpend.ActualSpend.Amount' --output text) USD"

echo
echo "== 1. Before: can the pipeline push images?"
BEFORE=$(verdicts); echo "image-push actions: $BEFORE"

ACTION_ID=$(aws budgets describe-budget-actions-for-budget --account-id "$ACCOUNT" --budget-name "$BUDGET" --query 'Actions[0].ActionId' --output text)

echo
echo "== 2. Firing the guard by hand"
T0=$(date +%s)
aws budgets execute-budget-action --account-id "$ACCOUNT" --budget-name "$BUDGET" --action-id "$ACTION_ID" --execution-type APPLY_ACTION >/dev/null
SEC_BLOCK=""
for _ in $(seq 1 60); do
  if [ "$(attached)" = "1" ]; then SEC_BLOCK=$(( $(date +%s) - T0 )); break; fi
  sleep 5
done
[ -n "$SEC_BLOCK" ] && echo "deny policy attached to the pipeline role $SEC_BLOCK s after the action was fired" || echo "deny policy not attached within 5 minutes"

echo
echo "== 3. After: can the pipeline push images?"
sleep 10
AFTER=$(verdicts); echo "image-push actions: $AFTER"

echo
echo "== 4. Reversing the action"
T1=$(date +%s)
aws budgets execute-budget-action --account-id "$ACCOUNT" --budget-name "$BUDGET" --action-id "$ACTION_ID" --execution-type REVERSE_ACTION >/dev/null
SEC_BACK=""
for _ in $(seq 1 60); do
  if [ "$(attached)" = "0" ]; then SEC_BACK=$(( $(date +%s) - T1 )); break; fi
  sleep 5
done
sleep 10
RESTORED=$(verdicts)
[ -n "$SEC_BACK" ] && echo "deny policy removed $SEC_BACK s after the reverse action" || echo "deny policy still attached after 5 minutes"
echo "image-push actions: $RESTORED"

echo
echo "== Summary"
echo "Before: $BEFORE"
echo "Guard fired: block applied in ${SEC_BLOCK:-not seen} s; after: $AFTER"
echo "Reversed: removed in ${SEC_BACK:-not seen} s; after: $RESTORED"
