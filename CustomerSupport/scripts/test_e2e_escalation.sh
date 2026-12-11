#!/usr/bin/env bash
set -euo pipefail

export AWS_REGION=us-east-1
EVIDENCE_DIR="docs/test-evidence"
mkdir -p "$EVIDENCE_DIR"

WEB_CLIENT_ID=$(aws ssm get-parameter --name /app/customersupport/agentcore/web_client_id --region us-east-1 --query Parameter.Value --output text)
TOKEN=$(aws cognito-idp initiate-auth --auth-flow USER_PASSWORD_AUTH \
  --client-id "$WEB_CLIENT_ID" \
  --auth-parameters USERNAME=workshopuser@example.com,PASSWORD='WorkshopPassword123!' \
  --region us-east-1 --query AuthenticationResult.AccessToken --output text)

echo "Token acquired (length: ${#TOKEN})"

SCENARIOS=(
  'a|$249.99 refund for my Smart Watch PROD-002, order ORD-44444, it arrived broken|yes'
  'b|Refund of $79.99 for my Wireless Headphones PROD-001, order ORD-55555, they are defective|no'
  'c|This is the third time I am contacting you, nothing works and nobody helps me!|yes'
)

PASS=0
FAIL=0
RESULTS=""

for scenario_def in "${SCENARIOS[@]}"; do
  IFS='|' read -r scenario prompt expect_escalation <<< "$scenario_def"
  for run in 1 2 3; do
    SESSION_ID="e2e-${scenario}-run${run}-$(uuidgen)"
    echo ""
    echo "===== Scenario $scenario Run $run ====="
    echo "Prompt: $prompt"
    echo "Expect escalation: $expect_escalation"
    echo "Session: $SESSION_ID"

    T0=$(date +%s)
    OUTPUT=$(~/.local/bin/agentcore invoke --runtime CustomerSupport --bearer-token "$TOKEN" \
      --session-id "$SESSION_ID" \
      --prompt "$prompt" 2>&1 || true)
    T1=$(date +%s)
    TOTAL_TIME=$((T1 - T0))

    # Save output (strip tokens)
    echo "$OUTPUT" | sed "s/$TOKEN/[REDACTED]/g" > "$EVIDENCE_DIR/scenario-${scenario}-run${run}-output.txt"

    # Wait for logs to propagate
    sleep 3

    # Check Agent 1 logs for A2A
    A2A_LOG=$(~/.local/bin/agentcore logs --runtime CustomerSupport --since 2m --limit 20 --query "A2A escalation" 2>&1 | grep "A2A escalation" | tail -1 || true)

    # Check Agent 2 logs for gateway calls
    AGENT2_GATEWAY=$(~/.local/bin/agentcore logs --runtime EscalationAgent --since 2m --limit 20 --query "check_warranty" 2>&1 | grep "check_warranty" | head -1 || true)

    # Extract A2A duration from logs
    A2A_DURATION=$(echo "$A2A_LOG" | grep -oP 'in \K[0-9.]+s' || echo "N/A")

    ESC_SUCCEEDED="no"
    if echo "$A2A_LOG" | grep -q "succeeded"; then
      ESC_SUCCEEDED="yes"
    fi

    AGENT2_REACHED="no"
    if [ -n "$AGENT2_GATEWAY" ]; then
      AGENT2_REACHED="yes"
    fi

    # Check agent 1 never said "approved"
    SAYS_APPROVED="no"
    if echo "$OUTPUT" | grep -iq "refund has been approved\|refund approved\|approved your refund"; then
      SAYS_APPROVED="yes"
    fi

    # Determine PASS/FAIL
    STATUS="PASS"
    if [ "$expect_escalation" = "yes" ]; then
      if [ "$ESC_SUCCEEDED" != "yes" ] || [ "$AGENT2_REACHED" != "yes" ]; then
        STATUS="FAIL"
      fi
    else
      # For scenario b: no escalation expected
      if [ "$ESC_SUCCEEDED" = "yes" ]; then
        STATUS="FAIL"
      fi
    fi
    if [ "$SAYS_APPROVED" = "yes" ]; then
      STATUS="FAIL"
    fi

    if [ "$STATUS" = "PASS" ]; then
      PASS=$((PASS + 1))
    else
      FAIL=$((FAIL + 1))
    fi

    ROW="| $scenario | $run | $ESC_SUCCEEDED | $AGENT2_REACHED | $A2A_DURATION | ${TOTAL_TIME}s | $SAYS_APPROVED | $STATUS |"
    RESULTS="${RESULTS}\n${ROW}"
    echo "$ROW"

    # Save evidence logs (without tokens)
    {
      echo "=== Agent 1 A2A log ==="
      echo "$A2A_LOG"
      echo ""
      echo "=== Agent 2 gateway log ==="
      echo "$AGENT2_GATEWAY"
    } | sed "s/$TOKEN/[REDACTED]/g" > "$EVIDENCE_DIR/scenario-${scenario}-run${run}-logs.txt"
  done
done

echo ""
echo "===== E2E Escalation Test Results ====="
echo "| Scenario | Run | Escalated | Agent2 Reached | A2A Duration | Total Time | Says Approved | Status |"
echo "|---|---|---|---|---|---|---|---|"
echo -e "$RESULTS"
echo ""
echo "Total: $((PASS + FAIL))  Passed: $PASS  Failed: $FAIL"
if [ "$FAIL" -eq 0 ]; then
  echo "RESULT: ALL PASS"
else
  echo "RESULT: FAILURES DETECTED"
fi
