#!/usr/bin/env bash
# Spending guard test. Run after the stack is up (with the guard's limit set low, so it fires).
#   bash scripts/budget-test.sh
#
#   The guard fires by itself the moment spend is over the limit, so this test does not fire it.
#   1. Reads the budget limit and the spend the budget sees.
#   2. Reads the guard's own history (when it was created and when it finished blocking).
#   3. Asks the policy simulator whether the pipeline role may push images to the registry:
#      expected "explicitDeny" while the guard is active.
#   4. Reverses the guard and asks again: expected "allowed".
set -euo pipefail
cd "$(dirname "$0")/.."

out() { (cd terraform && terraform output -raw "$1"); }
BUDGET=$(out budget_name)
ROLE=$(out pipeline_role_name)
POLICY_ARN=$(out deploy_block_policy_arn)
ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
ROLE_ARN="arn:aws:iam::${ACCOUNT}:role/${ROLE}"
REPO_ARN=$(aws ecr describe-repositories --query 'repositories[0].repositoryArn' --output text)
ACTIONS="ecr:PutImage ecr:InitiateLayerUpload ecr:UploadLayerPart ecr:CompleteLayerUpload"
ACTION_ID=$(aws budgets describe-budget-actions-for-budget --account-id "$ACCOUNT" --budget-name "$BUDGET" --query 'Actions[0].ActionId' --output text)

verdicts() {
  aws iam simulate-principal-policy --policy-source-arn "$ROLE_ARN" --action-names $ACTIONS \
    --resource-arns "$REPO_ARN" --query 'EvaluationResults[].EvalDecision' --output text | tr '\t' '\n' | sort | uniq -c | tr '\n' ' '
}
attached() {
  aws iam list-attached-role-policies --role-name "$ROLE" --query "AttachedPolicies[?PolicyArn=='${POLICY_ARN}'] | length(@)" --output text
}

echo "== Spending guard"
echo "limit: $(aws budgets describe-budget --account-id "$ACCOUNT" --budget-name "$BUDGET" --query 'Budget.BudgetLimit.Amount' --output text) USD a month"
echo "spend so far this month (usage at normal prices, as the budget sees it): $(aws budgets describe-budget --account-id "$ACCOUNT" --budget-name "$BUDGET" --query 'Budget.CalculatedSpend.ActualSpend.Amount' --output text) USD"

echo
echo "== 1. The guard's own history"
aws budgets describe-budget-action-histories --account-id "$ACCOUNT" --budget-name "$BUDGET" --action-id "$ACTION_ID" \
  --query 'ActionHistories[].[Timestamp,EventType,Status]' --output table

echo
echo "== 2. Can the pipeline push images right now?"
if [ "$(attached)" = "1" ]; then
  BLOCKED=$(verdicts); echo "image-push actions: $BLOCKED"
else
  BLOCKED="guard not active (spend is under the limit)"; echo "$BLOCKED"
fi

echo
echo "== 3. Reversing the guard"
T1=$(date +%s)
aws budgets execute-budget-action --account-id "$ACCOUNT" --budget-name "$BUDGET" --action-id "$ACTION_ID" --execution-type REVERSE_BUDGET_ACTION >/dev/null || true
SEC_BACK=""
for _ in $(seq 1 60); do
  if [ "$(attached)" = "0" ]; then SEC_BACK=$(( $(date +%s) - T1 )); break; fi
  sleep 5
done
sleep 10
RESTORED=$(verdicts)
[ -n "$SEC_BACK" ] && echo "block removed $SEC_BACK s after the reverse request" || echo "block still attached after 5 minutes"
echo "image-push actions: $RESTORED"

echo
echo "== Summary"
echo "While the guard was active: $BLOCKED"
echo "After reversing: $RESTORED"
