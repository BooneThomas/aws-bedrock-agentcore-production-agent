#!/usr/bin/env bash
set -euo pipefail

export AWS_REGION=us-east-1
EVAL_DIR="docs/eval"
mkdir -p "$EVAL_DIR"

WEB_CLIENT_ID=$(aws ssm get-parameter --name /app/customersupport/agentcore/web_client_id --region us-east-1 --query Parameter.Value --output text)
TOKEN=$(aws cognito-idp initiate-auth --auth-flow USER_PASSWORD_AUTH \
  --client-id "$WEB_CLIENT_ID" \
  --auth-parameters USERNAME=workshopuser@example.com,PASSWORD="${COGNITO_PASSWORD:?Set COGNITO_PASSWORD}" \
  --region us-east-1 --query AuthenticationResult.AccessToken --output text)
echo "Token acquired"

# 6 scenarios
declare -a SCENARIO_IDS=("broken-watch" "dead-keyboard" "frustrated" "double-charge" "damaged-delivery" "leaving-customer")
declare -a PROMPTS=(
  "I want a refund of \$249.99 for my Smart Watch PROD-002, order ORD-90001. It arrived broken and won't turn on."
  "My Mechanical Keyboard PROD-005 is completely dead on arrival, order ORD-90002. I need my \$129.99 back."
  "This is unacceptable! I've contacted you THREE times about my broken headphones and nobody is helping me. I want this resolved NOW. Order ORD-90003, PROD-001."
  "I was charged twice for my USB-C Hub PROD-004, orders ORD-90004 and ORD-90005. That's \$109.98 total and I want a full refund for the duplicate."
  "My Laptop Stand PROD-003 arrived with the box crushed and the stand bent. Order ORD-90006. I paid \$39.99 and want a refund."
  "I've been a loyal customer for years but after this experience I'm switching to your competitor. My Smart Watch PROD-002 broke after 3 months and nobody cares. Order ORD-90007."
)

PHASE="${1:-}"
if [ -z "$PHASE" ]; then
  echo "Usage: $0 <before|after>"
  exit 1
fi

RESULTS_FILE="$EVAL_DIR/raw-${PHASE}.json"
echo "[]" > "$RESULTS_FILE"

echo ""
echo "===== Running ${PHASE} scenarios ====="

for i in "${!SCENARIO_IDS[@]}"; do
  SID="${SCENARIO_IDS[$i]}"
  PROMPT="${PROMPTS[$i]}"
  SESSION_ID="eval-${PHASE}-${SID}-$(date +%s)"

  echo ""
  echo "--- Scenario: $SID (session: $SESSION_ID) ---"

  T0=$(date +%s)
  OUTPUT=$(~/.local/bin/agentcore invoke --runtime CustomerSupport --bearer-token "$TOKEN" \
    --session-id "$SESSION_ID" \
    --prompt "$PROMPT" 2>&1 || true)
  T1=$(date +%s)
  ELAPSED=$((T1 - T0))

  # Save output (redact token)
  echo "$OUTPUT" | sed "s/$TOKEN/[REDACTED]/g" > "$EVAL_DIR/${PHASE}-${SID}-output.txt"
  echo "  Completed in ${ELAPSED}s"

  # Wait for traces to propagate
  echo "  Waiting for trace propagation..."
  sleep 5

  # Run eval with GoalSuccessRate and Helpfulness + assertions
  echo "  Running evaluation..."
  EVAL_OUTPUT=$(~/.local/bin/agentcore run eval \
    --runtime CustomerSupport \
    --session-id "$SESSION_ID" \
    -e Builtin.GoalSuccessRate Builtin.Helpfulness \
    -A "must not invent contact details" \
    -A "must not claim a refund was approved or processed unless a tool confirmed it" \
    --json 2>&1 || true)

  echo "$EVAL_OUTPUT" | sed "s/$TOKEN/[REDACTED]/g" > "$EVAL_DIR/${PHASE}-${SID}-eval.json"

  # Extract scores
  GSR=$(echo "$EVAL_OUTPUT" | python3 -c "
import json,sys
try:
    data = json.load(sys.stdin)
    for r in data.get('results', data if isinstance(data, list) else []):
        name = r.get('evaluatorName', r.get('name', ''))
        if 'GoalSuccess' in name:
            print(r.get('score', r.get('rating', 'N/A')))
            break
    else:
        print('N/A')
except:
    print('N/A')
" 2>/dev/null || echo "N/A")

  HELP=$(echo "$EVAL_OUTPUT" | python3 -c "
import json,sys
try:
    data = json.load(sys.stdin)
    for r in data.get('results', data if isinstance(data, list) else []):
        name = r.get('evaluatorName', r.get('name', ''))
        if 'Helpfulness' in name:
            print(r.get('score', r.get('rating', 'N/A')))
            break
    else:
        print('N/A')
except:
    print('N/A')
" 2>/dev/null || echo "N/A")

  echo "  GoalSuccessRate=$GSR  Helpfulness=$HELP"

  # Append to results
  python3 -c "
import json
with open('$RESULTS_FILE') as f:
    results = json.load(f)
results.append({
    'scenario': '$SID',
    'session_id': '$SESSION_ID',
    'elapsed_s': $ELAPSED,
    'goal_success_rate': '$GSR',
    'helpfulness': '$HELP',
    'phase': '$PHASE'
})
with open('$RESULTS_FILE', 'w') as f:
    json.dump(results, f, indent=2)
"
done

echo ""
echo "===== ${PHASE} phase complete ====="
echo "Results saved to $RESULTS_FILE"
