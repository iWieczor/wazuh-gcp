#!/usr/bin/env bash
# Heartbeat (dead man's switch). Uruchamiany co 5 min przez wazuh-heartbeat.timer.
# Wszystko OK: ping do healthchecks.io. Problem: /fail z listą problemów.
# Brak pingu (maszyna leży, timer nie działa): healthchecks.io alarmuje sam.
# Bez set -e: chcemy sprawdzić wszystko i zgłosić wszystkie problemy naraz.
set -uo pipefail

# shellcheck source=/dev/null
source /etc/wazuh-heartbeat.env  # HEARTBEAT_URL, MIN_AGENTS, MAX_SILENCE_MIN, CANARY_MAX_SILENCE_MIN, DISK_MAX_PCT

CERTS=/etc/wazuh-indexer/certs
problems=()

for svc in wazuh-manager wazuh-indexer wazuh-dashboard; do
  systemctl is-active --quiet "$svc" || problems+=("$svc nie działa")
done

# Linie agentów kończą się na ", Active"; manager ma "Active/Local", więc się nie liczy.
active=$(/var/ossec/bin/agent_control -l 2>/dev/null | grep -c ', Active$')
[ "$active" -ge "$MIN_AGENTS" ] || problems+=("aktywnych agentów: $active (oczekiwano >= $MIN_AGENTS)")

# Liczba alertów w indexerze z ostatnich $1 minut; $2 = ID reguły (puste = wszystkie).
# Pusty wynik = indexer nie odpowiedział.
count_alerts() {
  local filter="{\"range\":{\"timestamp\":{\"gte\":\"now-$1m\"}}}"
  [ -z "${2:-}" ] || filter+=",{\"term\":{\"rule.id\":\"$2\"}}"
  curl -s --max-time 20 --cacert "$CERTS/root-ca.pem" \
      --cert "$CERTS/admin.pem" --key "$CERTS/admin-key.pem" \
      -H 'Content-Type: application/json' "https://127.0.0.1:9200/wazuh-alerts-*/_count" \
      -d "{\"query\":{\"bool\":{\"filter\":[$filter]}}}" \
    | python3 -c 'import sys,json; print(json.load(sys.stdin)["count"])' 2>/dev/null
}

# Czy potok działa do końca: nowe alerty w indexerze w ostatnich MAX_SILENCE_MIN minutach.
count=$(count_alerts "$MAX_SILENCE_MIN")
if [ -z "$count" ]; then
  problems+=("indexer nie odpowiada na _count")
elif [ "$count" -eq 0 ]; then
  problems+=("brak nowych alertów w indexerze od ${MAX_SILENCE_MIN} min")
else
  # Kanarek (100161): inne źródła mogą działać, choć audyt API ucichł.
  canary=$(count_alerts "$CANARY_MAX_SILENCE_MIN" 100161)
  if [ -z "$canary" ]; then
    problems+=("indexer nie odpowiada na _count (kanarek)")
  elif [ "$canary" -eq 0 ]; then
    problems+=("brak kanarka 100161 od ${CANARY_MAX_SILENCE_MIN} min: audyt API k3s nie dociera do Wazuha")
  fi
fi

disk=$(df --output=pcent / | tail -1 | tr -dc '0-9')
[ "$disk" -lt "$DISK_MAX_PCT" ] || problems+=("dysk zajęty w ${disk}% (próg ${DISK_MAX_PCT}%)")

if [ ${#problems[@]} -eq 0 ]; then
  curl -fsS -m 10 --retry 3 -o /dev/null "$HEARTBEAT_URL"
else
  printf '%s\n' "${problems[@]}" | tee /dev/stderr \
    | curl -fsS -m 10 --retry 3 -o /dev/null --data-binary @- "$HEARTBEAT_URL/fail"
fi
