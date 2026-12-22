# AI SRE Agent

O platformă AWS care se repară singură. Aplicația rulează pe 2 servere, într-o rețea întinsă pe 3 zone de disponibilitate, iar când ceva pică, un agent AI citește metricile și incidentele trecute, alege un runbook dintr-o listă fixă și verifică dacă serviciul și-a revenit. Acțiunile distructive cer aprobare umană.

Scopul e să măsor cât scade timpul de recuperare (MTTR): reparare manuală, reguli fixe, apoi agent AI.

## Ce există acum

![Arhitectura actuală](docs/img/architecture-current.png)

Codul se verifică automat la fiecare PR, iar platforma se pornește și se șterge din GitHub Actions, fără chei AWS.

## Unde ajunge

![Arhitectura finală](docs/img/architecture.png)

Surse editabile: [actuală](docs/architecture-current.drawio) · [finală](docs/architecture.drawio)

## Progres

| Fază | Stare |
|---|---|
| 0 – Fundația | Gata |
| 1 – Platforma | În lucru |
| 2 – Observabilitate + haos | În lucru |
| 3 – Auto-remediere fără AI | Urmează |
| 4 – Agent AI + memorie | Urmează |
| 5 – FinOps + prezentare | Urmează |

**Făcut până acum**
- Arhitectura și planul pe faze
- Acces AWS configurat în `eu-north-1`, cu buget lunar de $10
- Pipeline GitHub Actions fără chei AWS (OIDC): `plan` la fiecare PR, `apply` și `destroy` la cerere
- Platforma în Terraform: rețea în 3 zone, load balancer, 2 servere în Auto Scaling group, DynamoDB

Detalii: [roadmap](docs/ROADMAP.md) · [jurnalul sesiunilor](docs/journal/)
