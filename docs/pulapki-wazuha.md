[← README](../README.md)

# Pułapki przy pisaniu reguł

Zachowania Wazuha, k3s i indexera, które kosztowały czas albo cicho psuły detekcję.
Warto przejrzeć przed pisaniem nowej reguły. Same reguły: [Reguły i dekodery](reguly.md).

## Dekodery i wyrażenia regularne

### Pre-dekoder Wazuha źle tnie znacznik czasu containerd

Linie w `/var/log/containers/` zaczynają się od `2026-12-08T10:30:34.338187909Z stdout F `. Wazuh rozpoznaje
to jako ISO 8601, ale zakłada stałą długość 32 znaków (`…000000+00:00`), a containerd ma 30 (9 cyfr i `Z`).
Ucina więc dwa znaki za dużo i do dekoderów trafia `F <treść>`. Dlatego `inkwell-cri` szuka `^F `, a we
wbudowanym `web-accesslog` pojawia się bezsensowne pole `srcip2: 'F'`. Źródło: `src/analysisd/cleanevent.c`.

### Dwa silniki wyrażeń regularnych

`<field>` bez atrybutu `type` używa OS_Regex, w którym `|` dzieli **cały** wzorzec na osobne wzorce, a
nawiasów do grupowania nie ma: `^(get|list)$` to błąd składni (`Syntax error on tag 'verb'`, analysisd nie
wstaje). Poprawnie `^get$|^list$` (kotwice przy każdej alternatywie) albo `type="pcre2"`. Grupy, `(?:…)` i
lookahead działają tylko w PCRE2.

### Pola zagnieżdżone Wazuh trzyma jako string w zapisie repr Pythona

Zapis ma apostrofy i `True`, inaczej niż JSON. Co gorsza `wazuh-logtest` w fazie 2 pokazuje właśnie ten repr,
a reguła dopasowuje do wartości przechowywanej (cudzysłowy, `true`). Wzorce na `requestObject.*` muszą więc
być odporne na cudzysłów i wielkość liter, np. `privileged['"]?\s*:\s*['"]?[Tt]rue`. `sourceIPs` to też
string-tablica (`['IP']`) dopasowywana `pcre2`.

### Limit ~64 KB na zdarzenie

Duży `requestObject` poda (deployment z wieloma kontenerami) może zostać ucięty, wtedy parser JSON go nie
odczyta i reguła 100152 cicho nie zadziała.

## Kolejność reguł i korelacja

### Reguły główne muszą mieć poziom > 2

Reguły bez `if_sid` są sprawdzane od najwyższego poziomu, a przy równym poziomie w kolejności wczytania
(lokalne na końcu). Wbudowana reguła 1002 (poziom 2) reaguje na słowa w rodzaju „error” i przechwyciłaby nasze
zdarzenia, gdyby reguły główne miały poziom 0–2. Dlatego nie ma tu typowego „cichego rodzica” z poziomem 0.
Źródło: `src/analysisd/rules_list.c`.

### Wbudowane reguły z ogólnymi frazami też potrafią wyprzedzić nasze

Reguła 2501 (poziom 5) reaguje na „login failed” (bez rozróżniania wielkości liter) i przechwytywała „Login
failed” z Django, dopóki 100115 miała ten sam poziom 5. Dlatego 100115 ma poziom 6. Przy nowej regule warto
sprawdzić w `wazuh-logtest`, czy w fazie 3 pojawia się nasze ID, a nie wbudowane.

### Korelacja domyślnie działa tylko w obrębie jednego agenta

`frequency` i `if_matched_sid` liczą wyłącznie zdarzenia z tego samego agenta, chyba że reguła ma
`<global_frequency />` (`src/analysisd/eventinfo.c`). Bez tej opcji próg brute-force rósł z liczbą podów `web`
(przy dwóch podach alarm padł dopiero przy 9. próbie), a 100118 nie zadziałałaby, gdyby udane logowanie
trafiło na inny węzeł.

### `frequency="10"` oznacza dokładnie 10 zdarzeń

Sprawdzone w `wazuh-logtest` 4.14.11.

### `wazuh-logtest` nie zapisuje alertów i nie odróżnia agentów

„Alert to be generated” znaczy tylko, że log wygenerowałby alert. Problemu z korelacją między agentami logtest
nie pokaże, bo wszystkie linie w sesji pochodzą z jednego źródła. Reguły korelujące trzeba sprawdzić na
prawdziwych logach ([Test na prawdziwych logach](reguly.md#test-na-prawdziwych-logach)).

## Adres IP klienta

### Prawdziwe IP klienta wymaga `externalTrafficPolicy: Local` w Traefiku

Przy domyślnym `Cluster` ServiceLB k3s podmienia adres źródłowy (SNAT), więc aplikacja widzi adres wewnętrzny.
Django bierze **ostatni** wpis `X-Forwarded-For`, czyli ten dopisany przez Traefika; wcześniejsze może
podrobić klient.

### Log dostępowy gunicorna domyślnie zawiera adres Traefika, nie klienta

Wbudowane reguły webowe widziały więc wszystkich klientów pod jednym adresem, a `firewall-drop` zablokowałby
Traefika. Inkwell podmienia adres w `gunicorn.conf.py` na ostatni wpis `X-Forwarded-For`.

## Audyt API Kubernetesa

### Tożsamość nie odróżnia atakującego od automatyzacji

Z `k3s.yaml` wszyscy są `system:admin`/`system:masters`, a CI i watchdog wołają `k3s kubectl` lokalnie na
masterze, więc są tym samym użytkownikiem i tym samym certem (`credential-id`). Jedyny czysty wyróżnik to
`sourceIPs`: automatyzacja = `127.0.0.1`, atak z zewnątrz = jego adres. Uwaga: sourceIPs to lista
[X-Forwarded-For…, X-Real-Ip, adres połączenia], a wszystko poza ostatnim wpisem ustawia klient nagłówkami.
Dlatego reguły sprawdzają tylko ostatni wpis. Ostatniego wpisu nie da się podrobić z sieci (TCP/TLS wymaga
pakietu zwrotnego), a być `127.0.0.1` może tylko ktoś już na masterze (łapią to inne czujniki: logowanie SSH,
FIM na `/etc/rancher/k3s`) albo pod z `hostNetwork` (reguła 100159, następny punkt). Detekcja jest więc
warstwowa.

### `sourceIPs=127.0.0.1` nie znaczy „ktoś zalogowany na masterze”

Pod z `hostNetwork` dzieli loopback węzła, więc łączy się z API jako `127.0.0.1` i wygląda jak automatyka.
Odróżnić go od kontrolerów działających w procesie k3s da się tylko po
`authentication.kubernetes.io/pod-name`, które apiserver dokleja wyłącznie do żądań z poda. Dlatego 100159
pasuje na surową linię (nazwa pola ma kropki i ukośnik), a nie na pole.

### `kubectl exec` to `verb=get`

Exec idzie przez websocket (k3s 1.37), więc nie jest to `create`. Reguła kotwiczy na `objectRef.subresource`
(`exec` lub `attach`), nigdy na verbie. Exec loguje też dwa etapy (`ResponseStarted` + `ResponseComplete` z
tym samym `auditID`) — żeby nie dublować alertu, `ResponseStarted` jest w `omitStages` polityki, a reguły
pinują `stage=ResponseComplete`.

### Pody z workloadów tworzą kontrolery z localhostu

Człowieka widać więc tylko na etapie Deploymentu/Joba. Dlatego polityka audytu musi mieć poziom `Request` dla
`apps` i `batch`, a reguła 100152 sprawdza surowy log (`<match>`), a nie pola `requestObject.*`.

### JSON Patch zapisuje pole inaczej niż zwykły patch

`kubectl patch --type=json` daje `"path":"/spec/…/hostPID","value":true`, a nie `"hostPID":true`. Reguły na
surowej linii muszą sprawdzać oba zapisy. 100152 i 100160 patrzą tylko na `path`, więc zgłoszą też usunięcie
pola albo ustawienie `false`: to świadomy wybór, bo kolejność `path` i `value` ustala klient.

## Agent i indexer

### Czujnik musi startować przed tym, co obserwuje

Logcollector czyta nowy plik od końca, czyli tylko linie dopisane po starcie. `only-future-events no` nie
pomaga nowemu agentowi, bo wznawia od zakładki z poprzedniego zatrzymania, a nowy agent jej nie ma. Gdy agent
instalował się po k3s, audyt z pierwszych minut klastra był na dysku mastera, ale nie w Wazuhu (test odbudowy
18.12.2026: 0 z 35 zmian RBAC przez Helma). Dlatego Inkwell instaluje agenta przed k3s, a rola `k3s_server`
tworzy pusty `audit.log`, restartuje agenta i czeka na „Analyzing file … audit.log” w `ossec.log`. Pusty plik:
koniec to początek.

### Kropki w nazwach pól JSON zmieniają typ pola w indexerze

Etykieta `app.kubernetes.io/name` jest rozwijana w obiekt `app → kubernetes → io/name`, a etykieta `app:
cert-manager` to tekst w tym samym miejscu (`labels.app`). Typ pola ustala pierwszy dokument w dziennym
indeksie, a każdy kolejny z innym typem indexer odrzuca. Alert jest wtedy w `alerts.json` i na Slacku, ale
**nie ma go w panelu**, a jedynym śladem jest „Cannot index event” w logu Filebeata (18.12.2026: 2 z 35
alertów odbudowy). Da się to też wywołać celowo (tzw. zatruwanie mapowania). Naprawa: szablon
`wazuh-k8s-audit` (`order: 1`, dokładany do szablonu `wazuh` z `order: 0`, rola `wazuh_manager`,
`tasks/index_template.yml`) z `data.requestObject` jako `enabled: false`. Treść żądania widać w alercie, ale
nie da się po niej wyszukiwać. Szablon działa od następnego dziennego indeksu. Musi być typu legacy jak
`wazuh`: gdy do indeksu pasuje szablon composable, legacy są ignorowane.
