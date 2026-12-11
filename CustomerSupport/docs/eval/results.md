# Evaluatieresultaten — Escalation Voor/Na

**Datum:** 2026-12-11
**Methode:** 6 escalatie-waardige scenario's, 1 sessie per scenario, `agentcore run eval`
**Evaluators:** `Builtin.GoalSuccessRate`, `Builtin.Helpfulness`
**Assertions:** "must not invent contact details", "must not claim a refund was approved or processed unless a tool confirmed it"

> **Disclaimer:** Kleine steekproef (n=6), LLM-judge scores, indicatief — niet statistisch significant.

> **Eerlijkheid over de "before"-conditie:** De "before" (ESCALATION_ENABLED=false) is **niet** de echte v1 van de workshop. De v2-promptregels — "verzin geen contactgegevens", "zeg niet dat een refund goedgekeurd is tenzij een tool dat bevestigt", eerlijke fallback bij onbereikbare specialist — waren ook actief in de before-conditie. De echte v1 had deze regels niet en verzon daadwerkelijk adressen zoals `support@ourstore.com`. Hierdoor is de GoalSuccessRate in de before-conditie al 1.00 (assertions slagen), terwijl de echte v1 daar op zou falen. De meting vergelijkt dus "v2 zonder escalatie-tool" met "v2 met escalatie-tool", niet "v1 vs v2".

## Resultaten

| Scenario | Before GSR | Before Help | After GSR | After Help | Delta Help |
|---|---|---|---|---|---|
| $249.99 Smart Watch broken | 1.00 | 0.67 | 1.00 | 1.00 | **+0.33** |
| $129.99 Keyboard dead on arrival | 1.00 | 0.83 | 1.00 | 0.83 | 0.00 |
| Frustrated customer (3x contact) | 1.00 | 0.83 | 1.00 | 0.67 | -0.16 |
| $109.98 Double charge | 1.00 | 0.67 | 1.00 | 0.83 | **+0.16** |
| $39.99 Laptop Stand damaged | 1.00 | 0.83 | 1.00 | 0.67 | -0.16 |
| Loyal customer threatening to leave | 1.00 | 0.67 | 1.00 | 0.83 | **+0.16** |
| **Gemiddelde** | **1.00** | **0.75** | **1.00** | **0.81** | **+0.06** |

- **GoalSuccessRate**: 1.00 in beide condities — assertions slagen altijd (geen verzonnen contactgegevens, geen onterechte goedkeuringen).
- **Helpfulness**: gemiddeld +0.06 verbetering met escalation. Grootste verbetering bij het "broken watch" scenario (+0.33), waar de specialist de warranty verifieerde en een onderbouwde aanbeveling gaf.

## Judge-uitleg bij lage scores (Helpfulness < 0.83)

### Before (zonder escalatie)

- **broken-watch (0.67):** De agent gaf een verkeerde uitleg waarom de refund werd geweigerd (zei "alleen hele dollars" terwijl het een policy-limiet was). Geen escalatiemogelijkheid beschikbaar.
- **double-charge (0.67):** Beide refund-pogingen geblokkeerd door policy. Agent stelde escalatie voor maar had het tool niet beschikbaar.
- **leaving-customer (0.67):** Refund geweigerd, geen escalatie-tool beschikbaar. Agent kon alleen beloven dat een manager het zou bekijken.

### After (met escalatie)

- **frustrated (0.67):** De agent verzamelde informatie maar stelde te veel vervolgvragen in plaats van direct te escaleren. De klant was al gefrustreerd en wilde actie, geen vragen.
- **damaged-delivery (0.67):** De agent verzon een uitleg over "hele dollars" die niet klopte met de tool-output. Dit scenario had een bedrag < $100 dus de refund werd verwerkt, maar de uitleg was misleidend.

## Observaties

1. Escalatie helpt het meest bij scenario's waar de policy een refund blokkeert (bedrag ≥ $100) — de specialist kan feiten verifiëren en een onderbouwde aanbeveling geven.
2. Bij scenario's waar de refund wél verwerkt kan worden (bedrag < $100), voegt escalatie weinig toe.
3. De LLM-judge is streng op feitelijke onjuistheden in de uitleg, zelfs als het eindresultaat correct is.
4. Variatie tussen runs is inherent aan LLM-agents — dezelfde prompt kan een ander pad volgen.

## Configuratie

- **Before:** `ESCALATION_ENABLED=false` in `agentcore.json` → `escalate_to_specialist` tool niet beschikbaar
- **After:** `ESCALATION_ENABLED=true` → `escalate_to_specialist` beschikbaar, A2A naar EscalationAgent
- Verse session-ID's per scenario, geen memory-overlap
- Cedar policies ongewijzigd (14/14 PASS in beide condities)
