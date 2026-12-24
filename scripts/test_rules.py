#!/usr/bin/env python3
"""Testy dekoderów i reguł Wazuha.

Każdy przypadek z wazuh/tests/*.yml przepuszcza swoje logi przez
`wazuh-logtest -U reguła:poziom:dekoder` w jednej sesji. Logtest sprawdza,
czy OSTATNI log dał oczekiwaną regułę, poziom i dekoder.

Wymaga działającego managera Wazuha z wgranymi naszymi plikami:

    sudo python3 scripts/test_rules.py
"""

import os
import re
import subprocess
import sys
from pathlib import Path

import yaml

# Zmienna WAZUH_LOGTEST pozwala podmienić program (np. na atrapę).
LOGTEST = os.environ.get("WAZUH_LOGTEST", "/var/ossec/bin/wazuh-logtest")
REPO = Path(__file__).resolve().parent.parent
TESTS_DIR = REPO / "wazuh" / "tests"
RULES_FILE = REPO / "wazuh" / "rules" / "local_rules.xml"
DECODERS_FILE = REPO / "wazuh" / "decoders" / "local_decoder.xml"

# Reguły, których logtest nie umie przetestować, z powodem.
NOT_TESTABLE = {
    "100100": "FIM: zdarzenia syscheck, nie linie logu",
    "100101": "FIM: zdarzenia syscheck, nie linie logu",
    "100102": "FIM: zdarzenia syscheck, nie linie logu",
    "100103": "FIM: zdarzenia syscheck, nie linie logu",
    "100104": "FIM: zdarzenia syscheck, nie linie logu",
}


def expand_logs(logs):
    """Rozwija wpisy {repeat: N, line: ...} w N jednakowych linii."""
    for entry in logs:
        if isinstance(entry, dict):
            for _ in range(entry["repeat"]):
                yield entry["line"]
        else:
            yield entry

def blank_if_none(value):
    """null w YAML-u = pusto, czyli „żadna reguła nie pasuje”.

    Nie `value or ""`: poziom 0 to poprawna wartość (np. reguła 31108),
    a `0 or ""` dałoby pusty napis.
    """
    return "" if value is None else value

def run_case(case):
    """Przepuszcza logi przypadku przez logtest. Zwraca (czy_zgodne, wyjście)."""
    expected = [blank_if_none(case["rule"]), blank_if_none(case["level"]), case["decoder"]]
    lines = list(expand_logs(case["logs"]))
    proc = subprocess.run(
        [LOGTEST, "-U", ":".join(str(v) for v in expected)],
        input="\n".join(lines) + "\n",
        capture_output=True,
        text=True,
        timeout=120,
    )
    output = proc.stdout + proc.stderr
    # wazuh-logtest przy zgodnym wyniku kończy się kodem równym liczbie pustych pól
    # (obejście dla runtests.py Wazuha): 0 dla zwykłego testu, 2 dla "żadna reguła".
    # Kod 1 to niezgodność, ale jedno puste pole też dałoby 1, więc sprawdzamy też napis.
    ok = proc.returncode == expected.count("") and "Unit test OK" in last_result(output)
    return ok, output


def last_result(output):
    """Fragment wyjścia logtestu dla ostatniego logu: od fazy 2 do końca."""
    start = output.rfind("**Phase 2")
    return output[start:].strip() if start != -1 else output.strip()


def rule_ids(path):
    """ID wszystkich reguł z pliku.

    Regex zamiast parsera XML, jak w coverage.py Wazuha: plik reguł ma kilka
    elementów <group> na najwyższym poziomie, więc nie jest poprawnym XML-em.
    """
    text = path.read_text(encoding="utf-8")
    return set(re.findall(r'^\s*<rule\s+id="(\d+)"', text, re.MULTILINE))


def parent_decoders(path):
    """Nazwy dekoderów-rodziców, czyli tych bez <parent>."""
    text = path.read_text(encoding="utf-8")
    blocks = re.findall(r'<decoder\s+name="([^"]+)"\s*>(.*?)</decoder>', text, re.DOTALL)
    return {name for name, body in blocks if "<parent>" not in body}


def coverage_problems(cases):
    """Reguły i dekodery bez testu oraz nieaktualne wyjątki."""
    all_rules = rule_ids(RULES_FILE)
    tested_rules = {str(case["rule"]) for case in cases if case["rule"] is not None}
    tested_decoders = {case["decoder"] for case in cases}

    problems = []
    for rule in sorted(all_rules - tested_rules - NOT_TESTABLE.keys()):
        problems.append(f"reguła {rule} nie ma testu")
    for name in sorted(parent_decoders(DECODERS_FILE) - tested_decoders):
        problems.append(f"dekoder {name} nie ma testu")
    for rule in sorted(NOT_TESTABLE.keys() - all_rules):
        problems.append(f"NOT_TESTABLE zawiera {rule}, a takiej reguły nie ma")
    return problems


def main():
    files = [Path(p) for p in sys.argv[1:]] or sorted(TESTS_DIR.glob("*.yml"))
    if not files:
        print(f"Brak plików z testami w {TESTS_DIR}")
        return 1

    passed, failed, all_cases = 0, [], []
    for path in files:
        print(f"== {path}")
        cases = yaml.safe_load(path.read_text(encoding="utf-8"))
        all_cases.extend(cases)
        for case in cases:
            ok, output = run_case(case)
            if ok:
                passed += 1
                print(f"  OK    {case['name']}")
            else:
                failed.append(case["name"])
                print(f"  BŁĄD  {case['name']}")
                print(f"        oczekiwano: reguła {case['rule']}, poziom {case['level']}, "
                      f"dekoder {case['decoder']}")
                print("        wynik logtestu dla ostatniego logu:")
                for line in last_result(output).splitlines():
                    print(f"          {line}")

    print(f"\n{passed} zgodnych, {len(failed)} niezgodnych")

    # Pokrycie sprawdzamy tylko dla pełnego zestawu (bez argumentów);
    # pojedynczy plik podany ręcznie z definicji nie pokrywa wszystkiego.
    problems = [] if sys.argv[1:] else coverage_problems(all_cases)
    if problems:
        print("\nBraki w pokryciu testami:")
        for problem in problems:
            print(f"  - {problem}")

    return 1 if failed or problems else 0


if __name__ == "__main__":
    sys.exit(main())
