# AI SRE Agent

O platformă AWS care se repară singură. Aplicația rulează în două zone de disponibilitate, iar când ceva pică, un agent AI citește metricile și incidentele trecute, alege un runbook dintr-o listă fixă și verifică dacă serviciul și-a revenit. Acțiunile distructive cer aprobare umană.

Scopul e să măsor cât scade timpul de recuperare (MTTR): reparare manuală, reguli fixe, apoi agent AI.

## Arhitectura

![Diagrama arhitecturii](docs/img/architecture.png)

Sursa editabilă: [docs/architecture.drawio](docs/architecture.drawio)

## Progres

| Fază | Stare |
|---|---|
| 0 – Fundația | În lucru |
| 1 – Platforma | Urmează |
| 2 – Observabilitate + haos | Urmează |
| 3 – Auto-remediere fără AI | Urmează |
| 4 – Agent AI + memorie | Urmează |
| 5 – FinOps + prezentare | Urmează |

**Făcut până acum**
- Arhitectura și planul pe faze
- Acces AWS configurat în `eu-north-1`, cu buget lunar de $10

Detalii: [roadmap](docs/ROADMAP.md) · [jurnalul sesiunilor](docs/journal/)
