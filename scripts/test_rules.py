#!/usr/bin/env python3
"""Testy dekoderów i reguł Wazuha.

Każdy przypadek z wazuh/tests/*.yml przepuszcza swoje logi przez
`wazuh-logtest -U reguła:poziom:dekoder` w jednej sesji. Logtest sprawdza,
czy OSTATNI log dał oczekiwaną regułę, poziom i dekoder.

Wymaga działającego managera Wazuha z wgranymi naszymi plikami:

    sudo python3 scripts/test_rules.py
"""

import os
import subprocess
import sys
from pathlib import Path

import yaml

# Zmienna WAZUH_LOGTEST pozwala podmienić program (np. na atrapę).
LOGTEST = os.environ.get("WAZUH_LOGTEST", "/var/ossec/bin/wazuh-logtest")
TESTS_DIR = Path(__file__).resolve().parent.parent / "wazuh" / "tests"


def expand_logs(logs):
    """Rozwija wpisy {repeat: N, line: ...} w N jednakowych linii."""
    for entry in logs:
        if isinstance(entry, dict):
            for _ in range(entry["repeat"]):
                yield entry["line"]
        else:
            yield entry


def run_case(case):
    """Przepuszcza logi przypadku przez logtest. Zwraca (czy_zgodne, wyjście)."""
    expected = f'{case["rule"]}:{case["level"]}:{case["decoder"]}'
    lines = list(expand_logs(case["logs"]))
    proc = subprocess.run(
        [LOGTEST, "-U", expected],
        input="\n".join(lines) + "\n",
        capture_output=True,
        text=True,
        timeout=120,
    )
    return proc.returncode == 0, proc.stdout + proc.stderr


def last_result(output):
    """Fragment wyjścia logtestu dla ostatniego logu: od fazy 2 do końca."""
    start = output.rfind("**Phase 2")
    return output[start:].strip() if start != -1 else output.strip()


def main():
    files = [Path(p) for p in sys.argv[1:]] or sorted(TESTS_DIR.glob("*.yml"))
    if not files:
        print(f"Brak plików z testami w {TESTS_DIR}")
        return 1

    passed, failed = 0, []
    for path in files:
        print(f"== {path}")
        for case in yaml.safe_load(path.read_text(encoding="utf-8")):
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
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
