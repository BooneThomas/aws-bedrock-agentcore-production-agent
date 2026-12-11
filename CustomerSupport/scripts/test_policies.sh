#!/usr/bin/env bash
set -euo pipefail

# Deterministic policy test suite for Cedar gateway policies.
# Calls ProcessRefund and WarrantyCheck directly via MCP tools/call,
# bypassing the LLM. Exit code != 0 on any unexpected result.

GATEWAY_URL="https://customersupport-my-gateway-secure-sfwuytjnzl.gateway.bedrock-agentcore.us-east-1.amazonaws.com/mcp"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
FAILURES=0
TOTAL=0

get_token() {
    local identity_name="${1:-gateway-egress-oauth}"
    ~/.local/bin/agentcore fetch access \
        --name CustomerSupport --type agent \
        --identity-name "$identity_name" --json 2>/dev/null \
        | python3 -c "import json,sys; print(json.load(sys.stdin)['token'])"
}

call_tool() {
    local token="$1" tool_name="$2" args="$3"
    curl -s -X POST "$GATEWAY_URL" \
        -H "Content-Type: application/json" \
        -H "Authorization: Bearer $token" \
        -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"$tool_name\",\"arguments\":$args}}"
}

check_result() {
    local label="$1" expected="$2" response="$3"
    TOTAL=$((TOTAL + 1))

    local is_error
    is_error=$(echo "$response" | python3 -c "
import json, sys
d = json.load(sys.stdin)
if 'error' in d:
    print('DENY')
elif d.get('result', {}).get('isError', False):
    print('DENY')
else:
    print('ALLOW')
" 2>/dev/null || echo "PARSE_ERROR")

    if [ "$is_error" = "$expected" ]; then
        echo "  PASS  $label (expected=$expected, got=$is_error)"
    else
        echo "  FAIL  $label (expected=$expected, got=$is_error)"
        echo "        Response: $(echo "$response" | python3 -c "import json,sys; print(json.dumps(json.load(sys.stdin), indent=2))" 2>/dev/null || echo "$response")"
        FAILURES=$((FAILURES + 1))
    fi
}

run_suite() {
    local token_label="$1" token="$2"

    echo ""
    echo "===== Policy tests with $token_label token ====="
    echo ""

    # 1. Warranty PROD-002 -> ALLOW
    resp=$(call_tool "$token" "WarrantyCheck___check_warranty" '{"product_id":"PROD-002"}')
    check_result "warranty PROD-002" "ALLOW" "$resp"

    # 2. Refund $50, "defective item" -> ALLOW (amount < 100 AND reason contains defective)
    resp=$(call_tool "$token" "ProcessRefund___process_refund" '{"order_id":"ORD-P1","amount":50,"reason":"defective item"}')
    check_result "refund 50 defective" "ALLOW" "$resp"

    # 3. Refund $500, "full refund" -> DENY (amount >= 100)
    resp=$(call_tool "$token" "ProcessRefund___process_refund" '{"order_id":"ORD-P2","amount":500,"reason":"full refund"}')
    check_result "refund 500 full refund" "DENY" "$resp"

    # 4. Refund $50, "changed my mind" -> DENY (reason does not contain defective)
    resp=$(call_tool "$token" "ProcessRefund___process_refund" '{"order_id":"ORD-P3","amount":50,"reason":"changed my mind"}')
    check_result "refund 50 changed my mind" "DENY" "$resp"

    # 5. Refund $500, "defective item" -> DENY (amount >= 100, even though reason matches)
    resp=$(call_tool "$token" "ProcessRefund___process_refund" '{"order_id":"ORD-P4","amount":500,"reason":"defective item"}')
    check_result "refund 500 defective (ab_permit_all regression)" "DENY" "$resp"

    # 6. Refund $99, "defective" -> ALLOW (boundary: amount < 100)
    resp=$(call_tool "$token" "ProcessRefund___process_refund" '{"order_id":"ORD-P5","amount":99,"reason":"defective"}')
    check_result "refund 99 defective (boundary)" "ALLOW" "$resp"

    # 7. Refund $100, "defective" -> DENY (boundary: amount NOT < 100)
    resp=$(call_tool "$token" "ProcessRefund___process_refund" '{"order_id":"ORD-P6","amount":100,"reason":"defective"}')
    check_result "refund 100 defective (boundary)" "DENY" "$resp"
}

echo "Fetching Cognito M2M token (gateway-egress-oauth, used by agent 1 at runtime)..."
M2M_TOKEN=$(get_token "gateway-egress-oauth")
echo "Token acquired (length: ${#M2M_TOKEN})"
run_suite "Agent 1 M2M (gateway-egress-oauth)" "$M2M_TOKEN"

# Agent 2 uses the same gateway-egress-oauth credential (same Cognito client).
# Fetch a second token to prove identity doesn't affect policy results.
echo ""
echo "Fetching second M2M token (agent 2 identity — same OAuth credential)..."
M2M_TOKEN_2=$(get_token "gateway-egress-oauth")
echo "Token acquired (length: ${#M2M_TOKEN_2})"
run_suite "Agent 2 M2M (same credential)" "$M2M_TOKEN_2"

echo ""
echo "===== Summary ====="
echo "Total: $TOTAL  Passed: $((TOTAL - FAILURES))  Failed: $FAILURES"

if [ "$FAILURES" -gt 0 ]; then
    echo "RESULT: FAIL"
    exit 1
else
    echo "RESULT: ALL PASS"
    exit 0
fi
