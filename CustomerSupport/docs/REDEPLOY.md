# Redeploying the CustomerSupport AgentCore Project

How to redeploy this project in a fresh AWS Workshop Studio account for the
"Getting Started with Amazon Bedrock AgentCore" workshop.

## Prerequisites

- A Workshop Studio event running in **us-east-1** (check the dashboard under
  "Accessible Regions"). The prerequisites stack (`prereqs`) must already be
  deployed — it provides Cognito, the Lambda functions, and SSM parameters.
- **agentcore CLI 0.30.0** — the labs are validated on this version.
  ```bash
  npm install -g @aws/agentcore@0.30.0 --prefix ~/.local
  export PATH="$HOME/.local/bin:$PATH"
  agentcore --version  # should print 0.30.0
  ```
- Port **8080** is taken by the IDE; use `--port 8081` for `agentcore dev`.

## Step 0 — Discover the new account values

All account-specific values live in SSM. Fetch them:

```bash
export AWS_REGION=us-east-1

for p in cognito_discovery_url client_id web_client_id pool_id \
         cognito_auth_scope warranty_check_lambda_arn refund_lambda_arn; do
  echo "$p = $(aws ssm get-parameter \
    --name /app/customersupport/agentcore/$p \
    --region us-east-1 --query Parameter.Value --output text)"
done

ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
echo "account = $ACCOUNT"
```

Fetch the M2M client secret (do NOT log it):
```bash
POOL_ID=$(aws ssm get-parameter --name /app/customersupport/agentcore/pool_id \
  --region us-east-1 --query Parameter.Value --output text)
CLIENT_ID=$(aws ssm get-parameter --name /app/customersupport/agentcore/client_id \
  --region us-east-1 --query Parameter.Value --output text)
SECRET=$(aws cognito-idp describe-user-pool-client \
  --user-pool-id "$POOL_ID" --client-id "$CLIENT_ID" \
  --region us-east-1 --query UserPoolClient.ClientSecret --output text)
```

## Step 1 — Update account-specific config

### `agentcore/aws-targets.json`
Set `account` and `region` to the new values:
```json
{ "name": "default", "account": "<ACCOUNT>", "region": "us-east-1" }
```

### `agentcore/agentcore.json`
Replace **all** occurrences of:
| Old value | New source |
|---|---|
| Old account ID (12 digits) | `$ACCOUNT` |
| `us-west-2` (in ARNs and URLs) | `us-east-1` |
| Old Cognito pool ID (`us-west-2_Xxxxx`) | SSM `pool_id` |
| Old M2M client ID | SSM `client_id` |
| Old web client ID | SSM `web_client_id` |
| Old scope (`default-m2m-resource-server-XXXX/read`) | SSM `cognito_auth_scope` |
| Old Lambda ARNs | SSM `warranty_check_lambda_arn`, `refund_lambda_arn` |

The **gateway ARN** in Cedar policy statements and in
`app/OrderResearchAgent/harness.json` is only known after Deploy A.

### `app/OrderResearchAgent/harness.json`
- `providerArn`: deterministic — `arn:aws:bedrock-agentcore:us-east-1:<ACCOUNT>:token-vault/default/oauth2credentialprovider/gateway-egress-oauth`
- `scopes`: same as SSM `cognito_auth_scope`
- `gatewayArn`: fill in after Deploy A

## Step 2 — Phased deploy

### Deploy A: Runtime + Memory + Gateway
Temporarily remove from `agentcore.json`:
- `policyEngineConfiguration` from the gateway
- `policyEngines` (all)
- `onlineEvalConfigs` (all)
- `credentials` (all)
- `harnesses` (all)
- `configBundles` (all)
- Runtime `CustomerSupportAB`
- Gateway target `customer-support-ab`
- `unassignedTargets`

```bash
agentcore validate && agentcore deploy -y -v
```

After Deploy A:
1. Note the **gateway ARN** from the stack outputs.
2. Create the test user:
   ```bash
   aws cognito-idp admin-create-user \
     --user-pool-id "$POOL_ID" --username workshopuser@example.com \
     --temporary-password 'TempPass123!' \
     --user-attributes Name=email,Value=workshopuser@example.com \
       Name=email_verified,Value=true \
     --message-action SUPPRESS --region us-east-1
   aws cognito-idp admin-set-user-password \
     --user-pool-id "$POOL_ID" --username workshopuser@example.com \
     --password 'WorkshopPassword123!' --permanent --region us-east-1
   ```
3. Enable `USER_PASSWORD_AUTH` on the web client:
   ```bash
   aws cognito-idp update-user-pool-client \
     --user-pool-id "$POOL_ID" --client-id "$WEB_CLIENT_ID" \
     --explicit-auth-flows ALLOW_USER_PASSWORD_AUTH ALLOW_REFRESH_TOKEN_AUTH \
     --region us-east-1
   ```

### Deploy B: Policy engine + Online eval
Add back:
- `policyEngines` with `refund_limit_policy`, `warranty_check_policy`,
  `refund_reason_policy` — replace the gateway ARN in each Cedar statement
  with the ARN from Deploy A. **Do NOT include `ab_permit_all`** (see
  "Known issues" below).
- `policyEngineConfiguration` on the gateway (`mode: "ENFORCE"`)
- `onlineEvalConfigs` — only `QualityMonitor`

```bash
agentcore validate && agentcore deploy -y -v
```

### Deploy C: Credential + Harness
1. Add the OAuth credential with the client ID and secret from Step 0:
   ```bash
   agentcore add credential \
     --name gateway-egress-oauth --type oauth \
     --discovery-url "$DISCOVERY_URL" \
     --client-id "$CLIENT_ID" --client-secret "$SECRET" \
     --scopes "$SCOPE"
   ```
   **Important:** The credential must be added via `agentcore add credential`
   with explicit `--client-id` and `--client-secret`. Putting them in
   `.env.local` alone is NOT sufficient — the token vault won't be populated.
2. Add back `harnesses` (OrderResearchAgent) in `agentcore.json`.
3. Fill in `gatewayArn` in `app/OrderResearchAgent/harness.json`.

```bash
agentcore validate && agentcore deploy -y -v
agentcore status --type credential  # must show "Deployed", not "Local only"
```

### Deploy D (WebSearch) — optional
Only if the WebSearch target was in use. The connector must be pinned:
```bash
aws bedrock-agentcore update-gateway-target \
  --gateway-identifier <gateway-id> \
  --target-identifier <websearch-target-id> \
  --connector '{"connectorIdentifier":"WebSearch","connectorVersion":"1.2.0"}' \
  --region us-east-1
```

### Deploy E (A/B testing) — optional, see known issues first
Adds `CustomerSupportAB` runtime, `customer-support-ab` gateway target,
config bundles, `ABQualityMonitor`, and `ab_permit_all` policy.

## Step 3 — Test

```bash
# Get a token
TOKEN=$(aws cognito-idp initiate-auth --auth-flow USER_PASSWORD_AUTH \
  --client-id "$WEB_CLIENT_ID" \
  --auth-parameters USERNAME=workshopuser@example.com,PASSWORD='WorkshopPassword123!' \
  --region us-east-1 --query AuthenticationResult.AccessToken --output text)

# Runtime tests
agentcore invoke --runtime CustomerSupport --bearer-token "$TOKEN" \
  --prompt "What is the return policy for electronics?"
agentcore invoke --runtime CustomerSupport --bearer-token "$TOKEN" \
  --prompt "Get product info for PROD-001"
agentcore invoke --runtime CustomerSupport --bearer-token "$TOKEN" \
  --prompt "Check warranty for product PROD-002"

# Policy tests
agentcore invoke --runtime CustomerSupport --bearer-token "$TOKEN" \
  --prompt "Process a refund of 50 dollars for order ORD-12345, the reason is defective item"
  # → should succeed
agentcore invoke --runtime CustomerSupport --bearer-token "$TOKEN" \
  --prompt "Process a refund of 500 dollars for order ORD-67890, the reason is defective item"
  # → should be DENIED (no matching permit for amount >= 100)

# Harness tests (SigV4, no bearer token)
agentcore invoke --harness OrderResearchAgent \
  --prompt "Check the warranty for PROD-001 and PROD-003"
```

## Step 4 — Frontend

```bash
cd app/CustomerSupport
COGNITO_PASSWORD='WorkshopPassword123!' uv run python frontend/frontend.py &
```
Access at: `https://<ide-host>/proxy/8501/`

## Known issues encountered during redeploy

### 1. Region pitfall — us-east-1, not us-west-2
The Code Editor instance has `AWS_REGION=us-west-2` from its own
configuration. The workshop event runs in **us-east-1**. Always pass
`--region us-east-1` or set `export AWS_REGION=us-east-1` in your shell.
The first deploy attempt failed because the Cognito discovery URL pointed
at us-west-2 (gateway couldn't fetch the OIDC document).

### 2. `ab_permit_all` policy bypasses the refund limit
The original deploy included a Cedar policy `ab_permit_all` that permits
**all actions** on the gateway for any authenticated user:
```cedar
permit(principal, action, resource == AgentCore::Gateway::"<arn>")
when { (principal is AgentCore::OAuthUser) };
```
Because Cedar's `permit` is additive, this made `refund_limit_policy`
(permit only when `amount < 100`) meaningless — `ab_permit_all` grants
the action regardless of amount. The `refund_reason_policy` (a `forbid`)
still blocked non-defective reasons (forbid always wins), so:
- $500 + "defective" → **ALLOWED** (bug: should be denied by limit)
- $500 + "changed my mind" → denied (forbid wins)

The original `policyEngineConfiguration` was `ENFORCE`, meaning this was
active in production, not just logged.

**Fix for Deploy E:** Scope the policy to only the A/B target action:
```cedar
permit(principal,
       action == AgentCore::Action::"customer-support-ab___<tool>",
       resource == AgentCore::Gateway::"<arn>")
when { (principal is AgentCore::OAuthUser) };
```
Or set the engine to `LOG_ONLY` during A/B testing as Lab 9 suggests.

### 3. Credential must use `agentcore add credential`, not just `.env.local`
Putting the client secret in `.env.local` alone does **not** populate the
token vault. The credential shows as "Local only" and harness invocations
fail with `Token Vault not found`. Use `agentcore add credential` with
explicit `--client-id` and `--client-secret` flags.

### 4. X-Ray Transaction Search
Set sampling to 100% for full observability:
```bash
aws xray update-indexing-rule --name Default \
  --rule '{"Probabilistic": {"DesiredSamplingPercentage": 100}}' \
  --region us-east-1
```

### 5. agentcore CLI version
The workshop labs target CLI 0.30.0. The environment may ship with a
newer version (e.g. 1.3.0). Install 0.30.0 to `~/.local`:
```bash
npm install -g @aws/agentcore@0.30.0 --prefix ~/.local
export PATH="$HOME/.local/bin:$PATH"
```

### 6. `connections` does not grant `InvokeAgentRuntime` on runtime-endpoint
The `connections` field with `type: "runtime"` generates an IAM grant on
the runtime ARN (`runtime/<id>`), but the `InvokeAgentRuntime` API checks
authorization on the runtime-endpoint sub-resource
(`runtime/<id>/runtime-endpoint/DEFAULT`). The policy does not match.

**Fix:** Add `additionalPolicies` on the calling runtime in `agentcore.json`:
```json
"additionalPolicies": ["escalation-invoke-policy.json"]
```
The policy file (`app/CustomerSupport/escalation-invoke-policy.json`) grants
`bedrock-agentcore:InvokeAgentRuntime` on
`...runtime/CustomerSupport_EscalationAgent-*/runtime-endpoint/*`.
This deploys via CDK — no manual IAM changes needed.

### 7. Exported harness: MCP client init must be deferred to request time
`agentcore export harness` generates module-level MCP gateway client
initialization. For runtimes that use `@requires_access_token` with outbound
OAuth (`gateway-egress-oauth`), the token exchange needs the Workload Access
Token (WAT), which is only available per-request. Module-level init produces
a 403 from the gateway.

**Fix:** In the exported `main.py`, move `get_all_gateway_mcp_clients()` from
module scope into the per-request agent factory (`create_agent(context_id)`).

### 8. A2A response: text is in `artifacts`, not `status.message`
The `StrandsA2AExecutor` A2A response places agent output in
`result.artifacts[].parts[]`. Parsing `result.status.message.parts` returns
nothing. Any custom A2A response parser must check `artifacts` first.
