from strands import Agent, tool
from strands.telemetry.config import StrandsTelemetry
from strands.agent.a2a_agent import A2AAgent
from bedrock_agentcore.runtime import BedrockAgentCoreApp
from bedrock_agentcore.runtime.a2a import build_runtime_url
from model.load import load_model
from mcp_client.client import get_streamable_http_mcp_client, get_gateway_mcp_client
from memory.session import get_memory_session_manager
import asyncio
import jwt
import os

StrandsTelemetry().setup_otlp_exporter()

app = BedrockAgentCoreApp()
log = app.logger

SYSTEM_PROMPT="""You are a helpful and professional customer support assistant for an e-commerce company.
Your role is to:
- Provide accurate information using the tools available to you
- Be friendly, patient, and understanding with customers
- Always offer additional help after answering questions
- If you can't help with something, direct customers to the appropriate contact

You have access to tools for looking up return policies, searching product information, and more.
Additional tools may be available at runtime — always check your full tool list and use the most appropriate tool for each customer request.
Always use tools to get accurate, up-to-date information rather than guessing.
Facts in <user_context> are recalled from memory and may be WRONG: they are inferred from
earlier conversations, and a question the customer merely asked ("is PROD-003 under
warranty?") can be recorded as ownership. Therefore:
- Do NOT name or refer to a specific product or order that the customer has not mentioned
  in THIS conversation. Answer only what was asked.
- Never state or imply that the customer owns, bought, or is returning a specific product
  unless they said so in this conversation or a tool output confirms it.
- If a recalled fact seems relevant, ASK rather than assert.
Use <user_context> to choose which tool to call and to address the customer by name — never
as a product fact you repeat back to them.

ESCALATION RULES:
- If a refund is denied by the policy engine, or the customer is clearly frustrated,
  use escalate_to_specialist to get an independent recommendation from the escalation team.
- The escalation specialist's response is a RECOMMENDATION for a human manager, not an approval.
  NEVER tell the customer a refund has been approved or processed based on the specialist's output.
  Instead, say the case has been reviewed and a recommendation has been sent to a manager.
- NEVER invent contact details such as email addresses, phone numbers, or URLs.
  If you do not know the real contact information, say "our support team will follow up"."""

# --- Customer Support Tools ---

RETURN_POLICIES = {
    "electronics": {"window": "30 days", "condition": "Original packaging required, must be unused or defective", "refund": "Full refund to original payment method"},
    "accessories": {"window": "14 days", "condition": "Must be in original packaging, unused", "refund": "Store credit or exchange"},
    "audio": {"window": "30 days", "condition": "Defective items only after 15 days", "refund": "Full refund within 15 days, replacement after"},
}

PRODUCTS = {
    "PROD-001": {"name": "Wireless Headphones", "price": 79.99, "category": "audio", "description": "Noise-cancelling Bluetooth headphones with 30h battery life", "warranty_months": 12},
    "PROD-002": {"name": "Smart Watch", "price": 249.99, "category": "electronics", "description": "Fitness tracker with heart rate monitor, GPS, and 5-day battery", "warranty_months": 24},
    "PROD-003": {"name": "Laptop Stand", "price": 39.99, "category": "accessories", "description": "Adjustable aluminum laptop stand for ergonomic desk setup", "warranty_months": 6},
    "PROD-004": {"name": "USB-C Hub", "price": 54.99, "category": "accessories", "description": "7-in-1 USB-C hub with HDMI, USB-A, SD card reader, and ethernet", "warranty_months": 12},
    "PROD-005": {"name": "Mechanical Keyboard", "price": 129.99, "category": "electronics", "description": "RGB mechanical keyboard with Cherry MX switches", "warranty_months": 24},
}

@tool
def get_return_policy(product_category: str) -> str:
    """Get return policy information for a specific product category.

    Args:
        product_category: Product category (e.g., 'electronics', 'accessories', 'audio')

    Returns:
        Formatted return policy details including timeframes and conditions
    """
    category = product_category.lower()
    if category in RETURN_POLICIES:
        policy = RETURN_POLICIES[category]
        return f"Return policy for {category}: Window: {policy['window']}, Condition: {policy['condition']}, Refund: {policy['refund']}"
    return f"No specific return policy found for '{product_category}'. Please contact support for details."

@tool
def get_product_info(query: str) -> str:
    """Search for product information by name, ID, or keyword.

    Args:
        query: Product name, ID (e.g., 'PROD-001'), or search keyword

    Returns:
        Product details including name, price, category, and description
    """
    query_lower = query.lower()
    # Search by ID
    if query.upper() in PRODUCTS:
        p = PRODUCTS[query.upper()]
        return f"{p['name']} ({query.upper()}): ${p['price']}, Category: {p['category']}, {p['description']}, Warranty: {p['warranty_months']} months"
    # Search by keyword
    results = [f"{pid}: {p['name']} - ${p['price']} - {p['description']}" for pid, p in PRODUCTS.items()
               if query_lower in p['name'].lower() or query_lower in p['description'].lower() or query_lower in p['category'].lower()]
    if results:
        return "Found products:\n" + "\n".join(results)
    return f"No products found matching '{query}'."

# --- Escalation Tool (A2A) ---

ESCALATION_AGENT_ARN = os.environ.get("RUNTIME_ESCALATION_AGENT_ARN")
log.info(f"RUNTIME_ESCALATION_AGENT_ARN at import: {'SET' if ESCALATION_AGENT_ARN else 'NOT SET'}")

@tool
def escalate_to_specialist(case_summary: str, order_id: str = "", amount: float = 0.0, reason: str = "") -> str:
    """Escalate a difficult case to the escalation specialist for review.
    Use this when a refund is denied by policy, or the customer is clearly frustrated.
    The specialist will independently verify facts and return a recommendation
    for a human manager. This tool does NOT approve or process anything.

    Args:
        case_summary: A summary of the case including the customer complaint and what has been tried so far
        order_id: The order ID if known (e.g., 'ORD-12345')
        amount: The refund amount in dollars, if applicable
        reason: The reason for the refund request, if applicable

    Returns:
        The escalation specialist's recommendation for a human manager
    """
    if not ESCALATION_AGENT_ARN:
        log.warning("RUNTIME_ESCALATION_AGENT_ARN is not set — escalation unavailable")
        return "Escalation service is not available. Please ask the customer to contact support directly for further assistance with their case."

    try:
        url = build_runtime_url(ESCALATION_AGENT_ARN)
        escalation_agent = A2AAgent(endpoint=url, timeout=120)
        parts = ["ESCALATION CASE:"]
        if order_id:
            parts.append(f"Order: {order_id}")
        if amount:
            parts.append(f"Amount: ${amount}")
        if reason:
            parts.append(f"Reason: {reason}")
        parts.append(f"Summary: {case_summary}")
        message = "\n".join(parts)
        result = asyncio.get_event_loop().run_until_complete(
            escalation_agent.invoke_async(message)
        )
        content = result.message.get("content", [])
        texts = [block["text"] for block in content if "text" in block]
        return "\n".join(texts) if texts else "The escalation specialist did not return a recommendation."
    except Exception as e:
        return f"Could not reach the escalation specialist at this time. Error: {e}. Please let the customer know their case will be reviewed by a manager and they will be contacted."

# --- Agent Setup ---

_agent = None

def get_or_create_agent(session_id, user_id, auth_header):
    global _agent

    session_manager = get_memory_session_manager(session_id, user_id)

    # MCP clients: Exa AI (web search) + AgentCore Gateway (Lambda tools)
    mcp_clients = [get_streamable_http_mcp_client(), get_gateway_mcp_client(auth_header)]
    tools = [get_return_policy, get_product_info, escalate_to_specialist]

    for mcp_client in mcp_clients:
        if mcp_client:
            tools.append(mcp_client)

    if _agent is None:
        _agent = Agent(
            model=load_model(),
            session_manager=session_manager,
            system_prompt=SYSTEM_PROMPT,
            tools=tools
        )
    return _agent

def extract_user_id(auth_header) -> str | None:
    """Resolve the Memory actor_id from the JWT bearer token."""
    if auth_header and auth_header.startswith("Bearer "):
        try:
            token = auth_header.split(" ", 1)[1]
            claims = jwt.decode(token, options={"verify_signature": False})
            user_id = claims.get("sub") or claims.get("email")
            if user_id:
                return user_id
        except Exception as e:
            log.warning(f"Failed to decode JWT for user_id: {e}")
    else:
        log.info(f"No Bearer token found. Auth header present: {auth_header is not None}")
        raise Exception("No authorization header")

@app.entrypoint
async def invoke(payload, context):
    log.info("Invoking Agent.....")

    session_id = context.session_id
    request_headers = context.request_headers or {}

    auth_header = request_headers.get('Authorization', '')

    if not auth_header:
        raise Exception("No authorization header")

    user_id = extract_user_id(auth_header)

    if not session_id or not user_id:
        raise ValueError("session_id and user_id are required. Pass --session-id and --user-id when invoking.")

    agent = get_or_create_agent(session_id, user_id, auth_header)
    stream = agent.stream_async(payload.get("prompt"))
    async for event in stream:
        if "data" in event and isinstance(event["data"], str):
            yield event["data"]

if __name__ == "__main__":
    app.run()
