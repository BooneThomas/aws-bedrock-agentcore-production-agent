# A2A Escalation Agent — Design Decisions

## Context

CustomerSupport (agent 1) handles e-commerce support via an HTTP runtime with
CUSTOM_JWT auth, a Cedar policy engine (ENFORCE), and gateway tools (WarrantyCheck,
ProcessRefund). Some cases — like a refund denied by policy — need human-level
judgment that the main agent shouldn't perform autonomously.

**Goal:** Add an EscalationAgent (agent 2) that CustomerSupport can delegate to.
Agent 2 investigates the case and returns a structured recommendation
(approve / deny / escalate-to-human) with reasoning.

---

## Research Findings (Step 0)

### a. CLI & Protocol Support

- `agentcore add agent --protocol A2A` is supported in CLI 0.30.0.
- The schema defines `ProtocolMode = 'HTTP' | 'MCP' | 'A2A' | 'AGUI'`.
- An A2A runtime listens on port **9000** (contract-fixed, not negotiable).

### b. Harness Export

- `agentcore export harness --name <name>` converts a harness into a Strands
  Python agent under `app/<name>/`. After export, read `EXPORT_NOTES.md`.
- For A2A, the exported code uses `serve_a2a()` from
  `bedrock_agentcore.runtime.a2a` instead of the HTTP `BedrockAgentCoreApp`.

### c. Package Support (strands-agents 1.61.1 + bedrock_agentcore 1.24.1)

| Component | Location | Purpose |
|---|---|---|
| `A2AAgent` | `strands.agent.a2a_agent` | Client-side: invoke a remote A2A agent |
| `make_a2a_client()` | `strands.vended_tools.a2a_client` | Factory: creates a tool that an LLM can call to reach A2A endpoints |
| `serve_a2a()` | `bedrock_agentcore.runtime.a2a` | Server-side: Starlette app on port 9000 with `/ping` health check |
| `BedrockCallContextBuilder` | `bedrock_agentcore.runtime.a2a` | Extracts Bedrock headers (Authorization, session, baggage) into context |
| `build_runtime_url()` | `bedrock_agentcore.runtime.a2a` | Builds the invocation URL from an agent ARN |

**Key detail:** `make_a2a_client()` accepts `allowed_endpoints` as
`str | tuple[str, ClientConfig]` — each endpoint can carry its own
`ClientConfig` for authentication (bearer token, SigV4, OAuth).

### d. Auth: Why IAM and Not CUSTOM_JWT

The schema's `RuntimeAuthorizerType` applies to **all** protocols:
`'AWS_IAM' | 'CUSTOM_JWT'`. Both work for A2A. The design principle:

> **Customer-facing = JWT, internal agent-to-agent = IAM (service-to-service).**

| Aspect | CUSTOM_JWT | AWS_IAM (chosen) |
|---|---|---|
| Who authenticates | End-user (customer's JWT) | Service (execution role SigV4) |
| Use case | External callers, identity-aware policies | Internal service-to-service calls |
| Token plumbing | Agent 1 must extract and forward the bearer token | None — SigV4 is automatic |
| Cedar policies on agent 2 | Could scope by customer identity | Not applicable (no gateway on agent 2) |
| Customer identity in agent 2 | Available in JWT claims | Passed in message text if needed |

**Decision: AWS_IAM.** EscalationAgent is an internal specialist — it analyses
cases and returns recommendations. It doesn't call the gateway, doesn't need
customer-scoped policies, and doesn't interact with the customer directly.
Agent 1 passes all relevant case details (order ID, amount, reason, context)
in the message text.

**Trade-off acknowledged:** If agent 2 were to call the gateway
(`WarrantyCheck`, `ProcessRefund`) in the future, it would use the M2M
credential (`gateway-egress-oauth`) with CLIENT_CREDENTIALS grant. The gateway
would see the M2M identity, not the customer's — so Cedar policies based on
the customer's OAuthUser principal wouldn't apply. For the current
analysis-only scope, this doesn't matter.

### d2. IAM Permission: `connections` (declarative)

CustomerSupport's execution role needs `bedrock-agentcore:InvokeAgentRuntime`
on EscalationAgent's ARN. The CDK doesn't auto-wire runtime-to-runtime invoke
within a project.

**Solution:** The `connections` field on a runtime in `agentcore.json`:

```json
{
  "name": "CustomerSupport",
  "connections": [
    {
      "to": { "type": "runtime", "arn": "<EscalationAgent-runtime-ARN>" }
    }
  ]
}
```

This is fully declarative (no manual IAM changes). The CDK construct:
1. Grants `InvokeAgentRuntime` + `InvokeAgentRuntimeForUser` on the ARN
2. Injects env var `RUNTIME_<token>_ARN` into CustomerSupport's runtime

**Two-phase deploy required** (like the gateway ARN in Cedar policies):
- Phase 1: Deploy EscalationAgent → get runtime ARN from stack outputs
- Phase 2: Add `connections` on CustomerSupport → redeploy

This also solves the runtime-ARN-at-startup problem: the env var is
injected by CDK, so `main.py` reads `os.environ['RUNTIME_<token>_ARN']`
instead of hardcoding.

### e. Fallback: httpRuntime Target Behind Gateway

Instead of native A2A, agent 2 could be an HTTP runtime exposed as an
`httpRuntime` target on `my-gateway-secure` (like `customer-support-ab` in
Lab 9). Agent 1 would call it through the gateway as a tool.

| Aspect | Native A2A | Gateway httpRuntime |
|---|---|---|
| Protocol | A2A (JSON-RPC on port 9000) | HTTP (port 8080), accessed via gateway MCP |
| Auth | Standalone (IAM or JWT) | Inherits gateway auth (CUSTOM_JWT + Cedar) |
| Cedar policies | Not covered by gateway policies | Gateway policies apply to tool calls |
| Discovery | Agent card at `/.well-known/agent.json` | Automatic via gateway target |
| Agent 1 code change | Add `make_a2a_client()` tool | None (gateway tool already exists) |
| New resource | 1 runtime (A2A) | 1 runtime (HTTP) + 1 gateway target + Cedar permit |
| Workshop value | Demonstrates A2A protocol (new concept) | Reuses existing gateway pattern (Lab 9) |

**Recommendation:** Use **native A2A**. The whole point of this feature is to
learn the A2A protocol. The gateway-httpRuntime pattern is Lab 9 (already done).

---

## Recommended Architecture

```
┌─────────────────────┐         A2A (port 9000)         ┌─────────────────────┐
│  CustomerSupport     │  ── escalate_to_specialist ──▶  │  EscalationAgent    │
│  (HTTP, CUSTOM_JWT)  │         SigV4 auth              │  (A2A, AWS_IAM)     │
│  port 8080           │                                 │  port 9000          │
└─────────────────────┘                                  └─────────────────────┘
      │                                                        │
      │ gateway MCP                                            │ gateway MCP
      ▼                                                        ▼
  my-gateway-secure ◄──────────────────────────────────────────┘
  (WarrantyCheck, ProcessRefund)
  Cedar policies: ENFORCE
  OAuth outbound: gateway-egress-oauth (M2M)
```

**Why agent 2 has gateway tools (verification + governance):**

1. **Independent verification.** Agent 2 must check facts itself — the
   front-line agent may have made mistakes (e.g., claiming warranty is active
   when it's actually expired). Trusting unverified summaries defeats the
   purpose of escalation.
2. **Governance.** Agent 2 is bound by the same Cedar policies as agent 1.
   If it tries to process a refund >= $100, the policy engine denies it.
   This proves the policies work across agents, not just on the front-line.
3. **M2M identity trade-off.** Agent 2 authenticates to the gateway with the
   M2M credential (`gateway-egress-oauth`, CLIENT_CREDENTIALS grant). The
   gateway sees the M2M identity, not the original customer. Cedar policies
   based on `AgentCore::OAuthUser` still apply (the M2M client is an
   OAuthUser), but customer-specific identity scoping is not available.
   For the analysis-only scope this is acceptable.

### Decision Rules (simplified)

Agent 2 is advisory only — it never approves or processes anything.

| Decision | Meaning |
|---|---|
| `APPROVE_WITH_MANAGER_APPROVAL` | Legitimate case, but requires human sign-off |
| `STORE_CREDIT` | Some merit, but full refund not warranted |
| `REPLACEMENT` | Product defective + under warranty → standard swap |
| `DENY` | No policy basis after verification |
| `NEED_MORE_INFO` | Case incomplete or contradicts tool results |

Prompt rule: "Never state or imply that a refund has been approved or
processed. Your output is a recommendation for a human manager."

### Finding: Defense in Depth (Step 1 testing)

In tests a and b, agent 2 attempted to call `ProcessRefund` via the gateway
despite the system prompt saying "You only give advice" and "Never state or
imply that a refund has been approved or processed." The Cedar policy engine
blocked both calls (`refund_limit_policy`: amount >= $100 denied).

**Lesson:** Prompt instructions are not a guarantee. An LLM may still attempt
tool calls that violate its instructions — especially when the case summary
mentions a refund amount and the tool is available. The Cedar policy engine
is the enforcement layer; the prompt is a soft guide.

This is **defense in depth**: the prompt reduces unnecessary tool calls, but
the policy engine is the hard boundary. Both layers are needed:
- Without the prompt, every escalation would trigger a ProcessRefund attempt
  (wasting a gateway call that will be denied anyway).
- Without the policy, a prompt-only restriction could be bypassed by prompt
  injection or model drift.

### Naming: Harness → Export

`agentcore export harness` defaults the runtime name to `<harnessName>Agent`.
To avoid `EscalationAgentAgent`, we name the harness **`Escalation`** so the
exported runtime becomes **`EscalationAgent`**.

| Phase | Resource name | Type |
|---|---|---|
| Step 1 (prototype) | `Escalation` | Harness (managed runtime) |
| Step 2 (export) | `EscalationAgent` | Code runtime (A2A protocol) |

### What Changes

| Resource | Action | Details |
|---|---|---|
| `agentcore.json` → `harnesses[]` | **Add** | `Escalation` harness registration (Step 1) |
| `app/Escalation/` | **Create** | Harness config (Step 1) |
| `agentcore.json` → `runtimes[]` | **Add** | `EscalationAgent`, protocol `A2A`, auth `AWS_IAM` (Step 2) |
| `app/EscalationAgent/` | **Create** | Exported code from harness (Step 2) |
| `agentcore.json` → CustomerSupport `connections[]` | **Add** | Runtime connection to EscalationAgent ARN (Step 2) |
| `app/CustomerSupport/main.py` | **Modify** | Add `escalate_to_specialist` @tool (Step 2) |

### What Does NOT Change

- Existing CustomerSupport runtime, gateway, Cedar policies, credentials,
  memory, online eval — all untouched.
- No new gateway targets or policies needed — agent 2 reuses the same
  gateway (`my-gateway-secure`) and is governed by the same Cedar policies.

### Risks

| Risk | Mitigation |
|---|---|
| A2A cold start delay (agent 2 not warm) | Test cold start timing; agent 1's `escalate_to_specialist` has a timeout with honest error message |
| `a2a-sdk` not installed in CustomerSupport venv | Add `bedrock-agentcore[a2a]` to requirements |
| Agent 1 needs the runtime URL/ARN of agent 2 at startup | CDK injects `RUNTIME_<token>_ARN` via `connections`; `build_runtime_url()` derives the URL |
| IAM auth = no customer identity in agent 2 | Pass case details in message text; agent 2 is analysis-only |
| CLI 0.30.0 may have A2A quirks | Validate + deploy incrementally, test before wiring to agent 1 |
| Agent fabricates contact info (e.g. support@ourstore.com) | System prompt: "NEVER invent contact details" |

---

## Implementation Plan

### Step 1 — Prototype (Harness)
1. Create harness `Escalation` with system prompt focused on escalation analysis
2. `agentcore add harness --name Escalation`
3. Deploy and test standalone via `agentcore invoke --harness Escalation`
4. Test 3 scenarios:
   - Policy denial → recommend exception approval
   - Repeated complaints → recommend human review
   - Simple question → recommend no escalation needed
5. STOP for approval

### Step 2 — Export + Wire
1. `agentcore export harness --name Escalation --target-agent-name EscalationAgent`
2. Read `EXPORT_NOTES.md` and complete any manual steps
3. Change protocol to A2A, auth to AWS_IAM in `agentcore.json`
4. Deploy EscalationAgent → get runtime ARN
5. Add `connections` on CustomerSupport with that ARN → redeploy
6. Add `escalate_to_specialist` @tool to `main.py` (custom tool, not generic
   `make_a2a_client`): `escalate_to_specialist(order_id, amount, reason, case_summary)`
   with timeout and honest error handling
7. Add prompt rule to agent 1: "Escalate when a refund is denied by policy or
   the customer is clearly frustrated. NEVER invent contact details."
8. End-to-end test: CustomerSupport escalates a denied refund to EscalationAgent
9. STOP for approval

---

## Uitleg in simpele woorden

1. EscalationAgent is een tweede agent die moeilijke klantenzaken beoordeelt en een aanbeveling geeft aan een menselijke manager — hij keurt nooit zelf iets goed.
2. Hij heeft dezelfde gateway-tools (WarrantyCheck, ProcessRefund) als de eerste agent, zodat hij feiten zelf kan verifiëren en niet blind vertrouwt op wat agent 1 zegt.
3. Dezelfde Cedar-policies gelden: een refund >= $100 wordt ook bij agent 2 geweigerd door de policy engine. Dat bewijst dat de governance werkt over meerdere agents.
4. Agent 2 logt in op de gateway met een machine-identiteit (M2M via OAuth), niet met de klant-token — dat is de bewuste afweging: intern = IAM, klantgericht = JWT.
5. De twee agents gaan straks via het A2A-protocol met elkaar praten; CustomerSupport krijgt een eigen `escalate_to_specialist`-tool om zaken door te sturen.
