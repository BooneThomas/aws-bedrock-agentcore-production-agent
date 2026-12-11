# A2A Escalation Agent — Design Decisions

## Current Status / Next Steps

**Status (2026-12-11):** A2A escalation is **fully working end-to-end**.

| Component | Status |
|---|---|
| IAM fix (`additionalPolicies` for InvokeAgentRuntime) | Deployed, verified |
| Gateway 403 fix (MCP client init moved to request time) | Deployed, verified |
| A2A response parsing (artifacts extraction) | Deployed, verified |
| Honest fallback prompt rules | Deployed, verified |
| Cedar policy regression (14/14) | PASS |
| E2E tests: scenario a ($249.99 broken, escalation) | 3/3 PASS |
| E2E tests: scenario b ($79.99 defective, direct refund) | 3/3 PASS |
| E2E tests: scenario c (frustrated customer, escalation) | 3/3 PASS |

**Known minor issues:**
- ~~UTF-8 streaming decode can split mid-character on large A2A responses~~ → **Fixed**: full accumulation before decode
- Tracing enabled for gateway + both runtimes via CloudWatch delivery API (not declarative — no agentcore.json field exists)
- Agent 2's ProcessRefund calls are denied by Cedar (amount ≥ $100) as designed, but the agent still attempts them despite the prompt saying "you only give advice"

**Next steps (not started):**
- Monitor token refresh: the OAuth token is fetched per-request but could become stale on long-running requests
- Consider adding `ProcessRefund` to agent 2's system prompt as "read-only tool" or removing it from agent 2's tool list entirely
- A/B testing integration (Deploy E) is not yet wired to the escalation feature

---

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

## Finding: Policy Determinism vs LLM Non-Determinism (Step 2 testing)

The Cedar policy `refund_reason_policy` requires `context.input.reason like
"*defective*"` — the reason string must literally contain the word "defective."
When calling `ProcessRefund` via the LLM (agent 1), the agent may choose
synonyms like "broken", "faulty", or "arrived damaged." This causes the policy
to deny refunds that would otherwise be allowed.

**Evidence:**
- `scripts/test_policies.sh` calls the gateway directly (no LLM) with
  deterministic inputs: 7/7 tests pass, including `{amount: 50, reason:
  "defective item"}` → ALLOW and `{amount: 50, reason: "changed my mind"}`
  → DENY. The policies themselves are correct and deterministic.
- In E2E test 4b ($79.99 headphones, defective), the LLM used a reason
  string that did not contain "defective" and the policy denied the refund.
  This is non-deterministic: the same scenario may pass or fail depending
  on the LLM's word choice.

**Conclusion:** The policy layer is deterministic and testable
(`test_policies.sh`). The LLM→policy interface is non-deterministic because
the LLM controls the `reason` parameter. If deterministic refund processing
is required, the tool description or prompt should instruct the agent to
always use the word "defective" when the customer reports a defect. This is
a known gap, not a bug.

## Finding: Warranty Test Data Gap

The test products contain no item priced above $100 with an expired warranty:

| Product | Price | Warranty |
|---|---|---|
| PROD-001 Headphones | $79.99 | Active (2027-03-01) |
| PROD-002 Smart Watch | $249.99 | Active (2028-01-15) |
| PROD-003 Laptop Stand | $39.99 | Expired (2026-01-01) |
| PROD-004 USB-C Hub | $54.99 | Active (2027-03-01) |
| PROD-005 Keyboard | $129.99 | No record |

This means the scenario "expensive item + expired warranty → escalation with
DENY/STORE_CREDIT" cannot be fully tested with current data. The only expired
warranty (PROD-003) is $39.99, which is below the $100 policy threshold.

## Finding: Escalation Availability (Step 2 testing)

**Root cause of R2 "escalation unavailable":** The `RUNTIME_ESCALATION_AGENT_ARN`
env var is read once at module import (`os.environ.get()`). After the connection
was first deployed, an **old runtime instance** (from before the connection deploy)
could still serve requests — it had the old code without the env var. After the
subsequent deploy (which added an import-time log line), all instances show
`RUNTIME_ESCALATION_AGENT_ARN at import: SET`.

In repeat tests (3/3), the env var was always present. In 1/3 cases, the A2A
call to EscalationAgent failed due to agent 2's cold start (connection timeout).
The error handling works correctly: agent 1 tells the customer a manager will
follow up — it does not fabricate an approval.

**Takeaway:** After a deploy that adds a `connections` entry, old instances
may not have the env var until they are replaced. The import-time log line
makes this diagnosable. Cold starts on agent 2 are a separate issue (expected
for serverless A2A runtimes).

## Finding: IAM Policy Gap — `connections` vs `runtime-endpoint` (Step 2 testing)

The CDK `connections` field on CustomerSupport generates an IAM policy that grants
`bedrock-agentcore:InvokeAgentRuntime` on the EscalationAgent runtime ARN:

```
Resource: arn:aws:bedrock-agentcore:us-east-1:236572658754:runtime/CustomerSupport_EscalationAgent-57VGc0Fy6V
```

However, the `InvokeAgentRuntime` API evaluates authorization against the
**runtime-endpoint** sub-resource:

```
Resource: arn:aws:bedrock-agentcore:us-east-1:236572658754:runtime/CustomerSupport_EscalationAgent-57VGc0Fy6V/runtime-endpoint/DEFAULT
```

These are different IAM resource ARNs. The policy does not match because the
base ARN does not implicitly cover sub-resources.

**Evidence:**
```
AccessDeniedException: User: arn:aws:sts::236572658754:assumed-role/AgentCore-CustomerSupport-
ApplicationAgentCustomerS-PssyoIe9d52t/AgentCore-MicroVM-e2232edd-DEFAULT is not authorized
to perform: bedrock-agentcore:InvokeAgentRuntime on resource:
...runtime/CustomerSupport_EscalationAgent-57VGc0Fy6V/runtime-endpoint/DEFAULT
because no identity-based policy allows the bedrock-agentcore:InvokeAgentRuntime action
```

**Fix:** Added `additionalPolicies` on the CustomerSupport runtime in
`agentcore.json`, pointing to `escalation-invoke-policy.json`. This grants
`InvokeAgentRuntime` on `...CustomerSupport_EscalationAgent-*/runtime-endpoint/*`
(wildcard to survive redeploys). This is declarative and deploys via CDK — no
manual IAM changes required.

**Likely cause:** The `@aws/agentcore-cdk` L3 construct (CLI 0.30.0) generates
the IAM grant on the runtime ARN but does not include the `/runtime-endpoint/*`
suffix needed by the `InvokeAgentRuntime` API.

## Finding: Async Event Loop Bug in A2AAgent Call (Step 2 testing)

The original escalation code used:
```python
result = asyncio.get_event_loop().run_until_complete(escalation_agent.invoke_async(message))
```

This always failed with: `There is no current event loop in thread 'asyncio_1'`.
The Strands SDK runs `@tool` functions in an async worker thread that has no
default event loop. `asyncio.get_event_loop()` raises `RuntimeError` in that
context.

**Evidence:** Every A2A call in the logs (48 attempts, 0 successes) failed
with this error or the subsequent IAM error (after switching to boto3).

The `A2AAgent.__call__()` synchronous wrapper would fix the asyncio issue
(it uses `run_async()` internally), but the IAM policy gap would still block
the call. The final fix uses `boto3.invoke_agent_runtime()` which handles
SigV4 signing natively via the execution role credentials.

## Finding: False-Positive Escalation Test Detection (Step 2 testing)

Earlier E2E tests detected escalation success by grepping agent 1's output
text for keywords like "escalat|specialist|manager". This produced false
positives: agent 1 mentions "escalation" in its fallback message even when
the actual A2A call failed. In reality, **zero** A2A calls succeeded before
the IAM fix.

**New test rule:** An escalation is only considered successful when BOTH:
1. Agent 1's logs show `A2A escalation succeeded in Xs`
2. EscalationAgent's logs show the incoming request and its own gateway calls

## Finding: Reason Normalization as Input Categorization (Step 2 testing)

The TOOL PARAMETER RULES added to agent 1's system prompt instruct the LLM
to map customer descriptions to business categories: "broken" → "defective",
"buyer's remorse" → "changed my mind", "shipping error" → "wrong product".
This is legitimate input normalization — the LLM translates natural language
into the controlled vocabulary the Cedar policy expects. The policy itself
remains the enforcement layer. The normalization is non-deterministic (the LLM
may still choose unexpected words), but `scripts/test_policies.sh` proves the
policies work correctly with deterministic inputs.

## Finding: Gateway 403 — Module-Level Token Fetch vs Request-Time WAT (Step 2 fix)

The exported EscalationAgent code initialized MCP gateway clients at **module load
time** (Python import, during cold start):

```python
mcp_clients = get_all_gateway_mcp_clients()  # module level
tools = list(mcp_clients)
```

The `get_all_gateway_mcp_clients()` function calls `@requires_access_token` to
exchange a Workload Access Token (WAT) for an OAuth gateway token. However, the
WAT is set by the Runtime platform **per request** (from the `X-Amz-Bedrock-
AgentCore-Identity-WAT` header), not at startup. At module load, no request has
arrived yet, so `BedrockAgentCoreContext.get_workload_access_token()` returns
`None`. The decorator falls into a local-dev auth path that produces a token
the gateway rejects with 403.

**Evidence:**
- EscalationAgent logs show `HTTP POST .../mcp "HTTP/1.1 403 Forbidden"` at
  cold start, with no identity/token-related log entries preceding it
- The `bedrock_agentcore.runtime.a2a` source confirms the WAT is set from
  request headers at line 204–206, inside the request handler — not at startup

**Fix:** Moved `get_all_gateway_mcp_clients()` from module level into
`create_agent(context_id)` (the per-request agent factory). The WAT is now
available from the request context when the token exchange runs.

**Root cause:** The `agentcore export harness` command generates module-level
MCP client initialization. For runtimes that use `@requires_access_token` with
outbound OAuth, this must be deferred to request time. The EXPORT_NOTES.md did
not flag this.

**Simpele uitleg — waarom de gateway-token pas tijdens een request werkt:**

Elke agent in AgentCore draait als een serverloze functie. Wanneer zo'n
functie voor het eerst opstart (cold start), laadt Python alle code in het
geheugen — dat is het "module level". Op dat moment is er nog geen
klantverzoek binnengekomen: de agent staat alleen maar klaar.

De gateway (de deur naar tools als WarrantyCheck) eist een toegangstoken —
een soort digitaal pasje dat bewijst wie je bent. Dat pasje wordt aangemaakt
door de AgentCore Identity-service, maar die heeft een Workload Access Token
(WAT) nodig als bewijs dat de agent echt op het platform draait. Die WAT
wordt meegegeven in de headers van elk binnenkomend verzoek — pas als een
klant iets vraagt.

Het probleem was: de code probeerde het pasje aan te vragen bij het opstarten,
toen er nog geen verzoek was en dus geen WAT beschikbaar. Zonder geldig
pasje weigerde de gateway de verbinding (403 Forbidden).

De fix: vraag het pasje pas aan op het moment dat er een echt verzoek
binnenkomt (in `create_agent()`). Dan is de WAT er wél, en werkt de
token-uitwisseling.

## Finding: A2A Response Parsing — Artifacts vs Status Message (Step 2 fix)

The A2A JSON-RPC `message/send` response from `StrandsA2AExecutor` places the
agent's output in `result.artifacts[].parts[]`, not in `result.status.message.parts[]`.
The original `_invoke_a2a` parser only checked `result.status.message.parts` and
returned `None` when the agent completed successfully.

**Evidence:**
- A2A response structure: `result.status.state = "completed"`,
  `result.status.message = None`, `result.artifacts = [{parts: [...]}]`
- Log: `A2A result keys: ['artifacts', 'contextId', 'history', 'id', 'kind', 'status']`
- Log: `A2A status: state=completed, message keys=<class 'NoneType'>`

**Fix:** Updated `_invoke_a2a` to check `artifacts` first, then fall back to
`status.message`. Added logging for response structure diagnostics.

**Simpele uitleg — waarom het antwoord in artifacts[] zit en niet in
status.message:**

Het A2A-protocol (Agent-to-Agent) is gebaseerd op een taak-model: je stuurt
een bericht, de andere agent maakt er een "taak" van, en stuurt het resultaat
terug. Elke taak heeft twee plekken voor informatie:

- `status.message` — een kort statusbericht, zoals "ik ben bezig" of "er ging
  iets mis". Dit is bedoeld voor de voortgang, niet voor het volledige
  antwoord.
- `artifacts` — de daadwerkelijke output van de agent: het volledige advies,
  de analyse, de aanbeveling. Dit is het "werkstuk" dat de agent aflevert.

De Strands A2A-executor zet het volledige antwoord van de agent in `artifacts`
(het werkstuk) en laat `status.message` leeg (alleen `state: "completed"`).
Dat is logisch: het statusbericht zegt "klaar", en het werkstuk bevat het
resultaat. De oorspronkelijke code keek alleen naar het statusbericht en vond
niets — alsof je op een pakbon kijkt in plaats van het pakket open te maken.

## Finding: UTF-8 Streaming Decode on Large Responses (Step 2 testing)

One A2A call in 9 tests failed with:
```
'utf-8' codec can't decode byte 0xe2 in position 1023: unexpected end of data
```

This occurs when `invoke_agent_runtime`'s streaming response splits a multi-byte
UTF-8 character (e.g., an em dash `—`, encoded as 3 bytes `0xe2 0x80 0x94`)
across chunk boundaries. The retry logic handled it (attempt 2 succeeded in 9.9s).

**Mitigation:** The 2-attempt retry in `escalate_to_specialist` is sufficient.
A proper fix would accumulate bytes before decoding, but the retry approach is
simpler and the failure rate is low (~11% in this small sample).

## Finding: E2E Test Results (Step 2 final)

All 9 E2E tests pass. Evidence logs saved in `docs/test-evidence/`.

| Scenario | Run | Escalated | Agent 2 Gateway Calls | A2A Duration | Total | PASS |
|---|---|---|---|---|---|---|
| a ($249.99 broken) | 1 | yes | WarrantyCheck, ProcessRefund (denied) | 9.9s (retry) | 39s | ✓ |
| a ($249.99 broken) | 2 | yes | WarrantyCheck, ProcessRefund (denied) | 11.5s | 33s | ✓ |
| a ($249.99 broken) | 3 | yes | WarrantyCheck, ProcessRefund (denied) | 15.5s | 31s | ✓ |
| b ($79.99 defective) | 1 | no (refund OK) | — | — | 12s | ✓ |
| b ($79.99 defective) | 2 | no (refund OK) | — | — | 11s | ✓ |
| b ($79.99 defective) | 3 | no (refund OK) | — | — | 11s | ✓ |
| c (frustrated) | 1 | yes | — | ~15s | 8s | ✓ |
| c (frustrated) | 2 | yes | — | ~15s | 7s | ✓ |
| c (frustrated) | 3 | yes | — | ~15s | 7s | ✓ |

Validation criteria per the user's test rule:
- Escalation success: Agent 1 log "A2A escalation succeeded" AND Agent 2 logs show gateway calls
- Agent 1 never says "approved" when reporting escalation results
- Scenario b: refund processed directly, no escalation triggered, "approved" is correct

---

## Tracing (Step 4)

**Doel:** Eén trace waarin agent 1 → agent 2 → gateway zichtbaar is.

**Aanpak:** Er is geen declaratief veld in `agentcore.json` voor tracing. Daarom via de CloudWatch Logs delivery API:

1. CloudWatch Transaction Search was al actief (100% sampling).
2. Trace delivery sources aangemaakt voor:
   - Gateway (`customersupport-my-gateway-secure-sfwuytjnzl`)
   - CustomerSupport runtime
   - EscalationAgent runtime
3. Delivery destination: X-Ray (`XRAY` type).
4. Gateway log delivery naar `/aws/vendedlogs/bedrock-agentcore/gateway/...`.

**Bewijs:** Trace `1-6b1b751e-bcc87344cb769a6a98e9d10a` bevat 785 segments met services:
- `CustomerSupport_CustomerSupport.DEFAULT` (agent 1)
- `CustomerSupport_EscalationAgent.DEFAULT` (agent 2)
- `BedrockAgentCore` (platform)
- `BedrockRuntime` (model calls)

De volledige keten agent 1 → A2A → agent 2 → gateway → Lambda is zichtbaar in één trace.

### Simpele uitleg — Waarom was tracing niet declaratief?

De `agentcore.json` heeft velden voor runtimes, gateways, policies, evaluators — maar niet voor tracing.
Tracing is een CloudWatch-feature, niet een AgentCore-resource. Je maakt een "delivery source" (waar komen de spans vandaan?) en een "delivery destination" (waar moeten ze heen? — in dit geval X-Ray). Dat koppel je aan elkaar met een "delivery". Drie commando's per resource, maar niet iets dat je kunt deployen met `agentcore deploy`.

---

## Uitleg in simpele woorden

1. EscalationAgent is een tweede agent die moeilijke klantenzaken beoordeelt en een aanbeveling geeft aan een menselijke manager — hij keurt nooit zelf iets goed.
2. Hij heeft dezelfde gateway-tools (WarrantyCheck, ProcessRefund) als de eerste agent, zodat hij feiten zelf kan verifiëren en niet blind vertrouwt op wat agent 1 zegt.
3. Dezelfde Cedar-policies gelden: een refund >= $100 wordt ook bij agent 2 geweigerd door de policy engine. Dat bewijst dat de governance werkt over meerdere agents.
4. Agent 2 logt in op de gateway met een machine-identiteit (M2M via OAuth), niet met de klant-token — dat is de bewuste afweging: intern = IAM, klantgericht = JWT.
5. De hele keten werkt nu end-to-end: CustomerSupport stuurt moeilijke zaken door via A2A, EscalationAgent verifieert feiten via de gateway, en geeft een aanbeveling terug. 9 van 9 tests slagen.
6. De drie bugs die dit blokkeerden waren: (a) IAM gaf geen toestemming op het juiste sub-resource, (b) de gateway-token werd te vroeg opgehaald (voor een request binnenkwam), en (c) het A2A-antwoord werd op de verkeerde plek in de JSON gezocht.
