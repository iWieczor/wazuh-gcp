[← README](../README.md)

# Operacje

Codzienna obsługa serwera: panel, powiadomienia, heartbeat, retencja i koszty, a na końcu powiązane repozytoria.
Komendy używają zmiennych `WAZUH_PROJECT` i `WAZUH_ZONE` ([README](../README.md#wymagania)).

- [Panel](#panel)
- [Powiadomienia (Slack)](#powiadomienia-slack)
- [Heartbeat (dead man's switch)](#heartbeat-dead-mans-switch)
- [Retencja alertów](#retencja-alertów)
- [Koszty](#koszty)
- [Agent AI](#agent-ai)
- [Powiązane zmiany w repozytorium Inkwell](#powiązane-zmiany-w-repozytorium-inkwell)

## Panel

```bash
gcloud compute start-iap-tunnel wazuh 443 --local-host-port=localhost:8443 \
  --project="$WAZUH_PROJECT" --zone="$WAZUH_ZONE"
```
Następnie `https://localhost:8443`, użytkownik `admin`. Certyfikat jest self-signed, więc przeglądarka ostrzeże.

Hasło `admin` jest w Vaulcie (`vault_wazuh_admin_password`) i w menedżerze haseł właściciela.
Instalator losuje własne, ale każdy przebieg `manager.yml` sprawdza hasło przez API indexera
(`/_plugins/_security/authinfo`): 200 = zgodne, 401 = ustawia hasło z Vaulta narzędziem
`wazuh-passwords-tool.sh`, które aktualizuje też Filebeat. Zmiana hasła = edycja Vaulta i PR.
Hasło z `/root/wazuh-install-files.tar` jest po pierwszym deployu nieaktualne.

## Powiadomienia (Slack)

Alerty od poziomu 12 (`wazuh_slack_alert_level`) trafiają na kanał `#wazuh-alerty` przez wbudowaną
integrację Wazuha (`wazuh-integratord`, skrypt `/var/ossec/integrations/slack`) i Incoming Webhook Slacka.
Z własnych reguł to dziś 100103, 100104, 100118, 100121, 100130, 100140, 100152, 100153, 100156, 100158, 100159, 100160
i 100162([tabele reguł](reguly.md#własne-reguły)). Każdy alert to osobna wiadomość (integracja nie ma limitu
jak `email_maxperhour`), dlatego próg jest wysoki: niższy zamieniłby kanał w szum.

- Adres webhooka jest w Vaulcie (`vault_wazuh_slack_webhook_url`). Kto go zna, może pisać na kanał,
  więc zadanie z szablonem `ossec.conf` ma `no_log` (domyślnie włączone), a adres nie trafia do logów CI.
- Blok `<integration>` jest w szablonie `ossec.conf.j2` w warunku `{% if %}`: pusty adres = brak bloku
  na serwerze. Adres przechodzi przez filtr `| e`, więc znaki specjalne XML nie zepsują pliku.
- Aplikacja Slack jest utworzona ręcznie (api.slack.com/apps). Odtworzenie: nowa aplikacja z manifestu
  poniżej, Incoming Webhooks → Add New Webhook → `#wazuh-alerty`, nowy adres do Vaulta.
  ```yaml
  display_information:
    name: Wazuh
  features:
    bot_user:
      display_name: Wazuh
      always_online: false
  oauth_config:
    scopes:
      bot:
        - incoming-webhook
  ```

Test: plik `/usr/local/bin/k3s-wazuh-test` na k3s-master (reguła 100103) daje dwie wiadomości:
utworzenie i usunięcie.
```bash
gcloud compute ssh k3s-master --tunnel-through-iap --project=devops-automation-514010 \
  --zone=europe-central2-a --command="sudo touch /usr/local/bin/k3s-wazuh-test"
gcloud compute ssh k3s-master --tunnel-through-iap --project=devops-automation-514010 \
  --zone=europe-central2-a --command="sudo rm /usr/local/bin/k3s-wazuh-test"
```

## Heartbeat (dead man's switch)

Integracja Slacka działa tylko wtedy, gdy działa Wazuh. Gdy padnie manager, indexer albo cała maszyna,
na `#wazuh-alerty` jest cisza, która wygląda jak spokojny dzień. Dlatego serwer co 5 minut sam sprawdza
potok i melduje się w zewnętrznej usłudze [healthchecks.io](https://healthchecks.io) (plan darmowy).
Alarm podnosi healthchecks.io, nie Wazuh, więc przychodzi także wtedy, gdy maszyna w ogóle nie działa.

Skrypt `/usr/local/sbin/wazuh-heartbeat` (timer `wazuh-heartbeat.timer`, pierwszy przebieg 10 min po starcie
maszyny) sprawdza:

| Co | Próg (`defaults/main.yml`) |
|---|---|
| usługi `wazuh-manager`, `wazuh-indexer`, `wazuh-dashboard` | muszą działać |
| aktywne agenty (`agent_control -l`, bez managera) | `wazuh_heartbeat_min_agents`: 3 |
| nowe alerty w `wazuh-alerts-*` | `wazuh_heartbeat_max_silence_min`: 30 min bez alertu = problem |
| kanarek detekcji (reguła 100161) | `wazuh_heartbeat_canary_max_silence_min`: 40 min bez kanarka = audyt API nie dociera albo nie działa CronJob `wazuh-canary/canary` |
| zajętość dysku `/` | `wazuh_heartbeat_disk_max_pct`: 85% (indexer przy 95% przestaje przyjmować alerty) |

Próg ciszy dobrany pomiarem (20.12.2026): w każdym 30-minutowym okienku z ostatniej doby było od 10
do 6017 alertów, ani jednego pustego.

- Wszystko OK: ping. Problem: `/fail` z listą problemów (widoczna w healthchecks.io i w `journalctl -u wazuh-heartbeat`).
  Brak pingu przez 5 min + 15 min zapasu (Period / Grace): alarm.
- Powiadomienia (e-mail i Slack przez aplikację healthchecks.io, niezależną od webhooka Wazuha) przychodzą
  przy zmianie stanu: raz przy awarii, raz po powrocie.
- Adres pingu jest w Vaulcie (`vault_wazuh_heartbeat_url`), na serwerze w `/etc/wazuh-heartbeat.env` (0600).
  Kto go zna, może meldować się za serwer i zagłuszyć alarm.
- Check w healthchecks.io jest utworzony ręcznie. Odtworzenie: Add Check, Period 5 min, Grace 15 min,
  integracje e-mail i Slack, nowy adres pingu do Vaulta.

Test (20.12.2026): zatrzymanie panelu daje alarm z treścią `wazuh-dashboard nie działa`, uruchomienie: powrót.
```bash
sudo systemctl stop wazuh-dashboard && sudo systemctl start wazuh-heartbeat.service
sudo systemctl start wazuh-dashboard && sudo systemctl start wazuh-heartbeat.service
```

## Retencja alertów

Alerty są przechowywane **30 dni** (`wazuh_alerts_retention_days`), potem usuwane automatycznie:

- **indexer:** polityka ISM `wazuh-alerts-retention` usuwa indeksy `wazuh-alerts-*` starsze niż 30 dni.
  Indeksy `wazuh-states-*` (inwentarz, podatności) to bieżący stan agentów i nie są objęte.
- **manager:** cron usuwa pliki w `/var/ossec/logs/alerts` i `archives` starsze niż 30 dni.

Okres wynika z zasady ograniczenia przechowywania z RODO: alerty zawierają adresy IP i loginy, czyli dane osobowe.
Projekt nie podlega PCI DSS (12 miesięcy) ani KRI. Przy obecnym ruchu (6–30 MB dziennie) to poniżej 1 GB.

Baza podatności (`/var/ossec/queue/vd`, około 14 GB) ma stały rozmiar i nie jest objęta retencją.
Przy zajętości dysku 95% indexer przestaje przyjmować alerty. Heartbeat alarmuje już od 85% ([Heartbeat](#heartbeat-dead-mans-switch)),
a od 90% także reguła 100140.

## Koszty

Głównym kosztem jest maszyna działająca 24/7. Gdy nie jest potrzebna:
```bash
gcloud compute instances stop wazuh  --project="$WAZUH_PROJECT" --zone="$WAZUH_ZONE"
gcloud compute instances start wazuh --project="$WAZUH_PROJECT" --zone="$WAZUH_ZONE"
```
Zatrzymana maszyna nalicza tylko koszt dysku. Agenty przez jakiś czas buforują zdarzenia; przy dłuższej
przerwie część z nich przepada.

Przed celowym zatrzymaniem maszyny wstrzymaj check w healthchecks.io (Pause), a po starcie go wznów.
Inaczej przyjdzie alarm, zresztą słuszny: zatrzymany Wazuh niczego nie monitoruje.

## Agent AI

[wazuh-ai-agent](https://github.com/iWieczor/wazuh-ai-agent): lokalny agent na komputerze z GPU (Ollama,
`qwen3:8b`), który ocenia alerty od poziomu 12 i wysyła analizy na osobny kanał `#wazuh-ai`. Agent sam
pobiera alerty z indexera przez tunel IAP; Wazuh o nim nie wie (brak bloku `<integration>`), więc wyłączony
komputer z agentem nie wpływa na serwer ani na powiadomienia na `#wazuh-alerty`.

Po stronie tego repo:

- **`tofu/iam.tf`:** konto `wazuh-ai-reader` (podszywanie się właściciela, tunel IAP, `compute.osLogin`
  bez sudo na maszynie). Uprawnienie na maszynie jest odtwarzane razem z nią, więc jest na liście
  dozwolonych usunięć w kontroli planu `restore.yml`. Sprawdzone z komputera agenta: `sudo` niedostępne,
  brak dostępu do `/var/ossec/logs/alerts`.
- **`ansible/roles/wazuh_manager/tasks/ai_reader.yml`:** rola `wazuh_ai_read` (odczyt `wazuh-alerts-*`),
  przypisanie i użytkownik `wazuh-ai` z hasłem z Vaulta. Każdy przebieg sprawdza logowanie i rolę; po
  odbudowie (narzędzie do haseł wgrywa użytkowników z pliku) odtwarza użytkownika. Drugi przebieg
  deployu: `changed=0`. Sprawdzone (403): `wazuh-states-*`, zapis do `wazuh-alerts-*`, lista
  użytkowników indexera, ustawienia klastra. Ryzyko szczątkowe: wbudowana rola OpenSearch `own_index`
  pozwala zapisać indeks o nazwie `wazuh-ai`; alertów to nie dotyczy.

## Powiązane zmiany w repozytorium Inkwell

- rola `wazuh_agent`, playbook `wazuh-agents.yml`, krok w CI i import w `site.yml` **przed** `k3s.yml`
  (czujnik przed tym, co obserwuje). Rola czeka na zakończenie cloud-init (blokada apt na świeżej maszynie),
  a brak połączenia z managerem daje ostrzeżenie zamiast błędu (fail-open),
- rola `k3s_server` przy pierwszej instalacji k3s tworzy pusty `audit.log`, restartuje agenta i czeka do 3 min
  na „Analyzing file … audit.log”, dopiero potem instaluje k3s,
- VPC peering `to-wazuh` opisany w roli `gcp_network`,
- hasło rejestracji agentów w Vaulcie (`vault_wazuh_registration_password`),
- lista adresów administratora `admin_cidrs` zamiast jednego adresu,
- Traefik z `externalTrafficPolicy: Local` (rola `k3s_server`): prawdziwe IP klienta w `X-Forwarded-For`.
  Ruch z internetu wchodzi tylko przez mastera, a workery nie odpowiadają na 80/443,
- logi logowania do aplikacji (`blog/signals.py`): sygnały `user_login_failed` i `user_logged_in`,
  JSON z polami `event`, `srcuser`, `srcip`, bez haseł, z testami,
- polityka audytu API w roli `k3s_server` (drop-in `config.yaml.d/audit.yaml` + `audit-policy.yaml`,
  handler restartujący k3s); `ci.yml` nie uruchamia `k3s.yml`, więc po zmianie polityki trzeba raz
  ręcznie `ansible-playbook playbooks/k3s.yml`. Poziom `Request` (z treścią) mają pody,
  `pods/ephemeralcontainers`, workloady z `apps` i `batch` oraz RBAC; sekrety tylko `Metadata` (bez treści),
- master dołącza do grupy `k3s-master` (`wazuh_agent_group: "inkwell,k3s-master"` w `group_vars/role_k3s_master.yml`).
