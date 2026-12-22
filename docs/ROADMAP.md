# Roadmap – AI SRE Agent

Fiecare fază se termină cu ceva **care merge și se poate arăta**, un tag git (`phase-N`) și o intrare în jurnal.
Nu treci la faza următoare până nu e bifat „Gata când”.

Diagrama: [architecture.drawio](architecture.drawio) (deschide în draw.io / app.diagrams.net → File → Export as PNG pentru README).

## Decizii (2026-12-22)
- **Lock pentru state direct în S3** (`use_lockfile = true`), fără tabel DynamoDB.
- **Repo public** pe GitHub.
- **Ritm:** 2–3 sesiuni pe săptămână.
- **Regiune:** `eu-north-1`, profil AWS local `ai-sre`.
- **FIS** e blocat pe planul gratuit; se rezolvă la începutul fazei 2.

---

## Faza 0 – Fundația (1–2 sesiuni)
**Scop:** cont AWS sigur + Terraform care rulează din GitHub fără chei statice.
- Root cu MFA, user admin separat, **AWS Budgets $10 de acum** (nu din faza 5) ✅
- Bootstrap: bucket S3 (cu versioning) pentru state și lock (aplicat o singură dată, nu se distruge)
- GitHub OIDC provider + rol IAM pentru Actions
- Structura repo: `infra/modules/*`, `infra/envs/dev`, `app/`, `runbooks/`, `docs/`

**Gata când:** un PR rulează `terraform plan` în GitHub Actions, fără niciun secret AWS în repo.

## Faza 1 – Platforma (2–3 sesiuni)
**Scop:** aplicația merge în 2 AZ în spatele unui ALB.
- VPC, subnete publice, Security Groups stricte, fără NAT
- Launch template (t4g.micro, ARM) + ASG + ALB + target group cu health check pe `/health`
- App demo în Docker (scrie/citește în DynamoDB); imagine versionată (GHCR sau ECR) – necesar pentru rollback mai târziu
- Pipeline: build imagine → push → `terraform apply`
- Acces doar prin SSM Session Manager

**Gata când:** `curl` pe ALB merge; termini manual o instanță → ASG o înlocuiește singur.

## Faza 2 – Observabilitate + haos (2 sesiuni)
**Scop:** fiecare tip de defect e **detectat**.
- Întâi: deblocat FIS (indisponibil pe planul gratuit)
- CloudWatch: loguri app, alarme (UnHealthyHostCount, 5xx, CPU, latență), dashboard
- Experimente FIS, câte unul pe rând: terminate instance → CPU stress → kill process → AZ outage → bad deploy
- Măsori MTTR cu **reparare manuală** → **cifra #1 (baseline)**

**Gata când:** fiecare experiment FIS declanșează alarma potrivită și ai MTTR manual notat.

## Faza 3 – Auto-remediere fără AI (2–3 sesiuni)
**Scop:** sistemul se repară singur cu reguli fixe.
- EventBridge rule (alarmă → ALARM) → Step Functions
- Runbook-uri: SSM Automation (restart, rollback, replace), Lambda (scale-out)
- Step Functions verifică `/health` după runbook; max 3 încercări → escaladare
- Aprobare umană: SNS email cu link → Lambda URL → `SendTaskSuccess` (`waitForTaskToken`)

**Gata când:** toate cele 5 scenarii se rezolvă singure; MTTR → **cifra #2**.

## Faza 4 – Agent AI + memorie (2–3 sesiuni)
**Scop:** alegerea runbook-ului devine mai bună decât regulile fixe.
- Bedrock (model mic) cu output JSON strict: `runbook_id` dintr-o listă fixă + motiv
- Validare în Step Functions (Choice state); dacă Bedrock pică sau răspunde invalid → fallback pe regulile din faza 3
- Tabel DynamoDB „incident memory”: simptom, acțiune, succes, timp de recuperare – ultimele incidente similare intră în prompt
- Lambda postmortem → Markdown în S3

**Gata când:** agentul alege corect și în cazurile ambigue (ex: CPU mare = trafic → scale-out vs. proces blocat → restart); MTTR → **cifra #3**; postmortem generat automat.

## Faza 5 – FinOps + prezentare (1–2 sesiuni)
- EventBridge Scheduler: ASG → 0 noaptea
- README cu diagrama, tabelul MTTR (manual vs. reguli vs. AI), cost real pe sesiune
- Video demo (3–5 min): FIS → alarmă → agent → recuperare → postmortem
- Opțional: articol / postare LinkedIn din jurnal

---

## Cum documentăm

| Ce | Unde | Când |
|---|---|---|
| Jurnal de sesiune | `docs/journal/YYYY-MM-DD-faza-N.md` | la finalul fiecărei sesiuni |
| Decizii (de ce X și nu Y) | `docs/adr/0001-titlu.md` | când alegi ceva ce cineva ar putea contesta |
| Screenshot-uri | `docs/img/` | când ceva merge prima dată / când pică interesant |
| Cost | rândul „Cost” din jurnal (Cost Explorer) | la finalul sesiunii |

### Șablon jurnal (`docs/journal/_template.md`)
Vezi [journal/_template.md](journal/_template.md). Partea cea mai valoroasă pentru interviu e secțiunea **Probleme** – fiecare e o poveste STAR gata făcută.
