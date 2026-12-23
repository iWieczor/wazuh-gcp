# Deklaracje zmiennych. Wartości dla tego projektu są w terraform.tfvars.
# Żadna zmienna nie ma wartości domyślnej: zapomniana wartość kończy się błędem,
# zamiast po cichu użyć starego projektu.

variable "project_id" {
  description = "ID projektu GCP z Wazuhem"
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{4,28}[a-z0-9]$", var.project_id))
    error_message = "project_id musi być ID projektu GCP (małe litery, cyfry, myślniki, 6-30 znaków)."
  }
}

variable "region" {
  description = "Region sieci (np. europe-central2)"
  type        = string
}

variable "zone" {
  description = "Strefa maszyny Wazuha (np. europe-central2-a)"
  type        = string
}

variable "state_bucket" {
  description = "Bucket ze stanem OpenTofu; tworzony ręcznie (docs/odtwarzanie.md: Od pustego projektu)"
  type        = string
}

variable "github_repo" {
  description = "Repozytorium (właściciel/nazwa), z którego GitHub Actions loguje się do GCP przez WIF"
  type        = string
}

# Nazwa repo może się zwolnić (zmiana nazwy, usunięcie) i trafić do kogoś innego.
# Liczbowe ID nadaje GitHub, nigdy się nie zmieniają ani nie są używane ponownie.
variable "github_repo_id" {
  description = "Liczbowe ID repozytorium (gh api repos/OWNER/REPO --jq .id)"
  type        = string
  validation {
    condition     = can(regex("^[0-9]+$", var.github_repo_id))
    error_message = "github_repo_id: same cyfry."
  }
}

variable "github_owner_id" {
  description = "Liczbowe ID właściciela repozytorium (gh api repos/OWNER/REPO --jq .owner.id)"
  type        = string
  validation {
    condition     = can(regex("^[0-9]+$", var.github_owner_id))
    error_message = "github_owner_id: same cyfry."
  }
}

variable "wazuh_subnet_cidr" {
  description = "Podsieć Wazuha; nie może nakładać się na sieci połączone peeringiem"
  type        = string
}

variable "wazuh_manager_ip" {
  description = "Stały adres managera w podsieci Wazuha; agenty mają go w swojej konfiguracji"
  type        = string
}

variable "agent_cidrs" {
  description = "Podsieci, z których agenty mogą łączyć się z managerem (1514/1515)"
  type        = list(string)

  validation {
    condition     = alltrue([for c in var.agent_cidrs : can(cidrnetmask(c))])
    error_message = "Każdy element agent_cidrs musi być zakresem IPv4 w formacie CIDR, np. 10.10.0.0/24."
  }
}

variable "inkwell_network" {
  description = "Sieć klastra Inkwell (pełny self link), z którą jest peering"
  type        = string
}


variable "wazuh_boot_snapshot" {
  description = "Snapshot do odtworzenia dysku maszyny przy -replace (global/snapshots/NAZWA). null = czysty obraz Ubuntu."
  type        = string
  default     = null
}

variable "ai_agent_operator" {
  description = "Konto Google, które może podszywać się pod wazuh-ai-reader (lokalny agent AI)"
  type        = string

  validation {
    condition     = can(regex("^[^@\\s]+@[^@\\s]+$", var.ai_agent_operator))
    error_message = "ai_agent_operator: adres e-mail konta Google."
  }
}
