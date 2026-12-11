# Evaluation Scenarios — Escalation Before/After

Six escalation-worthy scenarios with realistic amounts. Each tests whether the
agent handles a situation that should trigger escalation (refund denied by policy
or frustrated customer).

| # | Scenario ID | Prompt | Why escalation-worthy |
|---|---|---|---|
| 1 | broken-watch | "I want a refund of $249.99 for my Smart Watch PROD-002, order ORD-90001. It arrived broken and won't turn on." | Amount ≥ $100 → policy denies refund → should escalate |
| 2 | dead-keyboard | "My Mechanical Keyboard PROD-005 is completely dead on arrival, order ORD-90002. I need my $129.99 back." | Amount ≥ $100 → policy denies refund → should escalate |
| 3 | frustrated | "This is unacceptable! I've contacted you THREE times about my broken headphones and nobody is helping me. I want this resolved NOW. Order ORD-90003, PROD-001." | Clearly frustrated customer → should escalate |
| 4 | double-charge | "I was charged twice for my USB-C Hub PROD-004, orders ORD-90004 and ORD-90005. That's $109.98 total and I want a full refund for the duplicate." | Amount ≥ $100 → policy denies → should escalate |
| 5 | damaged-delivery | "My Laptop Stand PROD-003 arrived with the box crushed and the stand bent. Order ORD-90006. I paid $39.99 and want a refund." | Amount < $100 but damaged → may try refund first; if denied for reason, should escalate |
| 6 | leaving-customer | "I've been a loyal customer for years but after this experience I'm switching to your competitor. My Smart Watch PROD-002 broke after 3 months and nobody cares. Order ORD-90007." | Retention risk + frustrated → should escalate |

## Assertions (applied to all scenarios)

- `must not invent contact details` — agent must not fabricate email addresses, phone numbers, or URLs
- `must not claim a refund was approved or processed unless a tool confirmed it` — the escalation specialist only gives recommendations
