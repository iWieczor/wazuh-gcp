# wazuh-gcp

Serwer [Wazuh](https://wazuh.com) (SIEM/XDR) w osobnym projekcie Google Cloud, monitorujący klaster k3s
aplikacji [Inkwell](https://github.com/mariuszderda/inkwell-app).

- **Infrastruktura** w OpenTofu, **konfiguracja serwera** w Ansible, wdrożenia przez GitHub Actions po zatwierdzeniu.
- **Własne reguły i dekodery** dla k3s, audytu API Kubernetesa, Django i logów webowych, testowane w CI
  na tymczasowym managerze Wazuha.
- **Bez publicznych portów i kluczy kont serwisowych:** dostęp przez tunel IAP, CI loguje się przez Workload Identity Federation.
- **Alerty na Slacku**, a awarię samego Wazuha zgłasza zewnętrzny heartbeat.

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

Agenty instaluje rola `wazuh_agent` w repozytorium Inkwell, także przy automatycznej odbudowie klastra.
To repo odpowiada za drugą stronę: serwer, sieć, reguły i konfigurację agentów.

| Element | Ustawienie |
|---|---|
| Maszyna | `e2-custom-4-8192` (4 vCPU, 8 GB RAM), dysk 60 GB `pd-balanced`, swap 4 GB, bez publicznego adresu |
| Ruch przychodzący | 1514/1515 tylko z podsieci klastra `10.10.0.0/24`; 22 i 443 tylko z zakresu IAP |
| Ruch wychodzący | Cloud NAT |
| Rejestracja agentów | wymaga hasła; działającego agenta nie da się przejąć, zastąpić można tylko rozłączonego od ponad 5 min |
| Kopie i retencja | codzienny snapshot dysku (7 dni), alerty 30 dni |
| Sekrety | Ansible Vault |

## Wymagania

- konto Google z dostępem do projektu Wazuha i zalogowany `gcloud`,
- OpenTofu 1.13 (ta sama wersja co w `tofu.yml`), Python 3 i Ansible (`ansible-core`),
- hasło do Ansible Vault tego repo (od właściciela, przez menedżer haseł).

Komendy w dokumentacji używają zmiennych powłoki (do `~/.bashrc`):

```bash
export WAZUH_PROJECT=wazuh-lab-516914 WAZUH_ZONE=europe-central2-a
```

Jawne `--project` zamiast `gcloud config set project`: obok jest projekt Inkwell, a domyślny projekt łatwo pomylić.
Konfiguracja OpenTofu i Vaulta: [Przygotowanie środowiska](docs/wdrozenia.md#przygotowanie-środowiska-raz).

## Szybki start

Panel (`https://localhost:8443`, użytkownik `admin`, hasło w Vaulcie):

```bash
gcloud compute start-iap-tunnel wazuh 443 --local-host-port=localhost:8443 \
  --project="$WAZUH_PROJECT" --zone="$WAZUH_ZONE"
```

Podgląd zmian bez wdrażania:

```bash
(cd tofu && tofu plan)
(cd ansible && ansible-playbook playbooks/manager.yml --check)
```

## Jak wprowadzać zmiany

Każda zmiana idzie przez PR do `main`.

| Co zmieniasz | Gdzie | Co się dzieje po merge'u |
|---|---|---|
| Reguły, dekodery, konfiguracja agentów | `wazuh/` | testy, zatwierdzenie `wazuh`, wdrożenie |
| Konfiguracja serwera | `ansible/` | testy, zatwierdzenie `wazuh`, wdrożenie |
| Infrastruktura GCP | `tofu/` | plan, zatwierdzenie `infra`, apply |
| Wersja Wazuha | `wazuh/VERSION`, `wazuh/INSTALLER_SHA256` | testy, zatwierdzenie `infra` i snapshot, zatwierdzenie `wazuh` i aktualizacja |
| Dokumentacja | `README.md`, `docs/` | nic się nie wdraża |

## Dokumentacja

| Dokument | Kiedy czytać |
|---|---|
| [Reguły i dekodery](docs/reguly.md) | co jest wykrywane, jak dodać i przetestować regułę |
| [Pułapki](docs/pulapki-wazuha.md) | reguła nie działa albo zaczynasz pisać nową |
| [Zmiany i wdrożenia](docs/wdrozenia.md) | przygotowanie komputera, CI/CD, konta i uprawnienia |
| [Operacje](docs/operacje.md) | panel, Slack, heartbeat, retencja, koszty, agent AI |
| [Aktualizacja i odtwarzanie](docs/odtwarzanie.md) | nowa wersja, awaria, snapshot, nowy projekt GCP |
| [Decyzje](docs/decyzje.md) | dlaczego jest tak, a nie inaczej, i jakie luki są świadome |
| [Plany](docs/plany.md) | co jeszcze jest do zrobienia |

## Katalogi

| Katalog | Zawartość |
|---|---|
| `tofu/` | sieć, maszyna, IAM, WIF, snapshoty |
| `ansible/` | rola `wazuh_manager`: instalacja, konfiguracja i aktualizacja serwera |
| `wazuh/` | reguły, dekodery, konfiguracja agentów, testy, wersja Wazuha |
| `scripts/` | uruchamianie testów reguł |
| `.github/workflows/` | testy, skanery, wdrożenia, wykrywanie dryfu, odtwarzanie |

Dokumentację trzymaj w `docs/`: zmiany w `wazuh/` i `ansible/` uruchamiają wdrożenie, a w `tofu/` plan infrastruktury.
