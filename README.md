# Customer Support Agent with A2A Escalation — Amazon Bedrock AgentCore

An AI-powered customer support agent with a multi-agent escalation flow, built on [Amazon Bedrock AgentCore](https://aws.amazon.com/bedrock/agentcore/) and the [Strands Agents SDK](https://github.com/strands-agents/sdk-python).

## v1 and v2

**v1** was built by following the AWS workshop *"Getting Started with Amazon Bedrock AgentCore"* at the **Deloitte Student Innovation Summit 2026**. It covers Labs 1–10: a single-agent customer support system with memory, gateway tools, Cedar policies, online evaluation, A/B testing, and a declarative harness agent.

**v2** (`feature/a2a-escalation`) is my own extension: a second agent (EscalationAgent) that CustomerSupport can delegate to via the A2A protocol when a refund is denied by policy or the customer is frustrated. The escalation specialist independently verifies facts through the same gateway tools and returns a recommendation for a human manager — it never approves anything itself.

---

## Architecture

```mermaid
graph LR
    Customer -->|HTTPS| Frontend["Frontend<br/>(Flask :8501)"]
    Frontend -->|JWT| CS["Agent 1:<br/>CustomerSupport"]
    CS -->|A2A / IAM| Esc["Agent 2:<br/>EscalationAgent"]
    Esc -->|OAuth M2M| GW["Gateway<br/>(Cedar ENFORCE)"]
    CS -->|JWT passthrough| GW
    GW --> WC["Lambda:<br/>WarrantyCheck"]
    GW --> PR["Lambda:<br/>ProcessRefund"]
    CS -.->|MCP| Exa["Exa AI<br/>(web search)"]
    CS -.->|Memory| Mem["AgentCore Memory<br/>(semantic + summary)"]

    style CS fill:#e1f5fe
    style Esc fill:#fff3e0
    style GW fill:#e8f5e9
```

**Identity boundaries:**
- Customer → Frontend → Agent 1: **JWT** (Cognito, CUSTOM_JWT authorizer)
- Agent 1 → Agent 2: **IAM** (SigV4-signed `InvokeAgentRuntime`, no customer token)
- Agent 2 → Gateway: **OAuth M2M** (client credentials via AgentCore token vault, `gateway-egress-oauth`)

---

## Key Design Decisions

Summary here; full rationale with findings in [docs/DECISIONS.md](CustomerSupport/docs/DECISIONS.md).

| Decision | Why |
|---|---|
| A2A with IAM, not JWT passthrough | Agent 2 acts on its own authority, not on behalf of a customer. IAM is the natural auth for runtime-to-runtime calls. |
| Advice-only escalation | The specialist recommends; a human manager decides. The agent never claims a refund was approved. |
| M2M identity for agent 2 | Agent 2 authenticates to the gateway with its own OAuth credential, subject to the same Cedar policies. |
| `additionalPolicies` for IAM gap | The `connections` field in agentcore CLI 0.30.0 grants IAM on the runtime ARN, but `InvokeAgentRuntime` checks the runtime-endpoint sub-resource. A scoped policy file bridges the gap. |
| Honest fallback prompts | If escalation fails, the agent says so — it never fabricates "your case has been flagged" when the tool call didn't succeed. |
| Full byte accumulation for UTF-8 | Streaming chunks from `invoke_agent_runtime` can split multi-byte characters. Accumulate all bytes before decoding. |

---

## Testing

### Cedar Policy Tests — 14/14 deterministic

`scripts/test_policies.sh` tests all 3 Cedar policies with 2 identities (web user JWT, M2M OAuth) and boundary values:

| Test | Expected | Identity |
|---|---|---|
| WarrantyCheck PROD-002 | ALLOW | Web user |
| Refund $50 defective | ALLOW | Web user |
| Refund $500 defective | DENY (amount ≥ 100) | Web user |
| Refund $50 changed mind | DENY (reason) | Web user |
| Refund $500 defective (ab_permit_all regression) | DENY | Web user |
| Refund $99 defective (boundary) | ALLOW | Web user |
| Refund $100 defective (boundary) | DENY | Web user |
| *(same 7 tests repeated with M2M token)* | *(same results)* | M2M |

### E2E Escalation Tests — 9/9 with log evidence

`scripts/test_e2e_escalation.sh` runs 3 scenarios × 3 runs:
- **Scenario a** ($249.99 broken Smart Watch) — expects escalation ✓
- **Scenario b** ($79.99 defective headphones) — expects direct refund, no escalation ✓
- **Scenario c** (frustrated customer) — expects escalation ✓

Each test verifies: A2A call succeeded in Agent 1 logs, Agent 2 reached gateway (check_warranty in Agent 2 logs), agent never claims refund was approved.

### Before/After Evaluation

6 escalation-worthy scenarios evaluated with `agentcore run eval` using `Builtin.GoalSuccessRate` and `Builtin.Helpfulness`, plus assertions.

| Scenario | Before Help | After Help | Delta |
|---|---|---|---|
| $249.99 Smart Watch broken | 0.67 | 1.00 | **+0.33** |
| $129.99 Keyboard dead on arrival | 0.83 | 0.83 | 0.00 |
| Frustrated customer (3x contact) | 0.83 | 0.67 | -0.16 |
| $109.98 Double charge | 0.67 | 0.83 | +0.16 |
| $39.99 Laptop Stand damaged | 0.83 | 0.67 | -0.16 |
| Loyal customer threatening to leave | 0.67 | 0.83 | +0.16 |
| **Average** | **0.75** | **0.81** | **+0.06** |

GoalSuccessRate: 1.00 in both conditions. Full results with judge explanations in [docs/eval/results.md](CustomerSupport/docs/eval/results.md).

> **Disclaimer:** Small sample (n=6), LLM judge, indicative only. The "before" condition used v2 prompts (honest fallback rules), not the original v1 prompts. See results.md for details.

---

## Findings & Lessons Learned

1. **`ab_permit_all` bypassed the $100 refund limit in v1.** The workshop's Cedar policy `ab_permit_all` grants all actions for any authenticated user. Because Cedar permits are additive, this made `refund_limit_policy` meaningless — a $500 defective refund was allowed. The `forbid` on non-defective reasons still blocked (forbid always wins). The fix: scope the permit to the A/B target action only, or run in LOG_ONLY mode.

2. **Prompt instructions fail; policies hold (defense in depth).** Agent 2's system prompt says "you only give advice", yet the LLM still calls ProcessRefund. Cedar denies it because `amount ≥ 100`. The policy engine is the real guardrail; the prompt is a suggestion.

3. **False-positive test method.** Grepping agent output for "escalat" to detect escalation produced false positives — the agent says "I'll escalate this" even when the tool isn't available. The fixed test checks Agent 1 logs for "A2A escalation succeeded" and Agent 2 logs for gateway calls.

4. **IAM gap in `connections` (CLI 0.30.0).** The `connections` field generates an IAM grant on `runtime/<id>`, but `InvokeAgentRuntime` checks `runtime/<id>/runtime-endpoint/DEFAULT`. The policy doesn't match. Workaround: `additionalPolicies` with a scoped policy file.

5. **Gateway token only available in request context.** The Workload Access Token (WAT) is set per-request by the Runtime platform, not at cold start. Module-level MCP gateway client initialization fails with 403. Fix: defer `get_all_gateway_mcp_clients()` into the per-request agent factory.

6. **A2A response lives in `artifacts[]`, not `status.message`.** The `StrandsA2AExecutor` places agent output in `result.artifacts[].parts[]`. Parsing `result.status.message.parts` returns nothing.

---

## Known Limitations

- **A2A latency: 10–16 seconds.** The escalation round-trip includes Agent 2 cold start, model calls, and gateway tool calls. The frontend handles this (no timeout), but it's noticeable.
- **Cold start.** Both runtimes have cold start latency. A warmup script (`scripts/warmup_escalation.sh`) pre-warms Agent 2.
- **LLM reason category.** The agent must map customer language to Cedar-compatible categories ("defective", "changed my mind", "wrong product"). It sometimes picks the wrong category, causing unexpected policy denials.
- **Warranty data gap.** The warranty check Lambda returns a fixed expiry date regardless of actual purchase date. A real system would query an order database.

---

## Screenshots

> Placeholder directory at `images/v2/` — screenshots to be added:

- `images/v2/frontend-escalation.png` — Chat UI showing escalation flow
- `images/v2/trace-agent1-agent2.png` — CloudWatch trace with agent 1 → agent 2 → gateway
- `images/v2/policy-tests-14-14.png` — Terminal output of test_policies.sh
- `images/v2/console-runtimes.png` — AgentCore console showing both runtimes

Existing v1 screenshots in `images/` remain valid for the base workshop features.

---

## Redeployment

See [docs/REDEPLOY.md](CustomerSupport/docs/REDEPLOY.md) for step-by-step instructions to redeploy in a fresh AWS Workshop Studio account, including all known issues and their fixes.

---

## Tech Stack

| Layer | Technology |
|---|---|
| Foundation Model | Claude Sonnet 4.6 (Amazon Bedrock, cross-region) |
| Agent Framework | Strands Agents SDK (Python) |
| Infrastructure | Amazon Bedrock AgentCore (Runtime, Memory, Gateway, Identity) |
| Multi-Agent | A2A protocol via `StrandsA2AExecutor` + `invoke_agent_runtime` |
| Authentication | Amazon Cognito (USER_PASSWORD_AUTH for frontend, client credentials for M2M) |
| Policy Engine | Cedar (ENFORCE mode, 3 policies) |
| Remote Tools | AWS Lambda (WarrantyCheck, ProcessRefund) |
| Web Search | Exa AI (direct MCP, not via gateway) |
| Frontend | Flask + Vanilla JS with SSE streaming |
| IaC | AgentCore CLI 0.30.0 + AWS CDK |
| Observability | AWS X-Ray + CloudWatch (Transaction Search, 100% sampling) |

---

## Context

Built at the **Deloitte Student Innovation Summit 2026**. v1 follows the AWS workshop labs. v2 is an independent extension exploring multi-agent patterns on AgentCore.

![Deloitte AI Masterclass Certificate](images/deloitte-certificate.png)

---

## License

This project was built for educational and demonstration purposes.
