# wazuh-gcp

Serwer [Wazuh](https://wazuh.com) (SIEM/XDR) w osobnym projekcie Google Cloud, monitorujący klaster k3s
aplikacji [Inkwell](https://github.com/mariuszderda/inkwell-app). Infrastruktura GCP (sieć, maszyna,
konta serwisowe, IAM, Workload Identity Federation, API) jest opisana w OpenTofu, a konfiguracja serwera
w Ansible. Zmiany infrastruktury przechodzą przez PR z `tofu plan` w komentarzu i są stosowane po merge'u,
po ręcznym zatwierdzeniu. Dekodery i reguły są sprawdzane automatycznymi testami w GitHub Actions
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
| Rejestracja agentów | wymagane hasło (`authd.pass`); agent o tej samej nazwie zastępuje stary wpis tylko wtedy, gdy stary jest rozłączony od ponad 5 min (`agents_disconnection_time` 2m + `disconnected_time` 5m), więc odbudowa nie zostawia duplikatów, a hasło nie pozwala przejąć działającego agenta |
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
- **audyt API Kubernetesa** (kube-apiserver k3s): zdarzenia audytu w formacie JSON, zbierane z mastera
    (grupa agentów `k3s-master`, [`wazuh/shared/k3s-master/agent.conf`](wazuh/shared/k3s-master/agent.conf)).
    Polityka audytu jest po stronie Inkwella (rola `k3s_server`). Tak wykrywamy działania w API, których
    nie widać ani w gunicornie, ani w journaldzie: exec do podów, odczyt sekretów, uprzywilejowane pody, zmiany RBAC.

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

**Audyt API Kubernetesa** (dekoder wbudowany `json`, grupa `k8s_audit`, zakres ID 100150–100169)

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
- **Tożsamość nie odróżnia atakującego od automatyzacji.** Z `k3s.yaml` wszyscy są `system:admin`/`system:masters`,
  a CI i watchdog wołają `k3s kubectl` lokalnie na masterze, więc są tym samym użytkownikiem i tym samym certem
  (`credential-id`). Jedyny czysty wyróżnik to `sourceIPs`: automatyzacja = `127.0.0.1`, atak z zewnątrz = jego adres.
  Uwaga: sourceIPs to lista [X-Forwarded-For…, X-Real-Ip, adres połączenia], a wszystko poza ostatnim wpisem ustawia 
  klient nagłówkami. Dlatego reguły sprawdzają tylko ostatni wpis.
  Ostatniego wpisu nie da się podrobić z sieci (TCP/TLS wymaga pakietu zwrotnego), a być `127.0.0.1` może tylko ktoś już
  na masterze — co łapią inne czujniki (logowanie SSH, FIM na `/etc/rancher/k3s`). Detekcja jest więc warstwowa.
- **`kubectl exec` to `verb=get`** (websocket, k3s 1.37), nie `create`. Reguła kotwiczy na
  `objectRef.subresource=exec`, nigdy na verbie. Exec loguje też dwa etapy (`ResponseStarted` + `ResponseComplete`
  z tym samym `auditID`) — żeby nie dublować alertu, `ResponseStarted` jest w `omitStages` polityki,
  a reguły pinują `stage=ResponseComplete`.
- **Pola zagnieżdżone Wazuh trzyma jako string w zapisie repr Pythona** (apostrofy, `True`), nie JSON-owym.
  Co gorsza `wazuh-logtest` w fazie 2 pokazuje właśnie ten repr, a reguła dopasowuje do wartości przechowywanej
  (cudzysłowy, `true`). Wzorce na `requestObject.*` muszą więc być odporne na cudzysłów i wielkość liter,
  np. `privileged['"]?\s*:\s*['"]?[Tt]rue`. `sourceIPs` to też string-tablica (`['IP']`) dopasowywana `pcre2`.
- **Limit ~64 KB na zdarzenie.** Duży `requestObject` poda (deployment z wieloma kontenerami) może zostać ucięty,
  wtedy parser JSON go nie odczyta i reguła 100152 cicho nie zadziała.
- **Pody z workloadów tworzą kontrolery z localhostu**, więc człowieka widać tylko na etapie Deploymentu/Joba.
  Dlatego polityka audytu musi mieć poziom `Request` dla `apps` i `batch`, a reguła 100152 sprawdza surowy log
  (`<match>`), a nie pola `requestObject.*`.
- **Dwa silniki wyrażeń regularnych.** `<field>` bez atrybutu `type` używa OS_Regex, w którym `|` dzieli
  **cały** wzorzec na osobne wzorce, a nawiasów do grupowania nie ma: `^(get|list)$` to błąd składni
  (`Syntax error on tag 'verb'`, analysisd nie wstaje). Poprawnie `^get$|^list$` (kotwice przy każdej
  alternatywie) albo `type="pcre2"`. Grupy, `(?:…)` i lookahead działają tylko w PCRE2.
- **Czujnik musi startować przed tym, co obserwuje.** Logcollector czyta nowy plik od końca, czyli tylko linie
  dopisane po starcie. `only-future-events no` nie pomaga nowemu agentowi, bo wznawia od zakładki z poprzedniego
  zatrzymania, a nowy agent jej nie ma. Gdy agent instalował się po k3s, audyt z pierwszych minut klastra był
  na dysku mastera, ale nie w Wazuhu (test odbudowy 18.12.2026: 0 z 35 zmian RBAC przez Helma). Dlatego Inkwell
  instaluje agenta przed k3s, a rola `k3s_server` tworzy pusty `audit.log`, restartuje agenta i czeka na
  „Analyzing file … audit.log” w `ossec.log`. Pusty plik: koniec to początek.
- **Kropki w nazwach pól JSON zmieniają typ pola w indexerze.** Etykieta `app.kubernetes.io/name` jest
  rozwijana w obiekt `app → kubernetes → io/name`, a etykieta `app: cert-manager` to tekst w tym samym
  miejscu (`labels.app`). Typ pola ustala pierwszy dokument w dziennym indeksie, a każdy kolejny z innym typem
  indexer odrzuca. Alert jest wtedy w `alerts.json` i na Slacku, ale **nie ma go w panelu**, a jedynym śladem
  jest „Cannot index event” w logu Filebeata (18.12.2026: 2 z 35 alertów odbudowy). Da się to też wywołać
  celowo (tzw. zatruwanie mapowania). Naprawa: szablon `wazuh-k8s-audit` (`order: 1`, dokładany do szablonu
  `wazuh` z `order: 0`, rola `wazuh_manager`, `tasks/index_template.yml`) z `data.requestObject` jako
  `enabled: false`. Treść żądania widać w alercie, ale nie da się po niej wyszukiwać. Szablon działa od
  następnego dziennego indeksu. Musi być typu legacy jak `wazuh`: gdy do indeksu pasuje szablon composable,
  legacy są ignorowane.
- **`sourceIPs=127.0.0.1` nie znaczy „ktoś zalogowany na masterze”.** Pod z `hostNetwork` dzieli
  loopback węzła, więc łączy się z API jako `127.0.0.1` i wygląda jak automatyka. Odróżnić go od
  kontrolerów działających w procesie k3s da się tylko po `authentication.kubernetes.io/pod-name`,
  które apiserver dokleja wyłącznie do żądań z poda. Dlatego 100159 pasuje na surową linię
  (nazwa pola ma kropki i ukośnik), a nie na pole.

## Struktura repozytorium

```
tofu/
  versions.tf                    wersje OpenTofu i providera google, stan w GCS
  variables.tf                   deklaracje zmiennych (typy, opisy, walidacja)
  terraform.tfvars               wartości dla tego projektu: ID, region, bucket, podsieci, peering
  .terraform.lock.hcl            dokładne wersje i sumy kontrolne providerów (w gicie)
  main.tf                        sieć, podsieć, firewall, maszyna Wazuha, peering
  iam.tf                         konta github-deploy, tofu-plan, tofu-apply, pule WIF, role IAM
  services.tf                    wymagane API projektu
  outputs.tf                     dostawcy WIF i konta dla workflowów
ansible/
  ansible.cfg
  inventory/
    hosts.yml                    serwer "wazuh" (SSH przez IAP)
    group_vars/all/main.yml      projekt, strefa, grupy agentów
    group_vars/all/vault.yml     sekrety (zaszyfrowane)
    group_vars/wazuh_managers/   ustawienia połączenia SSH przez tunel IAP
  playbooks/
    manager.yml                  swap, instalacja, konfiguracja Wazuha       (SSH przez IAP)
  roles/
    wazuh_manager/
      templates/ossec.conf.j2    pełna konfiguracja managera (jedyne źródło ossec.conf)
      tasks/ai_reader.yml        użytkownik indexera tylko do odczytu dla agenta AI (wazuh-ai-agent)
      tasks/heartbeat.yml        heartbeat (dead man's switch): skrypt, timer systemd co 5 min
      tasks/upgrade.yml          aktualizacja Wazuha do wazuh/VERSION (tylko ze zgodą z deploy.yml)
      files/wazuh-heartbeat.sh   sprawdza usługi, agenty, świeże alerty w indexerze i dysk; ping do healthchecks.io
wazuh/
  VERSION                        wersja Wazuha (X.Y.Z) dla serwera i CI
  INSTALLER_SHA256               skrót SHA-256 instalatora (plik jest w GitHub Release)
  shared/inkwell/agent.conf      konfiguracja agentów z grupy inkwell
  decoders/local_decoder.xml     własne dekodery
  rules/local_rules.xml          własne reguły
  tests/rules.yml                przypadki testowe: logi → oczekiwana reguła, poziom, dekoder
scripts/
  test_rules.py                  uruchamia testy przez wazuh-logtest i sprawdza pokrycie
.github/workflows/
  rules.yml                      CI: instaluje managera Wazuha w wersji z wazuh/VERSION i uruchamia testy
  ansible.yml                    CI: składnia playbooków i ansible-lint
  tofu.yml                       PR: plan w komentarzu; main: plan → zatwierdzenie → apply
  deploy.yml                     main: testy → zatwierdzenie → manager.yml
  wazuh-updates.yml              co tydzień: czy jest nowa wersja Wazuha
```

## Wymagania

- konto Google z dostępem do projektu Wazuha i zalogowany `gcloud`,
- OpenTofu 1.13 (ta sama wersja co w `tofu.yml`; zmienne w bloku `backend` wymagają co najmniej 1.8),
- Python 3 i Ansible (`ansible-core`),
- hasło do Ansible Vault tego repo (od właściciela, przez menedżer haseł).

Komendy `gcloud` w tym README używają zmiennych powłoki (wartości z `tofu/terraform.tfvars`).
Do `~/.bashrc` albo przed pracą w terminalu:
```bash
export WAZUH_PROJECT=wazuh-lab-516914 WAZUH_ZONE=europe-central2-a
```
Jawne `--project` przy każdej komendzie zamiast `gcloud config set project`: obok jest projekt Inkwell,
a domyślny projekt w konfiguracji `gcloud` łatwo pomylić.

## Przygotowanie (raz)

### OpenTofu

Provider Google bierze token z konta zalogowanego w `gcloud` (a nie z `application-default`, które w repo
Inkwell jest ustawione na konto serwisowe `ansible`). Token żyje godzinę, więc alias pobiera świeży
przy każdym wywołaniu. Do `~/.bashrc`:

```bash
alias tofu='GOOGLE_OAUTH_ACCESS_TOKEN=$(gcloud auth print-access-token) tofu'
```

```bash
cd tofu
tofu init
tofu plan     # oczekiwane: No changes
```

### Ansible

```bash
cd ansible

# hasło do Vaulta
read -rsp "Hasło Vaulta wazuh-gcp: " P; echo
printf '%s' "$P" > ~/.ansible/vault_pass_wazuh; unset P
chmod 600 ~/.ansible/vault_pass_wazuh

# sprawdzenie
ansible-inventory --graph
ansible localhost -m debug -a "msg={{ wazuh_registration_password | length }}"   # długość hasła, nie jego treść
```

`vault.yml` zawiera cztery sekrety:
- `vault_wazuh_registration_password`: to samo hasło rejestracji agentów co w Vaulcie repozytorium Inkwell,
- `vault_wazuh_slack_webhook_url`: adres webhooka Slacka (sekcja „Powiadomienia”),
- `vault_wazuh_admin_password`: hasło użytkownika `admin` panelu i indexera (sekcja „Panel”).
- `vault_wazuh_ai_reader_password`: hasło użytkownika indexera `wazuh-ai` (sekcja „Agent AI”).

Edycja: `EDITOR=nano ansible-vault edit inventory/group_vars/all/vault.yml`.

### Logowanie do GCP

- OpenTofu lokalnie: token konta zalogowanego w `gcloud` (alias wyżej). W CI: konta `tofu-plan` i `tofu-apply`
  przez Workload Identity Federation (sekcja „Wdrożenie automatyczne”).
- `manager.yml` łączy się przez SSH tunelem IAP (`ProxyCommand` z `gcloud compute start-iap-tunnel`).
  Maszyna ma włączony OS Login: o dostępie decyduje IAM, a nazwa użytkownika pochodzi z profilu OS Login
  (`gcloud compute os-login describe-profile`). Lokalnie ustawia ją zmienna `WAZUH_SSH_USER`.

## Użycie

### Zmiana infrastruktury (OpenTofu)

1. Na nowej gałęzi zmieniasz pliki w `tofu/`, lokalnie `tofu fmt` i `tofu plan`.
2. Push i PR: workflow `tofu.yml` sprawdza formatowanie i składnię, a `tofu plan` (konto tylko do odczytu)
   trafia do PR-a jako komentarz. Przegląd planu to część review.
3. Merge do `main`: workflow liczy plan jeszcze raz. Jeśli są zmiany, zadanie `apply` czeka na zatwierdzenie
   w środowisku `infra` (Actions → „Review deployments”). Plan do przeczytania jest w podsumowaniu przebiegu.
   Zatwierdzenie stosuje **dokładnie ten plan** (plik `tfplan`); gdy stan zmienił się w międzyczasie, apply odmawia.
4. Plan bez zmian (np. sam komentarz w `.tf`) = zadanie `apply` pominięte, nic do zatwierdzania.

Lokalny `tofu apply` jest możliwy (konto Owner), ale tylko awaryjnie: omija review i nie zostawia śladu w Actions.

Wykrywanie zmian zrobionych poza kodem (konsola, `gcloud`): `tofu plan -refresh-only`.

### Konfiguracja serwera (Ansible)

Z katalogu `ansible`:

```bash
ansible-playbook playbooks/manager.yml    # swap, instalacja, konfiguracja Wazuha
```

Playbook jest idempotentny: drugie uruchomienie z rzędu daje `changed=0`.
Po merge'u zmian w `ansible/` lub `wazuh/` uruchamia go `deploy.yml` (sekcja „Wdrożenie automatyczne”).

Podgląd bez zmian na serwerze: `ansible-playbook playbooks/manager.yml --check`. Zadania tylko do odczytu
(`wazuh-analysisd -t`, odczyt polityki ISM) mają `check_mode: false`, więc podgląd liczy na prawdziwych danych.
Podgląd z różnicami w plikach: `--check --diff -e wazuh_hide_secrets=false`. Ta flaga odsłania też adres
webhooka Slacka, więc używaj jej tylko lokalnie, nigdy w CI.

`ossec.conf` pochodzi w całości z szablonu `roles/wazuh_manager/templates/ossec.conf.j2`. Ręczne zmiany
na serwerze znikną przy następnym przebiegu. Zmienne są tylko w miejscach, które się zmieniają albo są tajne
(hasło rejestracji, webhook Slacka); reszta to dosłowna konfiguracja z instalatora 4.14.
Koszt: przy przejściu na nową wersję Wazuha nowe opcje z jej domyślnego `ossec.conf` trzeba przenieść
do szablonu samemu.

### Zmiana reguł, dekoderów lub konfiguracji agentów

1. Zbierasz prawdziwe próbki logów z węzła. Dla journald `journalctl -u k3s -o short` daje linie dokładnie
   w formacie, w jakim agent wysyła je do managera.
2. Na nowej gałęzi dopisujesz przypadki testowe do `wazuh/tests/rules.yml` i edytujesz plik w `wazuh/`.
3. Push i PR: GitHub Actions uruchamia testy na tymczasowym managerze. Produkcyjny serwer nie jest dotykany.
4. Gdy CI jest zielone: merge. `deploy.yml` wdroży zmiany po zatwierdzeniu w środowisku `wazuh`.
   Po zmianie dekoderów potrzebny jest restart managera (robi go handler).
5. Reguły korelujące między agentami (`<global_frequency />`) sprawdzasz dodatkowo na prawdziwych logach
   (sekcja „Test reguły”), bo logtest tego nie potrafi.

Do szybkich prób przed napisaniem testu nadal przydaje się ręczny `sudo /var/ossec/bin/wazuh-logtest`
na managerze: faza 2 pokazuje dekoder i pola, faza 3 regułę.

Zabezpieczenia przed zepsuciem działającego serwera:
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

### Automatyczne testy reguł

Workflow rules.yml uruchamia się przy każdym PR-ze, przed każdym wdrożeniem oraz ręcznie („Run workflow”). Na czystej maszynie GitHuba z Ubuntu 24.04 instaluje pakiet `wazuh-manager` w wersji z `wazuh/VERSION`
(tej samej co na serwerze; bez indexera i panelu), wgrywa `ossec.conf` wyrenderowany z szablonu roli
`wazuh_manager` oraz nasze dekodery i reguły, sprawdza je `wazuh-analysisd -t`, uruchamia managera i testy.
Sprawdza też agent.conf przez verify-agent-conf. CI renderuje szablon z wartościami domyślnymi roli
zamiast sekretów z Vaulta: bez integracji ze Slackiem i z `use_password no`. Na reguły to nie wpływa.

Każdy przypadek w [`wazuh/tests/rules.yml`](wazuh/tests/rules.yml) to ciąg logów przepuszczony przez
`wazuh-logtest -U reguła:poziom:dekoder` w jednej sesji. Logtest porównuje wynik **ostatniego** logu
z oczekiwanym; wcześniejsze logi budują historię dla reguł korelujących (np. 4 nieudane logowania przed piątym).
Każda reguła ma też osobny test z jednym logiem.

**Testy negatywne.** `rule: null` i `level: null` oznaczają „żadna reguła nie pasuje”, np. exec z localhostu
albo `delete` na obiekcie RBAC. Wyjątki (reguły-dzieci z poziomem 0, np. 100154) testuje się, oczekując ich ID
i `level: 0`: test sprawdza wtedy nie tylko ciszę, ale też jej powód. Pułapka: przy zgodnym wyniku
`wazuh-logtest` kończy się kodem **równym liczbie pustych pól** (`::json` daje 2; obejście dla wewnętrznego
`runtests.py` Wazuha), więc skrypt sprawdza i kod wyjścia, i napis „Unit test OK”. Nowy test zaczyna się od
czerwonego CI: najpierw testy (muszą paść), potem poprawka (zielone). Nowy **mechanizm** testowy sprawdza się
testem, który celowo musi się nie udać.

Testy reguł są pomijane tylko wtedy, gdy PR zmienia wyłącznie pliki, które na pewno nie wpływają na reguły
(README, `tofu/`). Lista w `rules.yml` celowo wymienia pliki, przy których wolno pominąć testy, a nie te,
przy których trzeba je uruchomić: nowy, nieprzewidziany plik uruchomi testy, zamiast je po cichu pominąć.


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

Drugi workflow, [`ansible.yml`](.github/workflows/ansible.yml), sprawdza składnię playbooków i uruchamia `ansible-lint`
w najostrzejszym profilu `production`. Wyjątki od reguł są pojedyncze i z uzasadnieniem: w `.ansible-lint.yml`
(dla całego repo) albo jako `# noqa` przy jednym zadaniu.
Checki `rules`, `ansible` i `plan` (z `tofu.yml`) są wymagane: czerwone CI blokuje merge do `main`.
`tofu.yml` startuje przy każdym PR-ze. Gdy PR nie zmienia `tofu/` ani `tofu.yml`, kroki planu są pomijane,
a zadanie kończy się sukcesem. Workflow z filtrem `paths` nie zgłosiłby checka wcale i zablokowałby taki PR na stałe.

### Panel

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

Dwa niezależne workflowy, każdy z własnym środowiskiem, kontem i pulą Workload Identity Federation:

| Workflow | Kiedy | Konto GCP | Pula WIF: warunek | Środowisko |
|---|---|---|---|---|
| `tofu.yml`, zadanie `plan` | każdy PR i push do `main` ze zmianami w `tofu/` | `tofu-plan` (tylko odczyt) | `github-plan`: PR albo push do `main` | brak |
| `tofu.yml`, zadanie `apply` | push do `main`, gdy plan ma zmiany | `tofu-apply` | `github-apply`: `main` + środowisko `infra` | `infra` |
| `deploy.yml` | push do `main` ze zmianami w `ansible/` lub `wazuh/` | `github-deploy` | `github`: `main` + środowisko `wazuh` | `wazuh` |

- **Bez kluczy w sekretach:** GitHub loguje się do GCP tokenem OIDC wymienianym przez WIF.
  Plików z kluczami kont serwisowych nie ma.
- **Osobna pula dla każdego konta.** Uprawnienie `workloadIdentityUser` jest nadane na całą pulę
  (`principalSet://.../workloadIdentityPools/<pula>/attribute.repository/...`), a nie na dostawcę.
  Drugi dostawca z luźniejszym warunkiem w tej samej puli dałby tokenom z PR-ów dostęp do kont z `main`.
- **Zatwierdzanie:** środowiska `infra` i `wazuh` wymagają zatwierdzenia, są dostępne tylko z `main`
  i nie pozwalają adminom pominąć zatwierdzenia. Warunek `ref=='refs/heads/main'` w WIF to druga warstwa
  po stronie GCP.
- **PR-y z forków** nie dostają tokenu OIDC, więc nie logują się do GCP. Workflow używa `pull_request`,
  nigdy `pull_request_target`.
- **Konto `tofu-plan`:** `viewer`, `iam.securityReviewer` i odczyt obiektów w buckecie stanu.
  Plan w CI działa z `-lock=false`, bo blokada wymaga zapisu.
- **Konto `tofu-apply`** zarządza IAM (`resourcemanager.projectIamAdmin`), więc w praktyce może wszystko.
  Chronią je warunek WIF, środowisko `infra` z zatwierdzeniem i akcje przypięte po SHA (aktualizacje przez Dependabota).
- **Konto `github-deploy`** ma tylko: tunel IAP, odczyt maszyn i SSH z sudo przez OS Login,
  nadane **na maszynie** `wazuh` (zasób zależny od maszyny, odtwarzany razem z nią).
- **Konto `wazuh-ai-reader`** (lokalny agent AI, sekcja „Agent AI”) nie jest używane przez CI. Właściciel
  podszywa się pod nie swoim `gcloud` (`serviceAccountTokenCreator` nadane na koncie, nie w projekcie).
  Ma tylko tunel IAP, odczyt maszyn i OS Login **bez sudo** na maszynie `wazuh`.
- **SSH:** runner tworzy klucz na jeden przebieg i rejestruje go w OS Login na 60 minut.
- **Hasło do Vaulta** jest sekretem środowiska `wazuh`, więc widzi je tylko zatwierdzone zadanie.
- **Publiczne repo, więc publiczne plany.** Komentarze, podsumowania przebiegów i artefakt `tfplan` (1 dzień)
    może zobaczyć każdy zalogowany użytkownik GitHuba. Tekst planu maskuje wartości `sensitive`, ale plik
    `tfplan` zawiera stan w jawnej postaci. Dlatego w kodzie OpenTofu nie ma sekretów. Gdyby kiedyś były
    potrzebne: atrybuty write-only (`*_wo`, nie trafiają do stanu ani planu) albo szyfrowanie planu
    (sekcja „Dalsze kroki”).

Maszyna działa bez konta serwisowego (brak bloku `service_account` w `tofu/main.tf`), bo Wazuh nie korzysta z API Google.
Dzięki temu root na maszynie nie daje żadnego dostępu do projektu GCP.

## Aktualizacja Wazuha

1. Release `wazuh-installer-<wersja>` z oficjalnym `wazuh-install.sh`.
2. PR ze zmianą `wazuh/VERSION` i `wazuh/INSTALLER_SHA256`: CI testuje reguły na nowej wersji.
3. Merge. `deploy.yml` wykrywa zmianę wersji i czeka na dwa zatwierdzenia: `infra` (snapshot) i `wazuh`
   (aktualizacja: indexer, manager, panel, potem kontrola agentów i wersji).
4. Po sprawdzeniu serwera usuń snapshot `wazuh-przed-aktualizacja-*`.

Zwykłe wdrożenie nie zmienia wersji. Przerwaną aktualizację dokańcza `gh workflow run deploy.yml -f upgrade=true`.

Powrót do starej wersji (alerty po snapshocie przepadają): cofnij PR z wersją, **odrzuć** wdrożenie, które
uruchomi ten merge, a potem:
```bash
gh workflow run restore.yml -f snapshot=NAZWA
```

## Odbudowa

Test pełnej odbudowy (teardown + `site.yml`, 17.12.2026): detekcja audytu API wróciła automatycznie —
polityka z roli `k3s_server`, master sam dołączył do grupy `k3s-master`, S1–S4 ponownie wykryte bez ręcznych kroków.

### Ochrona przed usunięciem

Maszyna Wazuha (z historią alertów na dysku) ma dwie warstwy ochrony:
- `lifecycle { prevent_destroy = true }`: każdy plan, który usuwa lub odtwarza maszynę, kończy się błędem,
- `deletion_protection = true`: API Google odmawia usunięcia z dowolnego narzędzia (konsola, `gcloud`, OpenTofu).

Obraz systemu jest w `ignore_changes`: nowy obraz w rodzinie `ubuntu-2404-lts-amd64` nie powoduje odtworzenia maszyny.

### Kopie zapasowe (snapshoty)

Dysk maszyny ma codzienny snapshot o 02:00 UTC (`tofu/snapshots.tf`), przechowywany 7 dni
w regionie maszyny. Krócej niż retencja alertów (30 dni), bo snapshot zawiera te same dane osobowe.
Snapshoty są przyrostowe: kolejne zajmują tylko zmienione bloki. Zatrzymana maszyna też dostaje
snapshot (dysk istnieje niezależnie od maszyny).

- `on_source_disk_delete = APPLY_RETENTION_POLICY`: po usunięciu dysku (np. `-replace`) jego snapshoty
  zostają do końca zwykłej retencji (7 dni), więc jest z czego odtworzyć, a potem znikają same.
- Snapshot działającej maszyny jest *crash-consistent* (stan jak po nagłym wyłączeniu prądu).
  Indexer zwykle się z niego podnosi, ale bez gwarancji.
- Odtworzenie: „Odbudowa maszyny” wyżej (test 13.12.2026).

Lista snapshotów:
```bash
gcloud compute snapshots list --project="$WAZUH_PROJECT" --filter="labels.app=wazuh" \
  --format="table(name,creationTimestamp,storageBytes)"
```

#### Odbudowa maszyny

Obie drogi zaczynają się od PR-a zdejmującego ochronę (`deletion_protection = false`
i `prevent_destroy = false` w `tofu/main.tf`, merge, apply) i kończą PR-em, który ją przywraca.

**Ze snapshotu** (historia alertów zostaje, z wyjątkiem tej po ostatnim snapshocie):
```bash
gh workflow run restore.yml                      # najnowszy nocny snapshot
gh workflow run restore.yml -f snapshot=NAZWA    # konkretny snapshot
```
Trzy zatwierdzenia: `infra` (plan w podsumowaniu przebiegu), `infra` (apply), `wazuh` (deploy, oczekiwane `changed=0`).
Workflow sam robi snapshot bezpieczeństwa obecnego dysku, zdejmuje ochronę tylko na czas planu
i apply (`prevent_destroy` tylko w kopii na runnerze, `deletion_protection` przez `gcloud`),
a nowa maszyna powstaje już chroniona. Bezpiecznik zatrzymuje plan, który usuwa coś poza maszyną
i zasobami od niej zależnymi. Po sprawdzeniu maszyny usuń snapshot bezpieczeństwa:
```bash
gcloud compute snapshots list --project="$WAZUH_PROJECT" --filter="labels.purpose=safety" --format="value(name)"
gcloud compute snapshots delete NAZWA --project="$WAZUH_PROJECT"
```
Ręcznie (bez workflow): PR zdejmujący ochronę, potem
`tofu apply -replace=google_compute_instance.wazuh -var "wazuh_boot_snapshot=global/snapshots/NAZWA"`, potem PR przywracający ochronę.

**Od czystego obrazu** (historia alertów przepada): `tofu apply -replace=google_compute_instance.wazuh`,
potem `ansible-playbook playbooks/manager.yml`. Instalator generuje nowy certyfikat panelu; hasło `admin` ustawia z Vaulta `manager.yml`.

W obu przypadkach podpięcie harmonogramu snapshotów i rola `osAdminLogin` dla `github-deploy`
są tworzone od nowa w tym samym przebiegu (`replace_triggered_by`: nazwa nowej maszyny jest taka sama,
więc bez tego OpenTofu by ich nie odtworzył). Agenty wracają same: stały adres (`network_ip`)
i blok `<force>` w `ossec.conf`.

Test odtworzenia ze snapshotu (13.12.2026, snapshot z 02:26 UTC):
| | |
|---|---|
| `tofu apply` | 2 min 13 s |
| do pierwszego nowego alertu | ok. 5 min |
| agenty | 3 × `Active`, bez ręcznych kroków |
| utracone alerty (RPO) | 02:26–09:42 UTC, czyli od ostatniego snapshotu (maksymalnie 24 h) |
| Ansible `--check` po odtworzeniu | `changed=0` |
| wykryty błąd | rola `osAdminLogin` nie wróciła; poprawka: `replace_triggered_by` w `iam.tf` |
| workflow `restore.yml` (13.12.2026) | odtworzenie i weryfikacja OK; deploy w tym samym przebiegu nie dostał sekretu Vaulta → `secrets: inherit` |

### Od pustego projektu

0. Wartości nowego projektu: sekcja „Przeniesienie do innego projektu” (krok 1).
1. Bucket na stan (jedyny zasób tworzony ręcznie: nie może przechowywać stanu, który nim zarządza):
   ```bash
   gcloud storage buckets create gs://"$WAZUH_PROJECT"-tfstate --project="$WAZUH_PROJECT" \
     --location=<region z terraform.tfvars> --uniform-bucket-level-access --public-access-prevention
   gcloud storage buckets update gs://"$WAZUH_PROJECT"-tfstate --versioning
   ```
2. `cd tofu && tofu init && tofu apply` lokalnie (konto Owner: kont `tofu-plan` i `tofu-apply` jeszcze nie ma).
3. GitHub: środowiska `infra` i `wazuh` (zatwierdzanie, tylko `main`, bez pomijania przez adminów),
   sekret `ANSIBLE_VAULT_PASSWORD` w środowisku `wazuh`, zmienne repozytorium `GCP_PROJECT_ID`
   i `GCP_PROJECT_NUMBER` (sekcja „Przeniesienie do innego projektu”, krok 3).
4. Aplikacja Slack i webhook (sekcja Powiadomienia), adres w Vaulcie. `ansible-playbook playbooks/manager.yml`.
5. Po stronie Inkwell peering `to-wazuh` wraca do `ACTIVE` sam.

**Nie usuwaj całości przez `tofu destroy`.** Usunięta pula WIF blokuje swoje ID przez 30 dni,
więc ponowne `apply` z tymi samymi nazwami pul się nie uda.

Odbudowa od czystego obrazu po przejściu na OpenTofu nie była jeszcze testowana
(odtworzenie ze snapshotu: wyżej). Wynik z Ansible (8.12.2026):
usunięcie 2 min 20 s, od pustego projektu do działającego Wazuha 10 min 43 s, agenty wróciły jako `Active`
bez ręcznych kroków.

Odbudowa od czystego obrazu tworzy nowe CA indexera. Agent AI (`wazuh-ai-agent`) zgłosi wtedy błąd
certyfikatu i trzeba pobrać nowy `root-ca.pem` (README agenta: Uruchomienie). Odtworzenia ze snapshotu
to nie dotyczy: certyfikaty są na tym samym dysku.

### Przeniesienie do innego projektu

Wartości projektu są w trzech miejscach, po jednym na narzędzie:

| Gdzie | Co | Kto czyta |
|---|---|---|
| `tofu/terraform.tfvars` | `project_id`, `region`, `zone`, `state_bucket`, podsieci, peering | OpenTofu (lokalnie i w CI) |
| GitHub → Settings → Secrets and variables → Actions → Variables | `GCP_PROJECT_ID`, `GCP_PROJECT_NUMBER` | `tofu.yml`, `deploy.yml` (logowanie przez WIF) |
| `ansible/inventory/group_vars/all/main.yml` | `gcp_project`, `gcp_zone` | Ansible (tunel IAP) |

Kolejność:
1. Nowe wartości w `tofu/terraform.tfvars` i `ansible/inventory/group_vars/all/main.yml`
   oraz `WAZUH_PROJECT` i `WAZUH_ZONE` w powłoce (sekcja „Wymagania”).
2. Procedura „Od pustego projektu” (bucket, `tofu init`, `tofu apply`).
3. Numer nowego projektu (nadaje go Google, inny niż ID):
   ```bash
   gcloud projects describe "$WAZUH_PROJECT" --format='value(projectNumber)'
   # albo: tofu output   (numer jest w ścieżkach dostawców WIF)
   ```
   i zmienne w GitHubie (zmienne, nie sekrety: wartości nie są tajne, a w logach mają być widoczne):
   ```bash
   gh variable set GCP_PROJECT_ID     --body "$WAZUH_PROJECT"
   gh variable set GCP_PROJECT_NUMBER --body "<numer projektu>"
   ```
4. `ansible-playbook playbooks/manager.yml`.

Podsieć `wazuh_subnet_cidr` i adres `wazuh_manager_ip` mogą zostać takie same: sieci w różnych projektach
są odizolowane, a agenty mają adres managera w swojej konfiguracji. Nowa podsieć jest potrzebna tylko
przy nakładaniu się z siecią podłączoną peeringiem. Kolejny projekt z agentami: jego podsieć w `agent_cidrs`
i zasób peeringu.

Brak zmiennych w GitHubie zatrzymuje workflowy z czytelnym błędem przed logowaniem do GCP.
Niezgodność między miejscami kończy się błędem uprawnień (konto z jednego projektu nie ma dostępu do drugiego),
a nie zmianą w złym projekcie.

### Weryfikacja potoku po odbudowie

Testy reguł sprawdzają, czy Wazuh dobrze ocenia zdarzenie, które **do niego dotarło**. Nie sprawdzają, czy
dotrze. Po odbudowie klastra warto policzyć to samo zdarzenie na każdej warstwie. Liczby muszą być równe:

| Warstwa | Skąd liczba |
|---|---|
| dysk mastera | `/var/lib/rancher/k3s/server/logs/audit*.log` (także zrotowane; gwiazdkę musi rozwinąć root, np. `glob` w `sudo python3`) |
| manager | `/var/ossec/logs/alerts/alerts.json` |
| indexer | `_search` na `wazuh-alerts-*` z certyfikatem administratora |
| panel | Threat Hunting |

Dobrym zdarzeniem do liczenia są zmiany RBAC przez Helma (100157 + 100158, ok. 35 przy każdej odbudowie).
Pierwsze „Analyzing file … audit.log” w `ossec.log` mastera musi być wcześniejsze niż pierwsza zmiana Helma.
Test 19.12.2026: 35 / 35 / 35 / 35. Indexer bezpośrednio:
```bash
sudo curl -s --cacert /etc/wazuh-indexer/certs/root-ca.pem \
  --cert /etc/wazuh-indexer/certs/admin.pem --key /etc/wazuh-indexer/certs/admin-key.pem \
  -H 'Content-Type: application/json' "https://127.0.0.1:9200/wazuh-alerts-*/_count" \
  -d '{"query":{"bool":{"filter":[{"terms":{"rule.id":["100157","100158"]}},
       {"range":{"timestamp":{"gte":"now-1h"}}}]}}}'
```
Odrzucenia przez indexer: `sudo sh -c 'grep -ic "cannot index" /var/log/filebeat/filebeat*'`.

## Bezpieczeństwo: decyzje

- **Brak publicznych portów.** SSH i panel są dostępne tylko przez IAP, a o dostępie decyduje IAM, nie adres IP.
  Zmienny domowy adres IP administratora nie ma znaczenia.
- **Agenty tylko z sieci klastra** (`10.10.0.0/24`, przez peering), z hasłem rejestracji.
- **Hasła nie trafiają do logów**: zadania z sekretami mają `no_log: true`.
- **Treść plików k3s nie opuszcza węzłów** (`report_changes="no"`).
- **Infrastruktura tylko przez kod i review.** Zmiany poza kodem wychodzą w `tofu plan` jako dryf.
  Zmiana typu maszyny wymagałaby jawnego `allow_stopping_for_update`, więc literówka nie wyłączy serwera.
- **Uprawnienia nadawane możliwie nisko:** `osAdminLogin` na maszynie, nie w projekcie;
  dostęp kont CI do stanu na buckecie, nie w projekcie. Wyłącznie zasoby `_member` (bez `_binding`/`_policy`),
  więc kod nie usuwa uprawnień, którymi nie zarządza.
- **API z `disable_on_destroy = false`:** usunięcie wpisu z `services.tf` nie wyłącza usługi w projekcie.
- Projekt nie ma sieci `default` (usunięta: jej reguły otwierały SSH i RDP na cały internet).
- **Wyjątek dla Helma (100155) jest wąski, ale nie zerowy.** Wycisza tylko `list` sekretów z selektorem
  `name=<wydanie>,owner=helm`, zakotwiczony na całym `requestURI`, w `kube-system` i `cert-manager`. Selektor
  wykonuje serwer API, więc odpowiedź zawiera tylko sekrety z etykietą `owner=helm`. Ryzyko szczątkowe:
  konto `helm-*` (w k3s zwykle cluster-admin) może dopisać etykietę `owner=helm` sekretowi w tych dwóch
  namespace'ach i odczytać go po cichu. Sekretów aplikacji (`inkwell`) to nie dotyczy.
- **Zmiany RBAC przez Helma: ślad zamiast powiadomień (100157, 100158).** Joby `helm-install-*` przy każdej
  odbudowie klastra zmieniają ok. 35 obiektów RBAC w kilka sekund (pomiary audit.log, 18–19.12.2026; restarty k3s Helma 
  uruchamiają). Osobny alert na Slacku dla każdej zmiany zalałby kanał, więc pojedyncze zmiany Helma mają
  poziom 10 (panel), a cała seria daje jedną wiadomość (100158). Seria bez odbudowy = Helm uruchomiony przez kogoś
  innego, czyli sygnał do sprawdzenia. Świadoma luka: pojedyncza zmiana RBAC skradzionym tokenem `helm-*` jest
  widoczna tylko w panelu. Konto i tak ma cluster-admin, więc to raczej przyczółek niż eskalacja.
  Zmiany RBAC przez każdą inną tożsamość spoza localhostu idą na Slacka od razu (100153, 100156).
- **`delete` na obiektach RBAC jest bez alertu.** Usunięcie bindingu lub roli odbiera uprawnienia, a nie je nadaje.
  Decyzja jest zapisana testem negatywnym w `wazuh/tests/rules.yml`.
- **FIM k3s przy odbudowie: szum świadomie zostawiony.** Instalacja k3s na świeżym węźle dodaje 4 pliki
  na węzeł (`k3s`, `k3s-install.sh`, dwa skrypty), więc odbudowa klastra daje 11–12 wiadomości 100103
  (pomiary 18–19.12.2026, wszystkie `added`). Klaster działa 24/7, a odbudowuje go tylko strażnik po awarii,
  więc seria jest rzadka i sama mówi „klaster postawiony od nowa”. Gdyby odbudowy stały się częste, rozdzielić
  100103 na podmianę (550, 553: Slack) i instalację (554: panel). Analiza ataków: każdy sposób podmiany
  istniejącej binarki (nadpisanie, `mv`, `rm` + `cp`) daje 550 albo 553.
- **Monitoring nie blokuje odbudowy (fail-open).** Agent instaluje się przed k3s, więc niedziałający manager
  mógłby zatrzymać odbudowę aplikacji przez strażnika. Dlatego w Inkwellu oczekiwanie na połączenie z managerem
  i na otwarcie `audit.log` kończy się ostrzeżeniem („UWAGA: …”), a nie błędem. Koszt: odbudowa przy
  niedziałającym Wazuhu ma ślepą plamę w audycie, ale wtedy i tak nic nie jest monitorowane.
  Odwrotny wybór (fail-closed) byłby właściwy, gdyby audyt był obowiązkiem, np. regulacyjnym.
- **Wyciszenie localhostu ufa pochodzeniu żądania, nie samemu adresowi.** Reguły 100150–100156
  traktują `sourceIPs=127.0.0.1` jako automatykę (kontrolery k3s łączą się przez pętlę zwrotną).
  Pod z `hostNetwork: true` na węźle sterującym (master nie ma taintów) też łączy się z API przez
  `127.0.0.1`, więc odczyt sekretów, exec i zmiany RBAC z takiego poda były niewidoczne — nie
  wyciszone wyjątkiem, lecz poza wszystkimi regułami (brak śladu nawet na poziomie 0). Jedyny czysty
  wyróżnik: apiserver dokleja `authentication.kubernetes.io/pod-name` wyłącznie do żądań z poda,
  a kontrolery k3s działają w procesie k3s, nie w podzie. Reguła 100159 łapie kombinację
  „localhost + pochodzenie z poda” (pomiar audit.log 19.12.2026: 0 takich żądań poza atakiem),
  poziom 12 na Slacka. Zweryfikowane atakiem: pod `hostNetwork` na masterze czytający sekret przez
  `127.0.0.1:6443` nie zostawiał śladu w `alerts.json`, po regule trafia na Slacka.
- **Instalator Wazuha w GitHub Release, skrót w repo.** Adres `packages.wazuh.com/<gałąź>/wazuh-install.sh`
  zawsze daje najnowszy patch, więc nie da się go przypiąć (4.14.12 zastąpiła 4.14.11 dzień po dodaniu
  pliku do repo). Kopia jest w Release `wazuh-installer-<wersja>`, a Ansible i CI sprawdzają ją skrótem
  z `wazuh/INSTALLER_SHA256`: podmieniony plik się nie uruchomi. Nie są przypięte pobierane przez skrypt
  szablon i moduł Filebeata.

## Powiadomienia (Slack)

Alerty od poziomu 12 (`wazuh_slack_alert_level`) trafiają na kanał `#wazuh-alerty` przez wbudowaną
integrację Wazuha (`wazuh-integratord`, skrypt `/var/ossec/integrations/slack`) i Incoming Webhook Slacka.
Dziś to reguły 100103, 100118, 100121, 100130, 100140, 100152, 100153, 100156, 100158, 100159. Każdy alert to osobna wiadomość (integracja nie ma limitu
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
Przy zajętości dysku 95% indexer przestaje przyjmować alerty. Heartbeat alarmuje już od 85% (sekcja „Heartbeat”).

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

## Agent AI (osobne repozytorium)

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
  JSON z polami `event`, `srcuser`, `srcip`, bez haseł, z testami.
- polityka audytu API w roli `k3s_server` (drop-in `config.yaml.d/audit.yaml` + `audit-policy.yaml`,
  handler restartujący k3s); `ci.yml` nie uruchamia `k3s.yml`, więc po zmianie polityki trzeba raz
  ręcznie `ansible-playbook playbooks/k3s.yml`. Poziom `Request` (z treścią) mają pody,
  `pods/ephemeralcontainers`, workloady z `apps` i `batch` oraz RBAC; sekrety tylko `Metadata` (bez treści),
- master dołącza do grupy `k3s-master` (`wazuh_agent_group: "inkwell,k3s-master"` w `group_vars/role_k3s_master.yml`).

## Dalsze kroki

- szyfrowanie planu w OpenTofu (`TF_ENCRYPTION`, cel `plan`, klucz w Cloud KMS dostępny tylko dla
    `tofu-plan` i `tofu-apply`), żeby artefakt `tfplan` w publicznym repo był bezużyteczny bez klucza,
- password spraying (różne loginy z jednego IP, T1110.003): reguła z `<same_srcip />`, `<different_srcuser />`
  i `<global_frequency />`. Uwagi z analizy `src/analysisd/eventinfo.c`: `different_srcuser` liczy wcześniejsze
  zdarzenia z loginem **innym niż bieżące**, a nie liczbę różnych loginów; nowa reguła musi mieć poziom 11,
  bo przy poziomie 10 wyprzedzi ją 100116 (wczytana wcześniej); 100118 trzeba przestawić z `if_matched_sid 100116`
  na `if_matched_group authentication_failures`, żeby łapała też sukces po sprayingu,
- logi PostgreSQL (`FATAL: password authentication failed`) i nieudane backupy `pg-backup`: oba źródła
  są już zbierane, brakuje reguł,
- automatyczne blokowanie IP po 100116 (active response, skrypt `firewall-drop`). Do przemyślenia: blokować
  na masterze (tam wchodzi ruch z internetu), z czasem wygaśnięcia blokady i z wyjątkiem dla adresów administratora,
- Cloud NAT zamiast efemerycznego publicznego IP maszyny (dziś firewall nie wpuszcza na nie ruchu,
  ale bez publicznego adresu maszyny nie da się w ogóle zaadresować z internetu),
- odebranie roli `editor` domyślnemu kontu Compute Engine, z którego nic nie korzysta
  (`google_project_default_service_accounts`),
- lokalnie podszywanie się pod konto serwisowe zamiast tokenu konta Owner,
- Cloud Audit Logs z projektu Inkwell przez Pub/Sub,
- wyciszenia SAR-ów (subjectaccessreviews/tokenreviews)
- automatyczna aktualizacja Wazuha (kolejność: indexer, manager, dashboard). Dziś podbicie wersji to nowy
  Release z instalatorem oraz `wazuh/VERSION` i `wazuh/INSTALLER_SHA256` w jednym PR-ze, a sama aktualizacja
  serwera jest ręczna.
