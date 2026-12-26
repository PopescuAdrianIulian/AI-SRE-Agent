# AI SRE Agent

O platformă AWS care se repară singură. Aplicația rulează pe 2 servere, într-o rețea întinsă pe 3 zone de disponibilitate, iar când ceva pică, un agent AI citește metricile și incidentele trecute, alege un runbook dintr-o listă fixă și verifică dacă serviciul și-a revenit. Acțiunile distructive cer aprobare umană.

Scopul e să măsor cât scade timpul de recuperare (MTTR): reparare manuală, reguli fixe, apoi agent AI.

## Ce există acum

![Arhitectura actuală](docs/img/architecture-current.png)

Codul se verifică automat la fiecare PR, iar platforma se pornește și se șterge din GitHub Actions, fără chei AWS.

### Repararea automată (faza 3)

![Repararea automată cu reguli fixe](docs/img/remediation.png)

Alarma pornește o mașină de stări în Step Functions. Ea verifică sănătatea, alege reparația după reguli fixe, așteaptă și verifică din nou. După 3 încercări trimite email unui om. Revenirea la versiunea anterioară se face singură doar după un deploy recent; altfel cere aprobare pe email.

### Agentul AI (faza 4)

![Agentul AI cu memorie de incidente](docs/img/agent.png)

Agentul primește metricile, incidentele trecute și lista reparațiilor sigure în acel moment, din care alege una. Nu poate modifica nimic direct. Dacă modelul nu răspunde sau alege ceva din afara listei, decid regulile din faza 3. La final se scrie un raport în S3, iar incidentul intră în memorie.

Codul e gata și verificat local; testele pe AWS urmează.

## Unde ajunge

![Arhitectura finală](docs/img/architecture.png)

Surse editabile: [actuală](docs/architecture-current.drawio) · [repararea automată](docs/remediation.drawio) · [agentul AI](docs/agent.drawio) · [finală](docs/architecture.drawio)

## MTTR măsurat

### Reparare manuală (faza 2)

Timpul de la defect până când site-ul merge din nou normal, cu trafic constant de 2 cereri pe secundă. Câte o rulare pentru fiecare defect.

| Defect | Alarma | A sunat după | Reparat după | Cum s-a reparat |
|---|---|---|---|---|
| Server omorât | `healthy-hosts` | 3:48 | 2:59 | singur, de Auto Scaling |
| Procesor la 100% | `cpu` | 2:46 | 2:55 | manual, proces oprit |
| Aplicație blocată | `unhealthy-hosts` | 3:05 | 3:33 | manual, container deblocat |
| Zonă picată | `healthy-hosts` | 3:53 | 5:59 | manual, server mutat în altă zonă |
| Versiune stricată | `5xx` | 2:35 | 2:40 | manual, revenire la versiunea bună |
| **Media** | | **3:13** | **3:37** | |

Comenzile de reparare erau pregătite dinainte, deci un om de gardă ar fi mai lent. La testul cu aplicația blocată, înlocuirea automată din Auto Scaling a fost oprită.

![Graficele testelor](docs/img/teste-faza-2.png)

### Reguli fixe (faza 3)

Aceleași 5 defecte, fără nicio intervenție umană.

| Defect | Manual | Automat | Cum s-a reparat |
|---|---|---|---|
| Server omorât | 2:59 | 3:46 | Auto Scaling; Step Functions a verificat |
| Procesor la 100% | 2:55 | 5:59 | server adăugat, apoi cel încărcat scos |
| Aplicație blocată | 3:33 | 3:50 | Auto Scaling; Step Functions a verificat |
| Zonă picată | 5:59 | 5:31 | zona scoasă, server nou în altă zonă |
| Versiune stricată | 2:40 | 6:43 | deploy oprit, revenire la versiunea bună |
| **Media** | **3:37** | **5:10** | |

Repararea automată nu e mai rapidă decât un om aflat deja la calculator, cu comanda pregătită. Câștigul e că merge fără om, la orice oră. Versiunea stricată nu se compară direct: la testul manual defectul era pe ambele servere, la cel automat a fost un deploy oprit la jumătate.

## Progres

| Fază | Stare |
|---|---|
| 0 – Fundația | Gata |
| 1 – Platforma | Gata |
| 2 – Observabilitate + haos | Gata |
| 3 – Auto-remediere fără AI | Gata |
| 4 – Agent AI + memorie | Cod gata, urmează testele pe AWS |
| 5 – FinOps + prezentare | Urmează |

**Făcut până acum**
- Arhitectura și planul pe faze
- Acces AWS configurat în `eu-north-1`, cu buget lunar de $10
- Pipeline GitHub Actions fără chei AWS (OIDC): `plan` la fiecare PR, `apply` și `destroy` la cerere
- Platforma în Terraform: rețea în 3 zone, load balancer, 2 servere în Auto Scaling group, DynamoDB
- Observabilitate: loguri în CloudWatch, 5 alarme cu email, dashboard
- 5 defecte provocate, fiecare prins de o alarmă; primul MTTR măsurat
- Reparare automată cu Step Functions: toate cele 5 defecte rezolvate fără om; al doilea MTTR măsurat
- Codul agentului AI: alegere dintr-o listă fixă, memorie de incidente, raport automat

Detalii: [roadmap](docs/ROADMAP.md) · [jurnalul sesiunilor](docs/journal/)
