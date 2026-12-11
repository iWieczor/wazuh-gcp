# wazuh-gcp

Serwer [Wazuh](https://wazuh.com) (SIEM/XDR) w osobnym projekcie Google Cloud, monitorujący klaster k3s
aplikacji [Inkwell](https://github.com/mariuszderda/inkwell-app). Cała infrastruktura i konfiguracja
serwera są opisane w Ansible: od pustego projektu do działającego Wazuha z agentami i własnymi regułami
jednym poleceniem, w około 10 minut. Dekodery i reguły są sprawdzane automatycznymi testami w GitHub Actions
na tymczasowym managerze Wazuha, zanim trafią na serwer.

## Architektura

```
projekt wazuh-lab-516914                           projekt devops-automation-514010 (Inkwell)
wazuh-vpc 10.20.0.0/24                             inkwell-vpc 10.10.0.0/24
┌──────────────────────────────┐                  ┌──────────────────────────────────┐
│ VM "wazuh" 10.20.0.10        │   VPC peering    │ k3s-master                       │
│  indexer + manager + panel   │◄────────────────►│ k3s-worker-1    agenty Wazuha    │
│  Ubuntu 24.04                │  1514/1515 TCP   │ k3s-worker-2                     │
└──────────────▲───────────────┘                  └──────────────────────────────────┘
               │ tunel IAP (SSH 22, panel 443)
               │ brak publicznie otwartych portów
             admin
```

Agenty są instalowane przez rolę `wazuh_agent` w repozytorium Inkwell, więc CI kolegi i jego automatyczna
odbudowa klastra (watchdog) instalują je same. To repo odpowiada za drugą stronę: serwer, sieć, reguły
i konfigurację agentów.

| Element | Ustawienie |
|---|---|
| Maszyna | `e2-custom-4-8192`: 4 vCPU i 8 GB RAM (oficjalne minimum all-in-one), 60 GB `pd-balanced`, swap 4 GB |
| Firewall | 1514/1515 tylko z podsieci klastra `10.10.0.0/24`; 22 i 443 tylko z zakresu IAP `35.235.240.0/20` |
| Dostęp administracyjny | wyłącznie tunel IAP, autoryzacja przez IAM Google, bez publicznego SSH i panelu |
| Rejestracja agentów | wymagane hasło (`authd.pass`); agent o tej samej nazwie zastępuje stary wpis, więc odbudowa klastra nie zostawia duplikatów |
| Sekrety | Ansible Vault (AES-256), osobne hasło dla tego repo |

## Co jest monitorowane

Konfiguracja grupy agentów `inkwell` ([`wazuh/shared/inkwell/agent.conf`](wazuh/shared/inkwell/agent.conf)),
rozsyłana przez managera automatycznie:

- **integralność plików (FIM)** w czasie rzeczywistym: `/etc/rancher/k3s/` (konfiguracja klastra) i `/usr/local/bin/` (binarki k3s).
  Dla katalogu k3s `report_changes="no"`: Wazuh zgłasza zmianę, ale nie wysyła treści pliku, bo `k3s.yaml` zawiera tokeny i klucze;
- **logi usług k3s** z journald (`k3s.service` na masterze, `k3s-agent.service` na workerach);
- **logi kontenerów** z namespace'u `inkwell` (`/var/log/containers/*_inkwell_*.log`):
  - JSON z Django (python-json-logger): własny dekoder `inkwell-cri` i reguły 100110–100118,
    w tym logowania do aplikacji z prawdziwym IP klienta (logger `blog.auth`),
  - logi dostępowe gunicorna: wbudowany dekoder `web-accesslog` i wbudowane reguły `311xx`
    (błędy 4xx/5xx, próby SQL injection, XSS, path traversal, skanery). Sondy `kube-probe` są pomijane (reguła 31108, poziom 0);
- domyślnie w Wazuhu: logowania SSH, audyt konfiguracji systemu (SCA), podatności pakietów,
  rozłączenie agenta (reguła 504; tak wykrywamy też awarię całego węzła).

### Własne dekodery

[`wazuh/decoders/local_decoder.xml`](wazuh/decoders/local_decoder.xml):

| Dekoder | Źródło | Pola |
|---|---|---|
| `inkwell-cri` (+ `inkwell-cri-json`) | logi kontenerów, linie z JSON-em z Django | wszystkie klucze JSON: `levelname`, `name`, `message`, `status_code`, … |
| `k3s` (+ `k3s-klog`) | journald k3s, format klog: `E1208 10:15:42.123456  1234 plik.go:123] …` | `log_level` (I/W/E/F), `klog_source`, `message` |
| `k3s` (+ `k3s-logrus`) | journald k3s, format logrus: `time="…" level=error msg="…"` | `log_level`, `message` |

Dekodery k3s używają wyrażeń PCRE2 (`type="pcre2"`), bo format klog z nawiasem `]` jest w natywnej
składni Wazuha (OS_Regex, bez nawrotów) trudny do opisania.

### Własne reguły

[`wazuh/rules/local_rules.xml`](wazuh/rules/local_rules.xml), zakres ID `100100–100199`.

**Integralność konfiguracji k3s (FIM)**

| ID | Poziom | Zdarzenie | MITRE ATT&CK |
|---|---|---|---|
| 100100 | 10 | zmiana pliku w `/etc/rancher/k3s/` | T1543 |
| 100101 | 10 | nowy plik w `/etc/rancher/k3s/` | |
| 100102 | 10 | usunięty plik z `/etc/rancher/k3s/` | |
| 100103 | 12 | zmiana binarki lub skryptu k3s w `/usr/local/bin/` | T1554 |

Wbudowane alerty FIM mają niskie poziomy (5–7). Zmiana konfiguracji klastra jest ważniejsza niż zmiana
zwykłego pliku, więc reguły podnoszą jej poziom.

**Aplikacja Django**

| ID | Poziom | Zdarzenie | MITRE ATT&CK |
|---|---|---|---|
| 100110 | 5 | log `ERROR` z Django | |
| 100111 | 10 | log `CRITICAL` z Django | |
| 100112 | 6 | Django odrzuciło podejrzane żądanie (logger `django.security.*`, np. `DisallowedHost`) | T1595 |
| 100113 | 10 | 10 zdarzeń 100112 w 10 min, czyli prawdopodobne skanowanie | T1595 |
| 100114 | 10 | „Readiness database check failed”: aplikacja straciła połączenie z Postgresem | |

`DisallowedHost` to w praktyce boty skanujące internet: wysyłają żądania z adresem IP zamiast domeny
w nagłówku `Host`. Pojedyncze trafienia co kilka minut są normalne. Reguła 100113 reaguje dopiero na gęstszą serię.

**Logowanie do aplikacji** (logger `blog.auth`, pola `srcip` i `srcuser`)

| ID | Poziom | Zdarzenie | MITRE ATT&CK |
|---|---|---|---|
| 100115 | 6 | nieudane logowanie | |
| 100116 | 10 | 5 nieudanych logowań z jednego IP w 2 min, czyli zgadywanie hasła | T1110.001 |
| 100117 | 3 | udane logowanie (ślad audytowy: kto i skąd) | |
| 100118 | 12 | udane logowanie z IP, które w ciągu 10 min wywołało 100116, czyli zgadywanie się udało | T1110 |

Django loguje adres klienta i login pod nazwami `srcip` i `srcuser`. Dekoder JSON Wazuha traktuje te
klucze jak pola standardowe (`src/analysisd/decoders/plugins/json_decoder.c`), co daje geolokalizację IP
w panelu, korelację `<same_srcip />` i zgodność z wbudowanym skryptem blokowania `firewall-drop`.
Reguły mają standardowe grupy `authentication_failed`, `authentication_failures` i `authentication_success`,
więc trafiają do statystyk logowań w panelu obok SSH. Wszystkie alerty logowania: `rule.groups:authentication`.

**Wrażliwe pliki** (logi dostępowe gunicorna)

| ID | Poziom | Zdarzenie | MITRE ATT&CK |
|---|---|---|---|
| 100120 | 10 | próba pobrania wrażliwego pliku (`.env`, `.git`, klucze, zrzuty bazy), także w podkatalogu i z parametrami | T1552.001 |
| 100121 | 13 | taki plik został zwrócony z kodem 200, czyli możliwy wyciek | T1552.001 |

Reguła 100120 jest podpięta pod 31100, 31108 i 31511. Dwie ostatnie mają poziom 0, a takie reguły Wazuh
sprawdza przed wszystkimi innymi, więc bez nich udane żądania i ruch z `wget` omijałyby naszą regułę.

**Klaster k3s (journald)**

| ID | Poziom | Zdarzenie | MITRE ATT&CK |
|---|---|---|---|
| 100130 | 12 | k3s kończy działanie błędem krytycznym (`fatal`/`panic`, klog `F`) | |
| 100131 | 8 | pod z namespace'u `inkwell` w CrashLoopBackOff (powtórki tego samego poda wyciszone na 10 min) | |
| 100132 | 8 | nie można pobrać obrazu kontenera, `ImagePullBackOff`/`ErrImagePull` (powtórki tego samego poda wyciszone na 10 min) | |
| 100133 | 10 | kubelet usuwa pody z powodu braku zasobów (eviction) | |
| 100134 | 6 | odrzucone żądanie do API k3s (nieprawidłowy token) | T1110 |
| 100135 | 10 | 10 zdarzeń 100134 w 2 min, czyli możliwe zgadywanie tokenów | T1110 |
| 100136 | 10 | węzeł odrzucony przez k3s („Node password rejected”) | |
| 100137 | 5 | pozostałe `level=error` z k3s (logrus) | |
| 100138, 100139 | 1 | powtórka 100131 lub 100132 dla tego samego poda; poniżej progu zapisu alertów | |

Zwykłe błędy klog (`E…`) celowo nie mają reguły. W działającym klastrze to kilkadziesiąt do ponad stu linii
dziennie bez znaczenia (konflikty wersji obiektów, brak metryk HPA tuż po starcie, kubelet czytający
limity zakończonego poda). Zostają przy wbudowanej regule 1002 (poziom 2, poniżej progu alertu).
Reguły obejmują tylko komunikaty, które k3s wypisuje przy domyślnym poziomie logowania. Na przykład
„Node is NotReady” jest logowane dopiero przy `-v=2`, dlatego awarię węzła wykrywa reguła 504 (rozłączenie agenta).

Reguły korelujące dla logów aplikacji (100113, 100116, 100118) mają opcję `<global_frequency />`,
czyli zliczają zdarzenia ze wszystkich agentów razem. Pody `web` działają na kilku węzłach, a liczy się
ruch do całej aplikacji. Reguła 100135 jej nie potrzebuje, bo API k3s działa tylko na masterze.

### Pułapki znalezione przy pisaniu reguł

- **Pre-dekoder Wazuha źle tnie znacznik czasu containerd.** Linie w `/var/log/containers/` zaczynają się od
  `2026-12-08T10:30:34.338187909Z stdout F `. Wazuh rozpoznaje to jako ISO 8601, ale zakłada stałą długość
  32 znaków (`…000000+00:00`), a containerd ma 30 (9 cyfr i `Z`). Ucina więc dwa znaki za dużo i do
  dekoderów trafia `F <treść>`. Dlatego `inkwell-cri` szuka `^F `, a we wbudowanym `web-accesslog` pojawia się
  bezsensowne pole `srcip2: 'F'`. Źródło: `src/analysisd/cleanevent.c`.
- **Reguły główne muszą mieć poziom > 2.** Reguły bez `if_sid` są sprawdzane od najwyższego poziomu,
  a przy równym poziomie w kolejności wczytania (lokalne na końcu). Wbudowana reguła 1002 (poziom 2) reaguje
  na słowa w rodzaju „error” i przechwyciłaby nasze zdarzenia, gdyby reguły główne miały poziom 0–2.
  Dlatego nie ma tu typowego „cichego rodzica” z poziomem 0. Źródło: `src/analysisd/rules_list.c`.
- **Wbudowane reguły z ogólnymi frazami też potrafią wyprzedzić nasze.** Reguła 2501 (poziom 5) reaguje
  na „login failed” (bez rozróżniania wielkości liter) i przechwytywała „Login failed” z Django, dopóki
  100115 miała ten sam poziom 5. Dlatego 100115 ma poziom 6. Przy nowej regule warto sprawdzić
  w `wazuh-logtest`, czy w fazie 3 pojawia się nasze ID, a nie wbudowane.
- **Korelacja domyślnie działa tylko w obrębie jednego agenta.** `frequency` i `if_matched_sid` liczą
  wyłącznie zdarzenia z tego samego agenta, chyba że reguła ma `<global_frequency />`
  (`src/analysisd/eventinfo.c`). Bez tej opcji próg brute-force rósł z liczbą podów `web` (przy dwóch podach
  alarm padł dopiero przy 9. próbie), a 100118 nie zadziałałaby, gdyby udane logowanie trafiło na inny węzeł.
- **`frequency="10"` oznacza dokładnie 10 zdarzeń** (sprawdzone w `wazuh-logtest` 4.14.11).
- **`wazuh-logtest` nie zapisuje alertów i nie odróżnia agentów.** „Alert to be generated” znaczy tylko,
  że log wygenerowałby alert. Problemu z korelacją między agentami logtest nie pokaże, bo wszystkie linie
  w sesji pochodzą z jednego źródła. Reguły korelujące trzeba sprawdzić na prawdziwych logach (sekcja „Test reguły”).
- **Prawdziwe IP klienta wymaga `externalTrafficPolicy: Local` w Traefiku.** Przy domyślnym `Cluster`
  ServiceLB k3s podmienia adres źródłowy (SNAT), więc aplikacja widzi adres wewnętrzny. Django bierze
  **ostatni** wpis `X-Forwarded-For`, czyli ten dopisany przez Traefika; wcześniejsze może podrobić klient.
- **Log dostępowy gunicorna domyślnie zawiera adres Traefika, nie klienta.** Wbudowane reguły webowe widziały
    więc wszystkich klientów pod jednym adresem, a `firewall-drop` zablokowałby Traefika. Inkwell podmienia adres
    w `gunicorn.conf.py` na ostatni wpis `X-Forwarded-For`.

## Struktura repozytorium

```
ansible/
  ansible.cfg
  requirements.yml               kolekcja google.cloud 1.10.2
  inventory/
    hosts.yml                    serwer "wazuh" (SSH przez IAP)
    group_vars/all/main.yml      parametry projektu: sieć, maszyna, wersja Wazuha
    group_vars/all/vault.yml     sekrety (zaszyfrowane)
    group_vars/wazuh_managers/   ustawienia połączenia SSH przez tunel IAP
  playbooks/
    infra.yml                    sieć, podsieć, firewall, maszyna, peering   (localhost → API GCP)
    manager.yml                  swap, instalacja, konfiguracja Wazuha       (SSH przez IAP)
    site.yml                     infra.yml + manager.yml
    teardown.yml                 usunięcie wszystkiego (z potwierdzeniem)
  roles/
    wazuh_infra/
    wazuh_manager/
wazuh/
  shared/inkwell/agent.conf      konfiguracja agentów z grupy inkwell
  decoders/local_decoder.xml     własne dekodery
  rules/local_rules.xml          własne reguły
  tests/rules.yml                przypadki testowe: logi → oczekiwana reguła, poziom, dekoder
scripts/
  test_rules.py                  uruchamia testy przez wazuh-logtest i sprawdza pokrycie
.github/workflows/
  rules.yml                      CI: instaluje managera Wazuha 4.14 i uruchamia testy
```

## Wymagania

- konto Google z dostępem do projektu `wazuh-lab-516914` i zalogowany `gcloud`,
- Python 3 i Ansible (`ansible-core`),
- hasło do Ansible Vault tego repo (od właściciela, przez menedżer haseł).

## Przygotowanie (raz)

```bash
cd ansible
ansible-galaxy collection install -r requirements.yml -p ./collections

# hasło do Vaulta
read -rsp "Hasło Vaulta wazuh-gcp: " P; echo
printf '%s' "$P" > ~/.ansible/vault_pass_wazuh; unset P
chmod 600 ~/.ansible/vault_pass_wazuh

# sprawdzenie
ansible-inventory --graph
ansible localhost -m debug -a "msg={{ wazuh_registration_password | length }}"   # długość hasła, nie jego treść
```

`vault.yml` zawiera `vault_wazuh_registration_password`: to samo hasło rejestracji agentów co w Vaulcie
repozytorium Inkwell. Edycja: `EDITOR=nano ansible-vault edit inventory/group_vars/all/vault.yml`.

### Logowanie do GCP

- `infra.yml` używa tokenu z `gcloud auth print-access-token`, czyli konta zalogowanego w `gcloud`.
  Dzięki temu nie koliduje z `application-default`, które w repo Inkwell jest ustawione na konto serwisowe `ansible`.
- `manager.yml` łączy się przez SSH tunelem IAP (`ProxyCommand` z `gcloud compute start-iap-tunnel`).
  Maszyna ma włączony OS Login: o dostępie decyduje IAM, a nazwa użytkownika pochodzi z profilu OS Login
  (`gcloud compute os-login describe-profile`). Lokalnie ustawia ją zmienna `WAZUH_SSH_USER`.

## Użycie

Zawsze z katalogu `ansible`:

```bash
ansible-playbook playbooks/site.yml       # wszystko
ansible-playbook playbooks/infra.yml      # tylko infrastruktura GCP
ansible-playbook playbooks/manager.yml    # tylko serwer i konfiguracja Wazuha
```

Playbooki są idempotentne: drugie uruchomienie z rzędu daje `changed=0`.

### Zmiana reguł, dekoderów lub konfiguracji agentów

1. Zbierasz prawdziwe próbki logów z węzła. Dla journald `journalctl -u k3s -o short` daje linie dokładnie
   w formacie, w jakim agent wysyła je do managera.
2. Na nowej gałęzi dopisujesz przypadki testowe do `wazuh/tests/rules.yml` i edytujesz plik w `wazuh/`.
3. Push i PR: GitHub Actions uruchamia testy na tymczasowym managerze. Produkcyjny serwer nie jest dotykany.
4. Gdy CI jest zielone: merge i `ansible-playbook playbooks/manager.yml`. Po zmianie dekoderów potrzebny jest
   restart managera (robi go handler).
5. Reguły korelujące między agentami (`<global_frequency />`) sprawdzasz dodatkowo na prawdziwych logach
   (sekcja „Test reguły”), bo logtest tego nie potrafi.

Do szybkich prób przed napisaniem testu nadal przydaje się ręczny `sudo /var/ossec/bin/wazuh-logtest`
na managerze: faza 2 pokazuje dekoder i pola, faza 3 regułę.

Zabezpieczenia przed zepsuciem działającego serwera:
- `agent.conf` jest sprawdzany przez `verify-agent-conf` przed wgraniem. Plik z błędem nie trafia na serwer.
  Manager sam roześle poprawny plik agentom, a agenty zrestartują się same.
- Dekodery i reguły są sprawdzane przez `wazuh-analysisd -t` przy **każdym** przebiegu, nie tylko po zmianie.
    Gdy test nie przejdzie, playbook przywraca poprzednie pliki i kończy się błędem. Na dysku zostaje
    poprawna konfiguracja, więc manager wstanie także po restarcie maszyny.
- Zmiany w `ossec.conf` są stosowane (test i restart) przed wgraniem reguł, żeby błąd w regułach nie zgubił restartu.

### Automatyczne testy reguł

Workflow rules.yml uruchamia się przy każdym PR-ze, przed każdym wdrożeniem oraz ręcznie („Run workflow”). Na czystej maszynie GitHuba z Ubuntu 24.04 instaluje pakiet `wazuh-manager` z gałęzi 4.14
(tej samej co na serwerze; bez indexera i panelu), wgrywa nasze pliki, sprawdza je `wazuh-analysisd -t`,
uruchamia managera i testy. Sprawdza też agent.conf przez verify-agent-conf.

Każdy przypadek w [`wazuh/tests/rules.yml`](wazuh/tests/rules.yml) to ciąg logów przepuszczony przez
`wazuh-logtest -U reguła:poziom:dekoder` w jednej sesji. Logtest porównuje wynik **ostatniego** logu
z oczekiwanym; wcześniejsze logi budują historię dla reguł korelujących (np. 4 nieudane logowania przed piątym).
Każda reguła ma też osobny test z jednym logiem.

```yaml
- name: 5 nieudanych logowań z jednego IP, czyli brute-force
  logs:
    - repeat: 5          # ta sama linia 5 razy
      line: |-           # tekst dosłowny: znaki ", ' i \ bez escapowania
        2026-12-08T15:00:01.000000000Z stdout F {"levelname": "WARNING", ...}
  rule: 100116
  level: 10
  decoder: inkwell-cri   # nazwa dekodera-rodzica, tak jak w fazie 2 logtestu
```

Skrypt sprawdza też **pokrycie**: każda reguła z `local_rules.xml` i każdy dekoder-rodzic musi mieć test,
inaczej CI jest czerwone („reguła 100140 nie ma testu”). Wyjątki (reguły FIM 100100–100103, bo zdarzenia
syscheck to nie linie logu) są w słowniku `NOT_TESTABLE` w skrypcie, razem z powodem.

Uruchomienie na serwerze (logtest niczego nie zapisuje, więc to bezpieczne):
```bash
sudo python3 scripts/test_rules.py              # wszystkie testy + pokrycie
sudo python3 scripts/test_rules.py inny.yml     # wybrany plik, bez sprawdzania pokrycia
```
Sam skrypt da się sprawdzić bez Wazuha, podstawiając atrapę logtestu:
`WAZUH_LOGTEST=/ścieżka/do/atrapy python3 scripts/test_rules.py`.

Drugi workflow, [`ansible.yml`](.github/workflows/ansible.yml), sprawdza składnię playbooków i uruchamia `ansible-lint`.
Oba checki (`rules` i `ansible`) są wymagane: czerwone CI blokuje merge do `main`.

### Panel

```bash
gcloud compute start-iap-tunnel wazuh 443 --local-host-port=localhost:8443 \
  --project=wazuh-lab-516914 --zone=europe-central2-a
```
Następnie `https://localhost:8443`, użytkownik `admin`. Certyfikat jest self-signed, więc przeglądarka ostrzeże.

Hasło `admin` generuje instalator. Odczyt:
```bash
gcloud compute ssh wazuh --tunnel-through-iap --project=wazuh-lab-516914 --zone=europe-central2-a \
  -- "sudo tar -O -xf /root/wazuh-install-files.tar wazuh-install-files/wazuh-passwords.txt" | grep -A1 "'admin'"
```

### Test reguły

Z repozytorium Inkwell:
```bash
ansible role_k3s_master -m command -a "touch /etc/rancher/k3s/test-wazuh" --become   # alert 100101
ansible role_k3s_master -m command -a "rm /etc/rancher/k3s/test-wazuh" --become      # alert 100102
```
W panelu: **Threat Hunting**, wyszukiwanie `rule.id:100101`.

Odrzucone żądanie do API k3s (z adresu na liście `admin_cidrs`):
```bash
curl -sk -H "Authorization: Bearer zly-token" https://<IP k3s-master>:6443/api   # 401, alert 100134
```

Logowanie do aplikacji: 5 razy złe hasło na `https://inkwell-app.duckdns.org/login/`, potem poprawne.
Oczekiwany wynik: 4× 100115, przy 5. próbie 100116, po udanym logowaniu 100118, wszystkie z Twoim publicznym IP.

Reguły dla logów Django i k3s sprawdzają automatyczne testy (sekcja wyżej). Prawdziwy alert w panelu bez udziału aplikacji da się wywołać plikiem testowym, który agent potraktuje
jak log kontenera (na dowolnym węźle Inkwell):

```bash
sudo touch /var/log/containers/wazuhtest_inkwell_test.log
sleep 70   # agent co minutę szuka nowych plików pasujących do wzorca
echo "$(date -u +%Y-%m-%dT%H:%M:%S.000000000Z) stdout F "'{"levelname": "WARNING", "name": "blog.auth", "message": "Login failed", "event": "login_failed", "srcuser": "test", "srcip": "203.0.113.7"}' \
  | sudo tee -a /var/log/containers/wazuhtest_inkwell_test.log      # alert 100115
sudo rm /var/log/containers/wazuhtest_inkwell_test.log
```

Wszystkie alerty własnych reguł w panelu: `rule.groups:inkwell`.

## Wdrożenie automatyczne (CD)

Po merge'u do `main` workflow [`deploy.yml`](.github/workflows/deploy.yml) uruchamia testy Ansible i reguł,
a po ich sukcesie `manager.yml`, ale dopiero po zatwierdzeniu w GitHubie (środowisko `wazuh`, Actions → „Review deployments”).
`infra.yml` zostaje ręczne, bo wymagałby uprawnień do sieci i maszyn.

- **Bez kluczy w sekretach:** GitHub loguje się do GCP przez Workload Identity Federation. GCP przyjmuje
  token tylko z tego repo i tylko z zadania w środowisku `wazuh` (warunek dostawcy `github`).
- **Konto `github-deploy`** ma tylko: tunel IAP, odczyt maszyn i SSH z sudo przez OS Login na maszynie `wazuh`.
- **SSH:** runner tworzy klucz na jeden przebieg i rejestruje go w OS Login na 30 minut.
- **Hasło do Vaulta** jest sekretem środowiska `wazuh`, więc widzi je tylko zatwierdzone zadanie.

Maszyna działa bez konta serwisowego (`--no-service-account`), bo Wazuh nie korzysta z API Google.
Dzięki temu root na maszynie nie daje żadnego dostępu do projektu GCP.

## Odtworzenie od zera

```bash
ansible-playbook playbooks/teardown.yml   # pyta o potwierdzenie (wpisz USUN)
ansible-playbook playbooks/site.yml
```

`teardown.yml` usuwa maszynę z dyskiem, peering, wszystkie reguły firewalla w sieci, podsieć i sieć,
w kolejności wymaganej przez GCP. Nie rusza projektu Inkwell. **Historia alertów przepada.**

Wynik testu (8.12.2026):

| Etap | Czas |
|---|---|
| `teardown.yml` | TODO |
| `site.yml` od pustego projektu do działającego Wazuha | 10 min 25 s |
| ponowna rejestracja agentów | TODO (automatycznie / wymagała ręcznego wymuszenia) |
| peering `to-wazuh` po stronie Inkwell | TODO (wrócił do ACTIVE sam / wymagał odtworzenia) |

Po odbudowie instalator generuje nowe hasło `admin` i nowy certyfikat panelu.

## Bezpieczeństwo: decyzje

- **Brak publicznych portów.** SSH i panel są dostępne tylko przez IAP, a o dostępie decyduje IAM, nie adres IP.
  Zmienny domowy adres IP administratora nie ma znaczenia.
- **Agenty tylko z sieci klastra** (`10.10.0.0/24`, przez peering), z hasłem rejestracji.
- **Hasła nie trafiają do logów**: zadania z sekretami mają `no_log: true`.
- **Treść plików k3s nie opuszcza węzłów** (`report_changes="no"`).
- **Maszyna i peering są tworzone przez `gcloud` tylko wtedy, gdy ich brakuje.** Ansible nie modyfikuje
  działającego serwera; zmiana typu maszyny lub dysku to świadoma, ręczna decyzja.
- Projekt nie ma sieci `default` (usunięta: jej reguły otwierały SSH i RDP na cały internet). <!-- TODO: usuń tę linię, jeśli sieć default została -->

## Retencja alertów

Alerty są przechowywane **30 dni** (`wazuh_alerts_retention_days`), potem usuwane automatycznie:

- **indexer:** polityka ISM `wazuh-alerts-retention` usuwa indeksy `wazuh-alerts-*` starsze niż 30 dni.
  Indeksy `wazuh-states-*` (inwentarz, podatności) to bieżący stan agentów i nie są objęte.
- **manager:** cron usuwa pliki w `/var/ossec/logs/alerts` i `archives` starsze niż 30 dni.

Okres wynika z zasady ograniczenia przechowywania z RODO: alerty zawierają adresy IP i loginy, czyli dane osobowe.
Projekt nie podlega PCI DSS (12 miesięcy) ani KRI. Przy obecnym ruchu (6–30 MB dziennie) to poniżej 1 GB.

Baza podatności (`/var/ossec/queue/vd`, około 14 GB) ma stały rozmiar i nie jest objęta retencją.
Przy zajętości dysku 95% indexer przestaje przyjmować alerty, więc zajętość warto obserwować (`df -h /`).

## Koszty

Głównym kosztem jest maszyna działająca 24/7. Gdy nie jest potrzebna:
```bash
gcloud compute instances stop wazuh  --project=wazuh-lab-516914 --zone=europe-central2-a
gcloud compute instances start wazuh --project=wazuh-lab-516914 --zone=europe-central2-a
```
Zatrzymana maszyna nalicza tylko koszt dysku. Agenty przez jakiś czas buforują zdarzenia; przy dłuższej
przerwie część z nich przepada.

## Powiązane zmiany w repozytorium Inkwell

- rola `wazuh_agent`, playbook `wazuh-agents.yml`, krok w CI i import w `site.yml`,
- VPC peering `to-wazuh` opisany w roli `gcp_network`,
- hasło rejestracji agentów w Vaulcie (`vault_wazuh_registration_password`),
- lista adresów administratora `admin_cidrs` zamiast jednego adresu,
- Traefik z `externalTrafficPolicy: Local` (rola `k3s_server`): prawdziwe IP klienta w `X-Forwarded-For`.
  Ruch z internetu wchodzi tylko przez mastera, a workery nie odpowiadają na 80/443,
- logi logowania do aplikacji (`blog/signals.py`): sygnały `user_login_failed` i `user_logged_in`,
  JSON z polami `event`, `srcuser`, `srcip`, bez haseł, z testami.

## Dalsze kroki

- password spraying (różne loginy z jednego IP, T1110.003): reguła z `<same_srcip />`, `<different_srcuser />`
  i `<global_frequency />`. Uwagi z analizy `src/analysisd/eventinfo.c`: `different_srcuser` liczy wcześniejsze
  zdarzenia z loginem **innym niż bieżące**, a nie liczbę różnych loginów; nowa reguła musi mieć poziom 11,
  bo przy poziomie 10 wyprzedzi ją 100116 (wczytana wcześniej); 100118 trzeba przestawić z `if_matched_sid 100116`
  na `if_matched_group authentication_failures`, żeby łapała też sukces po sprayingu,
- logi PostgreSQL (`FATAL: password authentication failed`) i nieudane backupy `pg-backup`: oba źródła
  są już zbierane, brakuje reguł,
- automatyczne blokowanie IP po 100116 (active response, skrypt `firewall-drop`). Do przemyślenia: blokować
  na masterze (tam wchodzi ruch z internetu), z czasem wygaśnięcia blokady i z wyjątkiem dla adresów administratora,
- audit log Kubernetesa (API serwera k3s),
- Cloud Audit Logs z projektu Inkwell przez Pub/Sub,
