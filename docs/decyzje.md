[← README](../README.md)

# Decyzje

Dlaczego jest tak, a nie inaczej, razem ze świadomie zostawionymi lukami.
Nową decyzję dopisuj z datą i powodem.

## Dostęp i infrastruktura

### Brak publicznych portów

SSH i panel są dostępne tylko przez IAP, a o dostępie decyduje IAM, nie adres IP. Zmienny domowy adres IP
administratora nie ma znaczenia.

### Maszyna bez publicznego adresu

Do internetu (apt, bazy podatności, Slack) wychodzi przez Cloud NAT, który przepuszcza tylko połączenia
zaczęte przez nią. Koszt: ok. 1 USD miesięcznie plus 0,045 USD za GiB.

### Agenty tylko z sieci klastra

Porty 1514/1515 są otwarte tylko dla `10.10.0.0/24` (przez peering), a rejestracja wymaga hasła.

### Uprawnienia nadawane możliwie nisko

`osAdminLogin` na maszynie, nie w projekcie; dostęp kont CI do stanu na buckecie, nie w projekcie. Wyłącznie
zasoby `_member` (bez `_binding`/`_policy`), więc kod nie usuwa uprawnień, którymi nie zarządza.

### Infrastruktura tylko przez kod i review

Zmiany poza kodem codziennie wykrywa `drift.yml`. Zmiana typu maszyny wymagałaby jawnego
`allow_stopping_for_update`, więc literówka nie wyłączy serwera.

### API z `disable_on_destroy = false`

Usunięcie wpisu z `services.tf` nie wyłącza usługi w projekcie.

### Hasło rejestracji nie pozwala przejąć działającego agenta

Agent o tej samej nazwie zastępuje stary wpis tylko wtedy, gdy stary jest rozłączony od ponad 5 min
(`agents_disconnection_time` 2m + `disconnected_time` 5m w `ossec.conf`). Odbudowa klastra nie zostawia więc duplikatów,
a znajomość hasła nie wystarcza do podszycia się pod działający węzeł.

### Brak sieci `default`

Projekt nie ma sieci `default` (usunięta: jej reguły otwierały SSH i RDP na cały internet).

### Maszyna bez konta serwisowego

Brak bloku `service_account` w `tofu/main.tf`, bo Wazuh nie korzysta z API Google.
Dzięki temu root na maszynie nie daje żadnego dostępu do projektu GCP.

### Shielded VM z Secure Boot

Od 30.12.2026 maszyna startuje tylko z podpisanym bootloaderem i jądrem. vTPM i kontrola integralności były włączone
domyślnie, teraz pilnuje ich kod. Skutek: niepodpisane moduły jądra (np. DKMS) się nie załadują. Wyniki kontroli
integralności są w Cloud Logging, bez alertu.

### Domyślne konto Compute bez roli `editor`

Google nadaje ją automatycznie w nowym projekcie, a nic z tego konta nie korzysta. Kod pilnuje, żeby jej nie było
(`google_project_iam_member_remove` w `tofu/iam.tf`), a jej powrót zgłosi `drift.yml`.

## Sekrety i łańcuch dostaw

### Hasła nie trafiają do logów

Zadania z sekretami mają `no_log: true`.

### Treść plików k3s nie opuszcza węzłów

FIM ma `report_changes="no"`, bo `k3s.yaml` zawiera tokeny i klucze.

### Instalator Wazuha w GitHub Release, skrót w repo

Adres `packages.wazuh.com/<gałąź>/wazuh-install.sh` zawsze daje najnowszy patch, więc nie da się go przypiąć
(4.14.12 zastąpiła 4.14.11 dzień po dodaniu pliku do repo). Kopia jest w Release `wazuh-installer-<wersja>`, a
Ansible i CI sprawdzają ją skrótem z `wazuh/INSTALLER_SHA256`: podmieniony plik się nie uruchomi. Nie są
przypięte pobierane przez skrypt szablon i moduł Filebeata.

## Detekcja i alerty

### Wyciszenie localhostu ufa pochodzeniu żądania, nie samemu adresowi

Reguły 100150–100156 traktują `sourceIPs=127.0.0.1` jako automatykę (kontrolery k3s łączą się przez pętlę
zwrotną). Pod z `hostNetwork: true` na węźle sterującym (master nie ma taintów) też łączy się z API przez
`127.0.0.1`, więc odczyt sekretów, exec i zmiany RBAC z takiego poda były niewidoczne — nie wyciszone
wyjątkiem, lecz poza wszystkimi regułami (brak śladu nawet na poziomie 0). Jedyny czysty wyróżnik: apiserver
dokleja `authentication.kubernetes.io/pod-name` wyłącznie do żądań z poda, a kontrolery k3s działają w
procesie k3s, nie w podzie. Reguła 100159 łapie kombinację „localhost + pochodzenie z poda” (pomiar audit.log
19.12.2026: 0 takich żądań poza atakiem), poziom 12 na Slacka. Zweryfikowane atakiem: pod `hostNetwork` na
masterze czytający sekret przez `127.0.0.1:6443` nie zostawiał śladu w `alerts.json`, po regule trafia na
Slacka.

### Dostęp do węzła bez `privileged`: dwa czujniki (100160, 100104)

100152 szuka tylko `privileged: true`, a pod z `hostPath: /` daje roota na węźle bez tego pola. Atak
24.12.2026: pod utworzony z laptopa zapisał manifest w `/var/lib/rancher/k3s/server/manifests`, a k3s sam go
wdrożył jako `system:k3s-supervisor` z `127.0.0.1`, czyli źródła, które wyciszamy. Wynik: 0 alertów.

- **100160 (audyt)** widzi poda. Bez wyjątków: w 41 h audit.log, razem z postawieniem klastra, nie było ani
  jednego takiego żądania poza atakiem. Kandydat na wyjątek w przyszłości: `local-path-provisioner`.
- **100104 (FIM)** widzi plik, także gdy zapisze go root na masterze bez żadnego poda.

Ten sam atak po wdrożeniu: 100160 po ok. 1 s, 100104 po ok. 3 s, usunięcie pliku też zgłoszone, 3 wiadomości na
Slacku. To wykrywanie, nie blokada: atak nadal się udaje.

FIM pomija `mtime` i `inode`, bo k3s przy starcie zapisuje swoje manifesty od nowa. Test 24.12.2026: restart
k3s zapisał 14 z 16 plików, 0 alertów. Odbudowa klastra może dać serię 100104 (do 16 plików). Poziomu dla
nowych plików (554) nie obniżamy, bo dokładnie tak wygląda atak.

### Wyjątek dla Helma (100155) jest wąski, ale nie zerowy

Wycisza tylko `list` sekretów z selektorem `name=<wydanie>,owner=helm`, zakotwiczony na całym `requestURI`, w
`kube-system` i `cert-manager`. Selektor wykonuje serwer API, więc odpowiedź zawiera tylko sekrety z etykietą
`owner=helm`. Ryzyko szczątkowe: konto `helm-*` (w k3s zwykle cluster-admin) może dopisać etykietę
`owner=helm` sekretowi w tych dwóch namespace'ach i odczytać go po cichu. Sekretów aplikacji (`inkwell`) to
nie dotyczy.

### Zmiany RBAC przez Helma: ślad zamiast powiadomień (100157, 100158)

Joby `helm-install-*` przy każdej odbudowie klastra zmieniają ok. 35 obiektów RBAC w kilka sekund (pomiary
audit.log, 18–19.12.2026; restarty k3s Helma uruchamiają). Osobny alert na Slacku dla każdej zmiany zalałby
kanał, więc pojedyncze zmiany Helma mają poziom 10 (panel), a cała seria daje jedną wiadomość (100158). Seria
bez odbudowy = Helm uruchomiony przez kogoś innego, czyli sygnał do sprawdzenia. Świadoma luka: pojedyncza
zmiana RBAC skradzionym tokenem `helm-*` jest widoczna tylko w panelu. Konto i tak ma cluster-admin, więc to
raczej przyczółek niż eskalacja. Zmiany RBAC przez każdą inną tożsamość spoza localhostu idą na Slacka od razu
(100153, 100156).

### `HelmChart` zgłaszamy przy utworzeniu, nie po skutkach (100162)

Kto utworzy `HelmChart`, instaluje cokolwiek kontem `helm-*` z cluster-admin, a pojedyncze zmiany RBAC tego konta są
tylko w panelu (100157). Jedyny moment, w którym widać człowieka, to utworzenie obiektu. Treści chartu audyt nie
zapisuje (poziom `Metadata`), więc reguła mówi kto i co, a nie co było w środku.

### `delete` na obiektach RBAC jest bez alertu

Usunięcie bindingu lub roli odbiera uprawnienia, a nie je nadaje. Decyzja jest zapisana testem negatywnym w
`wazuh/tests/rules.yml`.

### FIM k3s przy odbudowie: szum świadomie zostawiony

Instalacja k3s na świeżym węźle dodaje 4 pliki na węzeł (`k3s`, `k3s-install.sh`, dwa skrypty), więc odbudowa
klastra daje 11–12 wiadomości 100103 (pomiary 18–19.12.2026, wszystkie `added`). Klaster działa 24/7, a
odbudowuje go tylko strażnik po awarii, więc seria jest rzadka i sama mówi „klaster postawiony od nowa”. Gdyby
odbudowy stały się częste, rozdzielić 100103 na podmianę (550, 553: Slack) i instalację (554: panel). Analiza
ataków: każdy sposób podmiany istniejącej binarki (nadpisanie, `mv`, `rm` + `cp`) daje 550 albo 553.

### Kanarek detekcji: cisza w audycie API to awaria (100161)

Heartbeat liczył alerty ze wszystkich źródeł, więc nie zauważyłby, że ucichł sam `audit.log`. Od 30.12.2026
CronJob w klastrze (Inkwell, `k8s/canary/`) co 10 min czyta sztuczny sekret, a heartbeat alarmuje po 40 min 
bez 100161. Sprawdza to całą drogę: API, `audit.log`, agent, reguły, indexer. Nie sprawdza Slacka ani pozostałych
reguł. Odczyt innego sekretu tym kontem albo tego sekretu innym kontem nadal daje 100151.

### Monitoring nie blokuje odbudowy (fail-open)

Agent instaluje się przed k3s, więc niedziałający manager mógłby zatrzymać odbudowę aplikacji przez strażnika.
Dlatego w Inkwellu oczekiwanie na połączenie z managerem i na otwarcie `audit.log` kończy się ostrzeżeniem
(„UWAGA: …”), a nie błędem. Koszt: odbudowa przy niedziałającym Wazuhu ma ślepą plamę w audycie, ale wtedy i
tak nic nie jest monitorowane. Odwrotny wybór (fail-closed) byłby właściwy, gdyby audyt był obowiązkiem, np.
regulacyjnym.
