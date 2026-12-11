#!/usr/bin/env bash
set -euo pipefail

# Warm up EscalationAgent by invoking it once via A2A.
# Run this before a demo or recording to avoid cold-start delays.
#
# Usage: ./scripts/warmup_escalation.sh

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
cd "$PROJECT_DIR"

ESCALATION_ARN="arn:aws:bedrock-agentcore:us-east-1:236572658754:runtime/CustomerSupport_EscalationAgent-57VGc0Fy6V"

echo "Warming up EscalationAgent..."
echo "Runtime: $ESCALATION_ARN"
echo ""

START=$(date +%s%N)
RESPONSE=$(~/.local/bin/agentcore invoke \
    --runtime EscalationAgent \
    --session-id "warmup-$(uuidgen)" \
    --prompt "WARMUP: Reply with 'ready' and nothing else." \
    2>&1) || true
END=$(date +%s%N)

ELAPSED_MS=$(( (END - START) / 1000000 ))
echo ""
echo "Response: $(echo "$RESPONSE" | grep -v "^�" | grep -v "^Session:" | grep -v "^To resume:" | grep -v "^Log:" | grep -v "^Update" | head -5)"
echo "Duration: ${ELAPSED_MS}ms"

if echo "$RESPONSE" | grep -qi "ready\|recommendation\|escalation"; then
    echo "Status: WARM"
    exit 0
else
    echo "Status: May need another invocation to fully warm up"
    exit 1
fi
