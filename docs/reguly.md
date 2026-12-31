[← README](../README.md)

# Reguły i dekodery

Co Wazuh zbiera z klastra Inkwell, jakie ma własne reguły i jak je zmieniać oraz testować.
Nieoczywiste zachowania Wazuha i k3s: [Pułapki](pulapki-wazuha.md). Alerty od poziomu 12 trafiają
na Slacka, niższe widać tylko w panelu ([Powiadomienia](operacje.md#powiadomienia-slack)).

- [Co jest monitorowane](#co-jest-monitorowane)
- [Własne dekodery](#własne-dekodery)
- [Własne reguły](#własne-reguły)
- [Zmiana reguł, dekoderów lub konfiguracji agentów](#zmiana-reguł-dekoderów-lub-konfiguracji-agentów)
- [Automatyczne testy reguł](#automatyczne-testy-reguł)
- [Test na prawdziwych logach](#test-na-prawdziwych-logach)

## Co jest monitorowane

Konfiguracja grupy agentów `inkwell` ([`wazuh/shared/inkwell/agent.conf`](../wazuh/shared/inkwell/agent.conf)),
rozsyłana przez managera automatycznie:

- **integralność plików (FIM)** w czasie rzeczywistym: `/etc/rancher/k3s/` (konfiguracja klastra) i `/usr/local/bin/` (binarki k3s).
  Dla katalogu k3s `report_changes="no"`: Wazuh zgłasza zmianę, ale nie wysyła treści pliku, bo `k3s.yaml` zawiera tokeny i klucze;
  Do tego katalogi, z których k3s i kubelet same uruchamiają manifesty: `server/manifests` (master)
  i `agent/pod-manifests` (każdy węzeł) w `/var/lib/rancher/k3s/`.- **logi usług k3s** z journald (`k3s.service` na masterze, `k3s-agent.service` na workerach);
- **logi kontenerów** z namespace'u `inkwell` (`/var/log/containers/*_inkwell_*.log`):
  - JSON z Django (python-json-logger): własny dekoder `inkwell-cri` i reguły 100110–100118,
    w tym logowania do aplikacji z prawdziwym IP klienta (logger `blog.auth`),
  - logi dostępowe gunicorna: wbudowany dekoder `web-accesslog` i wbudowane reguły `311xx`
    (błędy 4xx/5xx, próby SQL injection, XSS, path traversal, skanery). Sondy `kube-probe` są pomijane (reguła 31108, poziom 0);
- domyślnie w Wazuhu: logowania SSH, audyt konfiguracji systemu (SCA), podatności pakietów,
  rozłączenie agenta (reguła 504; tak wykrywamy też awarię całego węzła);
- **audyt API Kubernetesa** (kube-apiserver k3s): zdarzenia audytu w formacie JSON, zbierane z mastera
  (grupa agentów `k3s-master`, [`wazuh/shared/k3s-master/agent.conf`](../wazuh/shared/k3s-master/agent.conf)).
  Polityka audytu jest po stronie Inkwella (rola `k3s_server`). Tak wykrywamy działania w API, których
  nie widać ani w gunicornie, ani w journaldzie: exec do podów, odczyt sekretów, uprzywilejowane pody, zmiany RBAC.

## Własne dekodery

[`wazuh/decoders/local_decoder.xml`](../wazuh/decoders/local_decoder.xml):

| Dekoder | Źródło | Pola |
|---|---|---|
| `inkwell-cri` (+ `inkwell-cri-json`) | logi kontenerów, linie z JSON-em z Django | wszystkie klucze JSON: `levelname`, `name`, `message`, `status_code`, … |
| `k3s` (+ `k3s-klog`) | journald k3s, format klog: `E1208 10:15:42.123456  1234 plik.go:123] …` | `log_level` (I/W/E/F), `klog_source`, `message` |
| `k3s` (+ `k3s-logrus`) | journald k3s, format logrus: `time="…" level=error msg="…"` | `log_level`, `message` |

Dekodery k3s używają wyrażeń PCRE2 (`type="pcre2"`), bo format klog z nawiasem `]` jest w natywnej
składni Wazuha (OS_Regex, bez nawrotów) trudny do opisania.

## Własne reguły

[`wazuh/rules/local_rules.xml`](../wazuh/rules/local_rules.xml), zakres ID `100100–100199`.

### Integralność konfiguracji k3s (FIM)

| ID | Poziom | Zdarzenie | MITRE ATT&CK |
|---|---|---|---|
| 100100 | 10 | zmiana pliku w `/etc/rancher/k3s/` | T1543 |
| 100101 | 10 | nowy plik w `/etc/rancher/k3s/` | |
| 100102 | 10 | usunięty plik z `/etc/rancher/k3s/` | |
| 100103 | 12 | zmiana, dodanie lub usunięcie binarki lub skryptu k3s w `/usr/local/bin/` | T1554 |
| 100104 | 12 | zmiana, dodanie lub usunięcie manifestu w `server/manifests` lub `agent/pod-manifests` | T1610 |

Wbudowane alerty FIM mają niskie poziomy (5–7). Zmiana konfiguracji klastra jest ważniejsza niż zmiana
zwykłego pliku, więc reguły podnoszą jej poziom.

### Aplikacja Django

| ID | Poziom | Zdarzenie | MITRE ATT&CK |
|---|---|---|---|
| 100110 | 5 | log `ERROR` z Django | |
| 100111 | 10 | log `CRITICAL` z Django | |
| 100112 | 6 | Django odrzuciło podejrzane żądanie (logger `django.security.*`, np. `DisallowedHost`) | T1595 |
| 100113 | 10 | 10 zdarzeń 100112 w 10 min, czyli prawdopodobne skanowanie | T1595 |
| 100114 | 10 | „Readiness database check failed”: aplikacja straciła połączenie z Postgresem | |

`DisallowedHost` to w praktyce boty skanujące internet: wysyłają żądania z adresem IP zamiast domeny
w nagłówku `Host`. Pojedyncze trafienia co kilka minut są normalne. Reguła 100113 reaguje dopiero na gęstszą serię.

### Logowanie do aplikacji

Logger `blog.auth`, pola `srcip` i `srcuser`.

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

### Wrażliwe pliki

Logi dostępowe gunicorna.

| ID | Poziom | Zdarzenie | MITRE ATT&CK |
|---|---|---|---|
| 100120 | 10 | próba pobrania wrażliwego pliku (`.env`, `.git`, klucze, zrzuty bazy), także w podkatalogu i z parametrami | T1552.001 |
| 100121 | 13 | taki plik został zwrócony z kodem 200, czyli możliwy wyciek | T1552.001 |

Reguła 100120 jest podpięta pod 31100, 31108 i 31511. Dwie ostatnie mają poziom 0, a takie reguły Wazuh
sprawdza przed wszystkimi innymi, więc bez nich udane żądania i ruch z `wget` omijałyby naszą regułę.

### Klaster k3s (journald)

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

### Serwer Wazuha

| ID | Poziom | Zdarzenie | MITRE ATT&CK |
|---|---|---|---|
| 100140 | 12 | partycja serwera zajęta w co najmniej 90% (`df -P` co 6 min, powtórki wyciszone na godzinę) | |

Wbudowana reguła 531 reaguje dopiero na 100% i ma poziom 7, a indexer przestaje przyjmować alerty przy 95%.

### Audyt API Kubernetesa

Dekoder wbudowany `json`, grupa `k8s_audit`, zakres ID 100150–100169.

| ID | Poziom | Zdarzenie | MITRE ATT&CK |
|---|---|---|---|
| 100150 | 10 | `kubectl exec`/`attach` do poda z adresu spoza automatyzacji | T1609 |
| 100151 | 10 | udany odczyt sekretów (get, list, watch; code 200) spoza automatyzacji, także tokenem konta serwisowego | T1552.007 |
| 100152 | 12 | uprzywilejowany kontener (także initContainers) w podzie, Deploymencie, DaemonSecie, StatefulSecie, ReplicaSecie, Jobie lub CronJobie, przy create/update/patch, spoza automatyzacji, także tokenem konta serwisowego | T1611 |
| 100153 | 12 | utworzenie lub zmiana (`create`/`update`/`patch`) `ClusterRoleBinding` lub `RoleBinding` spoza automatyzacji, także tokenem konta serwisowego | T1098 |
| 100154 | 0 | wyjątek od 100151: kontrolery TLS (`cert-manager`, `cert-manager-cainjector`, `cert-manager-webhook`, `kube-system:traefik`) | |
| 100155 | 0 | wyjątek od 100151: Helm (`kube-system:helm-*`) czyta własne wydania, tylko `list` z selektorem `owner=helm` w `kube-system` i `cert-manager` | |
| 100156 | 12 | utworzenie lub zmiana `ClusterRole` lub `Role` spoza automatyzacji, także tokenem konta serwisowego | T1098 |
| 100157 | 10 | zmiana RBAC z 100153/100156 przez Helma (`kube-system:helm-*`): ślad w panelu, bez Slacka | |
| 100158 | 12 | 10 zmian 100157 w 5 min, czyli Helm przebudowuje uprawnienia (oczekiwane przy odbudowie); powtórki wyciszone na 10 min | |
| 100159 | 12 | pod łączy się z API przez loopback hosta (`hostNetwork` na węźle sterującym), omija wyciszenie automatyzacji | T1610 |
| 100160 | 12 | pod lub workload z dostępem do węzła (`hostPath`, `hostPID`, `hostIPC`, `hostNetwork`), także bez `privileged`, spoza automatyzacji | T1611 |
| 100161 | 3 | kanarek detekcji: konto `wazuh-canary:canary` czyta sztuczny sekret, dowód że audyt API dociera do Wazuha | |
| 100162 | 12 | utworzenie lub zmiana `HelmChart` lub `HelmChartConfig` spoza automatyzacji: k3s instaluje chart z prawami cluster-admin | T1610 |
| 100163 | 0 | wyjątek od 100151: Prometheus Operator obserwuje sekrety w klastrze, tylko `watch` | |
| 100164 | 0 | wyjątek od 100151: Prometheus Operator czyta (`get`) własne sekrety w `monitoring` | |

Sygnałem jest **czynność**, a nie samo źródło: firewall i tak wpuszcza na API tylko adresy z `admin_cidrs`
i ruch wewnętrzny. `sourceIPs` służy do **wyciszenia automatyzacji**: kontrolery k3s działają w procesie k3s
i łączą się przez localhost, więc ten jeden warunek wycisza je wszystkie. Wykluczony jest jeszcze tylko
`system:node:*` (kubelety czytają sekrety swoich podów, ogranicza je NodeRestriction).

Konta serwisowe **nie są wyciszane hurtem**: typowy atak na Kubernetesa to przejęty pod i jego token
(`/var/run/secrets/kubernetes.io/serviceaccount/token`), z adresu poda `10.42.x.x`. Komponenty, które legalnie
czytają sekrety z adresu poda, mają wyjątki 100154 i 100155, ustalone na podstawie pomiaru audit.log (18.12.2026).
Wyjątki są regułami-dziećmi z poziomem 0, więc `wazuh-logtest` pokazuje, który wyjątek wyciszył zdarzenie.
Nowy alert 100151 od konta serwisowego najpierw się wyjaśnia (co to za komponent i po co czyta sekrety),
a dopiero potem ewentualnie dopisuje do wyjątków.

## Zmiana reguł, dekoderów lub konfiguracji agentów

1. Zbierasz prawdziwe próbki logów z węzła. Dla journald `journalctl -u k3s -o short` daje linie dokładnie
   w formacie, w jakim agent wysyła je do managera.
2. Na nowej gałęzi dopisujesz przypadki testowe do `wazuh/tests/rules.yml` i edytujesz plik w `wazuh/`.
3. Push i PR: GitHub Actions uruchamia testy na tymczasowym managerze. Produkcyjny serwer nie jest dotykany.
4. Gdy CI jest zielone: merge. `deploy.yml` wdroży zmiany po zatwierdzeniu w środowisku `wazuh`.
   Restart managera po zmianie reguł lub dekoderów robi handler.
5. Reguły korelujące między agentami (`<global_frequency />`) sprawdzasz dodatkowo na prawdziwych logach
   (sekcja [Test na prawdziwych logach](#test-na-prawdziwych-logach)), bo logtest tego nie potrafi.

Do szybkich prób przed napisaniem testu nadal przydaje się ręczny `sudo /var/ossec/bin/wazuh-logtest`
na managerze: faza 2 pokazuje dekoder i pola, faza 3 regułę.

### Zabezpieczenia przed zepsuciem działającego serwera

- `ossec.conf` z szablonu przechodzi w CI `wazuh-analysisd -t` i start managera przy każdym PR-ze
  i przed każdym wdrożeniem (`deploy.yml` wywołuje `rules.yml`). Błąd w szablonie zatrzyma deploy,
  zanim dotknie serwera.
- `agent.conf` jest sprawdzany przez `verify-agent-conf` przed wgraniem. Plik z błędem nie trafia na serwer.
  Manager sam roześle poprawny plik agentom, a agenty zrestartują się same.
- `ossec.conf`, dekodery i reguły są sprawdzane razem przez `wazuh-analysisd -t` przy **każdym** przebiegu,
  nie tylko po zmianie. Gdy test nie przejdzie, playbook przywraca poprzednie wersje wszystkich trzech plików
  i kończy się błędem. Na dysku zostaje poprawna konfiguracja, więc manager wstanie także po restarcie maszyny.
- Zmiana hasła rejestracji (`authd.pass`) jest stosowana (restart) przed wgraniem konfiguracji,
  żeby błąd w regułach nie zgubił restartu.

## Automatyczne testy reguł

Workflow `rules.yml` uruchamia się przy każdym PR-ze, przed każdym wdrożeniem, co tydzień oraz ręcznie
(„Run workflow”). Na czystej maszynie GitHuba z Ubuntu 24.04 instaluje pakiet `wazuh-manager` w wersji
z `wazuh/VERSION` (tej samej co na serwerze; bez indexera i panelu), wgrywa `ossec.conf` wyrenderowany z szablonu roli
`wazuh_manager` oraz nasze dekodery i reguły, sprawdza je `wazuh-analysisd -t`, uruchamia managera i testy.
Sprawdza też `agent.conf` przez `verify-agent-conf`. CI renderuje szablon z wartościami domyślnymi roli
zamiast sekretów z Vaulta: bez integracji ze Slackiem i z `use_password no`. Na reguły to nie wpływa.

Każdy przypadek w [`wazuh/tests/rules.yml`](../wazuh/tests/rules.yml) to ciąg logów przepuszczony przez
`wazuh-logtest -U reguła:poziom:dekoder` w jednej sesji. Logtest porównuje wynik **ostatniego** logu
z oczekiwanym; wcześniejsze logi budują historię dla reguł korelujących (np. 4 nieudane logowania przed piątym).
Każda reguła ma też osobny test z jednym logiem.

### Testy negatywne

`rule: null` i `level: null` oznaczają „żadna reguła nie pasuje”, np. exec z localhostu
albo `delete` na obiekcie RBAC. Wyjątki (reguły-dzieci z poziomem 0, np. 100154) testuje się, oczekując ich ID
i `level: 0`: test sprawdza wtedy nie tylko ciszę, ale też jej powód. Pułapka: przy zgodnym wyniku
`wazuh-logtest` kończy się kodem **równym liczbie pustych pól** (`::json` daje 2; obejście dla wewnętrznego
`runtests.py` Wazuha), więc skrypt sprawdza i kod wyjścia, i napis „Unit test OK”. Nowy test zaczyna się od
czerwonego CI: najpierw testy (muszą paść), potem poprawka (zielone). Nowy **mechanizm** testowy sprawdza się
testem, który celowo musi się nie udać.

### Kiedy testy są pomijane

Testy reguł są pomijane tylko wtedy, gdy PR zmienia wyłącznie pliki, które na pewno nie wpływają na reguły
(README, `docs/`, `tofu/`). Lista w `rules.yml` celowo wymienia pliki, przy których wolno pominąć testy, a nie te,
przy których trzeba je uruchomić: nowy, nieprzewidziany plik uruchomi testy, zamiast je po cichu pominąć.

### Format testu i pokrycie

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
inaczej CI jest czerwone (np. „reguła 100140 nie ma testu”). Wyjątki (reguły FIM 100100–100104, bo zdarzenia
syscheck to nie linie logu) są w słowniku `NOT_TESTABLE` w skrypcie, razem z powodem.

Uruchomienie na serwerze (logtest niczego nie zapisuje, więc to bezpieczne):
```bash
sudo python3 scripts/test_rules.py              # wszystkie testy + pokrycie
sudo python3 scripts/test_rules.py inny.yml     # wybrany plik, bez sprawdzania pokrycia
```
Sam skrypt da się sprawdzić bez Wazuha, podstawiając atrapę logtestu:
`WAZUH_LOGTEST=/ścieżka/do/atrapy python3 scripts/test_rules.py`.

## Test na prawdziwych logach

Z repozytorium Inkwell:
```bash
ansible role_k3s_master -m command -a "touch /etc/rancher/k3s/test-wazuh" --become   # alert 100101
ansible role_k3s_master -m command -a "rm /etc/rancher/k3s/test-wazuh" --become      # alert 100102
```
W panelu: **Threat Hunting**, wyszukiwanie `rule.id:100101`.

Odrzucone żądanie do API k3s (z adresu na liście `admin_cidrs`):
```bash
TOKEN=niepoprawny
curl -sk -H "Authorization: Bearer $TOKEN" https://<IP k3s-master>:6443/api   # 401, alert 100134
```

Logowanie do aplikacji: 5 razy złe hasło na `https://inkwell-app.duckdns.org/login/`, potem poprawne.
Oczekiwany wynik: 4× 100115, przy 5. próbie 100116, po udanym logowaniu 100118, wszystkie z Twoim publicznym IP.

Prawdziwy alert w panelu bez udziału aplikacji da się wywołać plikiem testowym, który agent potraktuje
jak log kontenera (na dowolnym węźle Inkwell):

```bash
sudo touch /var/log/containers/wazuhtest_inkwell_test.log
sleep 70   # agent co minutę szuka nowych plików pasujących do wzorca
echo "$(date -u +%Y-%m-%dT%H:%M:%S.000000000Z) stdout F "'{"levelname": "WARNING", "name": "blog.auth", "message": "Login failed", "event": "login_failed", "srcuser": "test", "srcip": "203.0.113.7"}' \
  | sudo tee -a /var/log/containers/wazuhtest_inkwell_test.log      # alert 100115
sudo rm /var/log/containers/wazuhtest_inkwell_test.log
```

Wszystkie alerty własnych reguł w panelu: `rule.groups:inkwell`.
