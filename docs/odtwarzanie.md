[← README](../README.md)

# Aktualizacja i odtwarzanie

| Sytuacja | Co zrobić |
|---|---|
| Nowa wersja Wazuha | [Aktualizacja Wazuha](#aktualizacja-wazuha) |
| Maszyna zepsuta, dane mają zostać | [Odbudowa ze snapshotu](#ze-snapshotu) |
| Maszyna od zera, dane mogą przepaść | [Odbudowa ręczna](#ręcznie-bez-workflow) |
| Nie ma projektu GCP | [Od pustego projektu](#od-pustego-projektu) |
| Zmiana projektu GCP | [Przeniesienie](#przeniesienie-do-innego-projektu) |
| Klaster Inkwell postawiony od nowa | [Weryfikacja potoku](#weryfikacja-potoku-po-odbudowie-klastra) |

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

## Ochrona przed usunięciem

Maszyna Wazuha (z historią alertów na dysku) ma dwie warstwy ochrony:
- `lifecycle { prevent_destroy = true }`: każdy plan, który usuwa lub odtwarza maszynę, kończy się błędem,
- `deletion_protection = true`: API Google odmawia usunięcia z dowolnego narzędzia (konsola, `gcloud`, OpenTofu).

Obraz systemu jest w `ignore_changes`: nowy obraz w rodzinie `ubuntu-2404-lts-amd64` nie powoduje odtworzenia maszyny.

## Kopie zapasowe (snapshoty)

Dysk maszyny ma codzienny snapshot o 02:00 UTC (`tofu/snapshots.tf`), przechowywany 7 dni
w regionie maszyny. Krócej niż retencja alertów (30 dni), bo snapshot zawiera te same dane osobowe.
Snapshoty są przyrostowe: kolejne zajmują tylko zmienione bloki. Zatrzymana maszyna też dostaje
snapshot (dysk istnieje niezależnie od maszyny).

- `on_source_disk_delete = APPLY_RETENTION_POLICY`: po usunięciu dysku (np. `-replace`) jego snapshoty
  zostają do końca zwykłej retencji (7 dni), więc jest z czego odtworzyć, a potem znikają same.
- Snapshot działającej maszyny jest *crash-consistent* (stan jak po nagłym wyłączeniu prądu).
  Indexer zwykle się z niego podnosi, ale bez gwarancji.
- Odtworzenie: [Odbudowa maszyny](#odbudowa-maszyny).

Lista snapshotów:
```bash
gcloud compute snapshots list --project="$WAZUH_PROJECT" --filter="labels.app=wazuh" \
  --format="table(name,creationTimestamp,storageBytes)"
```

## Odbudowa maszyny

### Ze snapshotu

Historia alertów zostaje, z wyjątkiem tej po ostatnim snapshocie. Ochrony nie trzeba zdejmować PR-em, robi to workflow.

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

### Ręcznie, bez workflow

1. PR zdejmujący ochronę (`deletion_protection = false` i `prevent_destroy = false` w `tofu/main.tf`), merge, apply.
2. Odtworzenie maszyny, lokalnie z `tofu/`:
   ```bash
   # ze snapshotu
   tofu apply -replace=google_compute_instance.wazuh -var "wazuh_boot_snapshot=global/snapshots/NAZWA"
   # od czystego obrazu (historia alertów przepada)
   tofu apply -replace=google_compute_instance.wazuh
   ```
3. Tylko od czystego obrazu: `ansible-playbook playbooks/manager.yml` z katalogu `ansible/`.
   Instalator generuje nowy certyfikat panelu, a hasło `admin` ustawia z Vaulta playbook.
4. PR przywracający ochronę.

### Co wraca samo

Podpięcie harmonogramu snapshotów oraz role OS Login dla `github-deploy` i `wazuh-ai-reader`
są tworzone od nowa w tym samym przebiegu (`replace_triggered_by`: nazwa nowej maszyny jest taka sama,
więc bez tego OpenTofu by ich nie odtworzył). Agenty wracają same: stały adres (`network_ip`)
i blok `<force>` w `ossec.conf`.

### Test odtworzenia ze snapshotu

13.12.2026, snapshot z 02:26 UTC:

| Co | Wynik |
|---|---|
| `tofu apply` | 2 min 13 s |
| do pierwszego nowego alertu | ok. 5 min |
| agenty | 3 × `Active`, bez ręcznych kroków |
| utracone alerty (RPO) | 02:26–09:42 UTC, czyli od ostatniego snapshotu (maksymalnie 24 h) |
| Ansible `--check` po odtworzeniu | `changed=0` |
| wykryty błąd | rola `osAdminLogin` nie wróciła; poprawka: `replace_triggered_by` w `iam.tf` |
| workflow `restore.yml` (13.12.2026) | odtworzenie i weryfikacja OK; deploy w tym samym przebiegu nie dostał sekretu Vaulta → `secrets: inherit` |

## Od pustego projektu

0. Wartości nowego projektu: [Przeniesienie do innego projektu](#przeniesienie-do-innego-projektu), krok 1.
1. Bucket na stan (jedyny zasób tworzony ręcznie: nie może przechowywać stanu, który nim zarządza):
   ```bash
   gcloud storage buckets create gs://"$WAZUH_PROJECT"-tfstate --project="$WAZUH_PROJECT" \
     --location=<region z terraform.tfvars> --uniform-bucket-level-access --public-access-prevention
   gcloud storage buckets update gs://"$WAZUH_PROJECT"-tfstate --versioning
   ```
2. `cd tofu && tofu init && tofu apply` lokalnie (konto Owner: kont `tofu-plan` i `tofu-apply` jeszcze nie ma).
3. GitHub: środowiska `infra` i `wazuh` (zatwierdzanie, tylko `main`, bez pomijania przez adminów),
   sekret `ANSIBLE_VAULT_PASSWORD` w środowisku `wazuh`, zmienne repozytorium `GCP_PROJECT_ID`
   i `GCP_PROJECT_NUMBER` ([Przeniesienie do innego projektu](#przeniesienie-do-innego-projektu), krok 3).
4. Aplikacja Slack i webhook ([Powiadomienia](operacje.md#powiadomienia-slack)) i check w healthchecks.io
   ([Heartbeat](operacje.md#heartbeat-dead-mans-switch)), oba adresy do Vaulta. `ansible-playbook playbooks/manager.yml`.
5. Po stronie Inkwell peering `to-wazuh` wraca do `ACTIVE` sam.

**Nie usuwaj całości przez `tofu destroy`.** Usunięta pula WIF blokuje swoje ID przez 30 dni,
więc ponowne `apply` z tymi samymi nazwami pul się nie uda.

Odbudowa od czystego obrazu po przejściu na OpenTofu nie była jeszcze testowana
([odtworzenie ze snapshotu](#test-odtworzenia-ze-snapshotu) było). Wynik z Ansible (8.12.2026):
usunięcie 2 min 20 s, od pustego projektu do działającego Wazuha 10 min 43 s, agenty wróciły jako `Active`
bez ręcznych kroków.

Odbudowa od czystego obrazu tworzy nowe CA indexera. Agent AI (`wazuh-ai-agent`) zgłosi wtedy błąd
certyfikatu i trzeba pobrać nowy `root-ca.pem` (README agenta: Uruchomienie). Odtworzenia ze snapshotu
to nie dotyczy: certyfikaty są na tym samym dysku.

## Przeniesienie do innego projektu

Wartości projektu są w trzech miejscach, po jednym na narzędzie:

| Gdzie | Co | Kto czyta |
|---|---|---|
| `tofu/terraform.tfvars` | `project_id`, `region`, `zone`, `state_bucket`, podsieci, peering | OpenTofu (lokalnie i w CI) |
| GitHub → Settings → Secrets and variables → Actions → Variables | `GCP_PROJECT_ID`, `GCP_PROJECT_NUMBER` | `tofu.yml`, `drift.yml`, `deploy.yml`, `restore.yml` (logowanie przez WIF) |
| `ansible/inventory/group_vars/all/main.yml` | `gcp_project`, `gcp_zone` | Ansible (tunel IAP) |

Kolejność:
1. Nowe wartości w `tofu/terraform.tfvars` i `ansible/inventory/group_vars/all/main.yml`
   oraz `WAZUH_PROJECT` i `WAZUH_ZONE` w powłoce ([README](../README.md#wymagania)).
2. Procedura [Od pustego projektu](#od-pustego-projektu) (bucket, `tofu init`, `tofu apply`).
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

Brak zmiennych w GitHubie zatrzymuje `tofu.yml` i `deploy.yml` z czytelnym błędem przed logowaniem do GCP.
Niezgodność między miejscami kończy się błędem uprawnień (konto z jednego projektu nie ma dostępu do drugiego),
a nie zmianą w złym projekcie.

## Weryfikacja potoku po odbudowie klastra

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

Test pełnej odbudowy klastra (teardown + `site.yml` w Inkwellu, 17.12.2026): detekcja audytu API wróciła automatycznie.
Polityka przyszła z roli `k3s_server`, master sam dołączył do grupy `k3s-master`, a scenariusze S1–S4 zostały
ponownie wykryte bez ręcznych kroków.
