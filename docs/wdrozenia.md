[← README](../README.md)

# Zmiany i wdrożenia

Jak przygotować komputer, zmienić infrastrukturę lub konfigurację serwera i co robią workflowy w GitHub Actions.
Zmiana reguł: [Reguły i dekodery](reguly.md#zmiana-reguł-dekoderów-lub-konfiguracji-agentów).
Aktualizacja wersji Wazuha: [Odtwarzanie](odtwarzanie.md#aktualizacja-wazuha).

## Przygotowanie środowiska (raz)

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

`vault.yml` zawiera pięć sekretów:
- `vault_wazuh_registration_password`: to samo hasło rejestracji agentów co w Vaulcie repozytorium Inkwell,
- `vault_wazuh_slack_webhook_url`: adres webhooka Slacka ([Powiadomienia](operacje.md#powiadomienia-slack)),
- `vault_wazuh_admin_password`: hasło użytkownika `admin` panelu i indexera ([Panel](operacje.md#panel)),
- `vault_wazuh_ai_reader_password`: hasło użytkownika indexera `wazuh-ai` ([Agent AI](operacje.md#agent-ai)),
- `vault_wazuh_heartbeat_url`: adres pingu w healthchecks.io ([Heartbeat](operacje.md#heartbeat-dead-mans-switch)).

Edycja: `EDITOR=nano ansible-vault edit inventory/group_vars/all/vault.yml`.

### Logowanie do GCP

- OpenTofu lokalnie: token konta zalogowanego w `gcloud` (alias wyżej). W CI: konta `tofu-plan` i `tofu-apply`
  przez Workload Identity Federation ([Wdrożenie automatyczne](#wdrożenie-automatyczne-cd)).
- `manager.yml` łączy się przez SSH tunelem IAP (`ProxyCommand` z `gcloud compute start-iap-tunnel`).
  Maszyna ma włączony OS Login: o dostępie decyduje IAM, a nazwa użytkownika pochodzi z profilu OS Login
  (`gcloud compute os-login describe-profile`). Lokalnie ustawia ją zmienna `WAZUH_SSH_USER`.

## Zmiana infrastruktury (OpenTofu)

1. Na nowej gałęzi zmieniasz pliki w `tofu/`, lokalnie `tofu fmt` i `tofu plan`.
2. Push i PR: workflow `tofu.yml` sprawdza formatowanie i składnię, a `tofu plan` (konto tylko do odczytu)
   trafia do PR-a jako komentarz. Przegląd planu to część review.
3. Merge do `main`: workflow liczy plan jeszcze raz. Jeśli są zmiany, zadanie `apply` czeka na zatwierdzenie
   w środowisku `infra` (Actions → „Review deployments”). Plan do przeczytania jest w podsumowaniu przebiegu.
   Zatwierdzenie stosuje **dokładnie ten plan** (plik `tfplan`); gdy stan zmienił się w międzyczasie, apply odmawia.
4. Plan bez zmian (np. sam komentarz w `.tf`) = zadanie `apply` pominięte, nic do zatwierdzania.

Lokalny `tofu apply` jest możliwy (konto Owner), ale tylko awaryjnie: omija review i nie zostawia śladu w Actions.

Zmiany zrobione poza kodem (konsola, `gcloud`) wykrywa codziennie `drift.yml`: czerwony przebieg oznacza różnicę
między GCP a kodem, szczegóły są w podsumowaniu. Niczego nie naprawia. Lokalnie: `tofu plan`.

## Konfiguracja serwera (Ansible)

Z katalogu `ansible`:

```bash
ansible-playbook playbooks/manager.yml    # swap, instalacja, konfiguracja Wazuha
```

Playbook jest idempotentny: drugie uruchomienie z rzędu daje `changed=0`.
Po merge'u zmian w `ansible/` lub `wazuh/` uruchamia go `deploy.yml` ([Wdrożenie automatyczne](#wdrożenie-automatyczne-cd)).

Podgląd bez zmian na serwerze: `ansible-playbook playbooks/manager.yml --check`. Zadania tylko do odczytu
(`wazuh-analysisd -t`, odczyt polityki ISM) mają `check_mode: false`, więc podgląd liczy na prawdziwych danych.
Podgląd z różnicami w plikach: `--check --diff -e wazuh_hide_secrets=false`. Ta flaga odsłania też adres
webhooka Slacka, więc używaj jej tylko lokalnie, nigdy w CI.

`ossec.conf` pochodzi w całości z szablonu `roles/wazuh_manager/templates/ossec.conf.j2`. Ręczne zmiany
na serwerze znikną przy następnym przebiegu. Zmienne są tylko w miejscach, które się zmieniają albo są tajne
(hasło rejestracji, webhook Slacka); reszta to dosłowna konfiguracja z instalatora 4.14.
Koszt: przy przejściu na nową wersję Wazuha nowe opcje z jej domyślnego `ossec.conf` trzeba przenieść
do szablonu samemu.

## Wdrożenie automatyczne (CD)

Każde konto GCP ma własną pulę Workload Identity Federation (WIF):

| Workflow i zadanie | Kiedy | Konto GCP | Pula WIF: warunek | Środowisko |
|---|---|---|---|---|
| `tofu.yml`: `plan` | PR i push do `main` ze zmianami w `tofu/` lub `tofu.yml` | `tofu-plan` (odczyt) | `github-plan`: PR, a z `main` także push, harmonogram i ręczne uruchomienie | brak |
| `drift.yml` | codziennie i ręcznie | `tofu-plan` (odczyt) | jak wyżej | brak |
| `tofu.yml`: `apply` | push do `main`, gdy plan ma zmiany | `tofu-apply` | `github-apply`: `main` + środowisko `infra` | `infra` |
| `deploy.yml`: `snapshot` | tylko przy aktualizacji Wazuha | `tofu-apply` | jak wyżej | `infra` |
| `restore.yml`: `plan`, `apply` | ręcznie | `tofu-apply` | jak wyżej | `infra` |
| `deploy.yml`: `deploy` | push do `main` ze zmianami w `ansible/`, `wazuh/` lub `deploy.yml`, ręcznie albo z `restore.yml` | `github-deploy` | `github`: `main` + środowisko `wazuh` | `wazuh` |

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
- **Konto `wazuh-ai-reader`** ([lokalny agent AI](operacje.md#agent-ai)) nie jest używane przez CI. Właściciel
  podszywa się pod nie swoim `gcloud` (`serviceAccountTokenCreator` nadane na koncie, nie w projekcie).
  Ma tylko tunel IAP, odczyt maszyn i OS Login **bez sudo** na maszynie `wazuh`.
- **SSH:** runner tworzy klucz na jeden przebieg i rejestruje go w OS Login na 60 minut.
- **Hasło do Vaulta** jest sekretem środowiska `wazuh`, więc widzi je tylko zatwierdzone zadanie.
- **Publiczne repo, więc publiczne plany.** Komentarze, podsumowania przebiegów i artefakt `tfplan` (1 dzień)
  może zobaczyć każdy zalogowany użytkownik GitHuba. Tekst planu maskuje wartości `sensitive`, ale plik
  `tfplan` zawiera stan w jawnej postaci. Dlatego w kodzie OpenTofu nie ma sekretów. Gdyby kiedyś były
  potrzebne: atrybuty write-only (`*_wo`, nie trafiają do stanu ani planu) albo szyfrowanie planu
  ([Plany](plany.md)).

## Pozostałe workflowy

| Workflow | Kiedy | Co sprawdza |
|---|---|---|
| `rules.yml` | PR, przed wdrożeniem, co tydzień | dekodery i reguły na tymczasowym managerze ([opis](reguly.md#automatyczne-testy-reguł)) |
| `ansible.yml` | PR, przed wdrożeniem | składnia, instalator, `ansible-lint` |
| `lint.yml` | PR | workflowy (`actionlint`) i skrypty powłoki (`shellcheck`) |
| `security.yml` | PR | konfiguracja `tofu/` (`trivy`) i sekrety w całej historii gita (`gitleaks`) |
| `wazuh-updates.yml` | co tydzień | czy jest nowa wersja Wazuha i czy oficjalny instalator się nie zmienił |

Dependabot co tydzień proponuje nowe wersje akcji i pakietów Pythona. Wyjątki skanerów są w `.trivyignore`
i `.gitleaksignore`, każdy z powodem; część wyjątków `trivy` ma datę ważności, po której check znów będzie czerwony.

[`ansible.yml`](../.github/workflows/ansible.yml) sprawdza składnię playbooków, skrót i wersję instalatora oraz uruchamia `ansible-lint`
w najostrzejszym profilu `production`. Wyjątki od reguł są pojedyncze i z uzasadnieniem: w `.ansible-lint.yml`
(dla całego repo) albo jako `# noqa` przy jednym zadaniu.

Checki `rules`, `ansible`, `plan` (z `tofu.yml`), `lint` i `security` są wymagane: czerwone CI blokuje merge do `main`.

`tofu.yml` startuje przy każdym PR-ze. Gdy PR nie zmienia `tofu/` ani `tofu.yml`, kroki planu są pomijane,
a zadanie kończy się sukcesem. Workflow z filtrem `paths` nie zgłosiłby checka wcale i zablokowałby taki PR na stałe.
