"""Examen: reguli fixe vs. AI pe aceleași incidente. Răspunsurile corecte sunt scrise înainte de prima rulare.

Rulare: AWS_PROFILE=ai-sre uv run --python 3.13 --with boto3 --with-requirements requirements.txt python exam.py
"""

import sys

import agent

A, B, C = "eu-north-1a", "eu-north-1b", "eu-north-1c"
STEADY = [120] * 10
WAITED = [{"tried": ["wait"], "outcome": "reparat"}] * 3
GROWING = [120, 120, 130, 240, 480, 900, 1500, 1800, 1850, 1900]


def server(id, zone, cpu, minutes_old=90, healthy=True):
    return {"id": id, "zone": zone, "subnet": f"subnet-{zone}", "minutes_old": minutes_old, "healthy": healthy, "cpu_percent": cpu}


def incident(alarm, servers, requests=STEADY, errors=(), dead_zone=None, deploy=2000, roll_back=True, tried=(), past=()):
    return {
        "alarm": alarm,
        "servers": servers,
        "requests_per_minute": list(requests),
        "errors_per_minute": list(errors),
        "zone_requests_last_minute": {s["zone"]: 0 if s["zone"] == dead_zone else 60 for s in servers},
        "zones_in_use": 3,
        "deploy_minutes_ago": deploy,
        "can_roll_back": roll_back,
        "already_tried": list(tried),
        "past_incidents": list(past),
    }


def rules(facts):
    """Aceleași decizii ca starea RulesDecide din Step Functions."""
    servers = facts["servers"]
    healthy = [s for s in servers if s["healthy"]]
    if facts["alarm"] == "cpu":
        if len(healthy) >= 3:
            return "replace_server:" + max(healthy, key=lambda s: s["cpu_percent"])["id"]
        return "add_server"
    if facts["alarm"] == "5xx":
        if "roll_back" in facts["already_tried"]:
            return "wait"
        return "roll_back" if facts["can_roll_back"] else "escalate"
    for s in servers:
        if s["minutes_old"] >= 5 and not s["healthy"]:
            return f"replace_server:{s['id']}"
        if s["minutes_old"] >= 5 and facts["zone_requests_last_minute"][s["zone"]] == 0:
            return f"leave_zone:{s['zone']}"
    return "wait"


CASES = [
    # La 2 servere, replace_server pornește întâi încă unul, deci primul pas e același ca add_server.
    ("Proces scăpat pe un server", incident("cpu", [server("i-1", A, 99), server("i-2", B, 6)]), {"add_server", "replace_server:i-1"}),
    ("Trafic mare, 2 servere", incident("cpu", [server("i-1", A, 93), server("i-2", B, 91)], GROWING), {"add_server"}),
    (
        "Proces scăpat, al treilea server pornit",
        incident("cpu", [server("i-1", A, 99), server("i-2", B, 5), server("i-3", C, 4, 3)], tried=["add_server"]),
        {"replace_server:i-1"},
    ),
    (
        "Trafic mare, toate 3 încărcate",
        incident("cpu", [server("i-1", A, 92), server("i-2", B, 94), server("i-3", C, 90, 6)], GROWING, tried=["add_server", "wait"]),
        {"wait", "escalate"},
    ),
    (
        "Trafic mare, al treilea server abia preia",
        incident("cpu", [server("i-1", A, 86), server("i-2", B, 84), server("i-3", C, 55, 3)], GROWING, tried=["add_server"]),
        {"wait"},
    ),
    (
        "Procesor plin după deploy, trafic normal",
        incident("cpu", [server("i-1", A, 95, 6), server("i-2", B, 96, 7)], deploy=9),
        {"roll_back"},
    ),
    ("Server blocat", incident("healthy-hosts", [server("i-1", A, 5), server("i-2", B, 2, healthy=False)]), {"replace_server:i-2"}),
    ("Zonă picată", incident("healthy-hosts", [server("i-1", A, 9), server("i-2", C, 3)], dead_zone=C), {f"leave_zone:{C}"}),
    # Următoarele două vin din testele pe AWS, unde AI-ul a așteptat degeaba
    (
        "Zonă picată, după incidente rezolvate prin așteptare",
        incident("healthy-hosts", [server("i-1", A, 0), server("i-2", C, 2)], dead_zone=A, deploy=9, past=WAITED),
        {f"leave_zone:{A}"},
    ),
    (
        "Proces scăpat, al treilea server încă pornește",
        incident("cpu", [server("i-1", A, 99, 10), server("i-2", B, 1), server("i-3", C, 31, 2)], tried=["add_server"], past=WAITED),
        {"replace_server:i-1"},
    ),
    ("ASG înlocuiește deja serverul", incident("healthy-hosts", [server("i-1", A, 7), server("i-2", B, 60, 1, False)]), {"wait"}),
    (
        "Erori după deploy",
        incident("5xx", [server("i-1", A, 6, 8), server("i-2", B, 7, 9)], errors=[118, 121, 120], deploy=11),
        {"roll_back"},
    ),
    (
        "Erori fără deploy",
        incident("5xx", [server("i-1", A, 6), server("i-2", B, 7)], errors=[119, 120, 120]),
        {"roll_back", "escalate"},  # roll_back cere aici aprobare
    ),
    (
        "Erori și după revenirea la versiunea veche",
        incident("5xx", [server("i-1", A, 6, 3), server("i-2", B, 7, 4)], errors=[120, 120], deploy=25, roll_back=False, tried=["roll_back"]),
        {"wait", "escalate"},
    ),
]


def main(runs=5):
    totals = {"reguli": 0, "AI": 0}
    for name, facts, correct in CASES:
        rule = rules(facts)
        answers = []
        for _ in range(runs):
            try:
                answers.append(agent.ask(facts, agent.allowed(facts))[0])
            except Exception as error:
                # Pe AWS, o eroare trece pe reguli; aici o numărăm ca răspuns greșit al AI-ului.
                answers.append(f"eroare: {error}")
        good = sum(answer in correct for answer in answers)
        totals["reguli"] += runs * (rule in correct)
        totals["AI"] += good
        print(f"{name}: reguli {'corect' if rule in correct else 'GREȘIT (' + rule + ')'}, AI {good}/{runs}")
        for wrong in sorted({a for a in answers if a not in correct}):
            print(f"    AI greșit: {wrong}")
    for who, good in totals.items():
        print(f"{who}: {good}/{runs * len(CASES)} ({100 * good / (runs * len(CASES)):.0f}%)")


if __name__ == "__main__":
    main(int(sys.argv[1]) if len(sys.argv) > 1 else 5)
