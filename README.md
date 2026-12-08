# wazuh-gcp

Serwer [Wazuh](https://wazuh.com) (SIEM/XDR) w osobnym projekcie Google Cloud, monitorujący klaster k3s
aplikacji [Inkwell](https://github.com/mariuszderda/inkwell-app). Cała infrastruktura i konfiguracja
serwera są opisane w Ansible: od pustego projektu do działającego Wazuha z agentami i własnymi regułami
jednym poleceniem, w około 10 minut.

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
- **logi kontenerów** z namespace'u `inkwell` (`/var/log/containers/*_inkwell_*.log`);
- domyślnie w Wazuhu: logowania SSH, audyt konfiguracji systemu (SCA), podatności pakietów.

### Własne reguły

[`wazuh/rules/local_rules.xml`](wazuh/rules/local_rules.xml), zakres ID `100100–100199`:

| ID | Poziom | Zdarzenie | MITRE ATT&CK |
|---|---|---|---|
| 100100 | 10 | zmiana pliku w `/etc/rancher/k3s/` | T1543 |
| 100101 | 10 | nowy plik w `/etc/rancher/k3s/` | |
| 100102 | 10 | usunięty plik z `/etc/rancher/k3s/` | |
| 100103 | 12 | zmiana binarki lub skryptu k3s w `/usr/local/bin/` | T1554 |

Wbudowane alerty FIM mają niskie poziomy (5–7). Zmiana konfiguracji klastra jest ważniejsza niż zmiana
zwykłego pliku, więc reguły podnoszą jej poziom.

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
  rules/local_rules.xml          własne reguły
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
- `manager.yml` łączy się przez SSH tunelem IAP (`ProxyCommand` z `gcloud compute start-iap-tunnel`)
  kluczem `~/.ssh/google_compute_engine`. Klucz tworzy pierwsze `gcloud compute ssh`.

## Użycie

Zawsze z katalogu `ansible`:

```bash
ansible-playbook playbooks/site.yml       # wszystko
ansible-playbook playbooks/infra.yml      # tylko infrastruktura GCP
ansible-playbook playbooks/manager.yml    # tylko serwer i konfiguracja Wazuha
```

Playbooki są idempotentne: drugie uruchomienie z rzędu daje `changed=0`.

### Zmiana reguł lub konfiguracji agentów

1. Edytujesz plik w `wazuh/` i robisz commit.
2. `ansible-playbook playbooks/manager.yml`.

Zabezpieczenia przed zepsuciem działającego serwera:
- `agent.conf` jest sprawdzany przez `verify-agent-conf` przed wgraniem. Plik z błędem nie trafia na serwer.
  Manager sam roześle poprawny plik agentom, a agenty zrestartują się same.
- Po zmianie reguł handler najpierw uruchamia `wazuh-analysisd -t`, a dopiero gdy test przejdzie,
  restartuje managera. Błąd w regule zatrzymuje playbook, a manager działa dalej na starej konfiguracji.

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
- lista adresów administratora `admin_cidrs` zamiast jednego adresu.

## Dalsze kroki

- reguły dla logów aplikacji Django (nieudane logowania) i automatyczna reakcja (active response),
- audit log Kubernetesa (API serwera k3s),
- Cloud Audit Logs z projektu Inkwell przez Pub/Sub,
- retencja indeksów z alertami (dysk 60 GB).
