[← README](../README.md)

# Plany

Pomysły do zrobienia. Zrobiony punkt usuń w tym samym PR-ze.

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
- lokalnie podszywanie się pod konto serwisowe zamiast tokenu konta Owner,
- Cloud Audit Logs z projektu Inkwell przez Pub/Sub,
- `hostPath` ukryty w `PersistentVolume`: pod odwołuje się wtedy tylko do PVC, więc 100160 go nie widzi.
    Wymaga poziomu `Request` dla `persistentvolumes` w polityce audytu (Inkwell) i osobnej reguły,
- `agent/pod-manifests` po odbudowie klastra: agent startuje przed k3s, a realtime pomija katalog, którego
  nie było przy starcie agenta. Sprawdzić i w razie potrzeby tworzyć katalog wcześniej, jak `server/manifests`,
- wyciszenia SAR-ów (`subjectaccessreviews`, `tokenreviews`).
