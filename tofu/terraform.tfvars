# Wartości dla tego projektu. Przy przeniesieniu do innego projektu zmieniasz ten plik
# (oraz zmienne w GitHubie i ansible/inventory/group_vars/all/main.yml; docs/odtwarzanie.md: Przeniesienie).
project_id      = "wazuh-lab-516914"
region          = "europe-central2"
zone            = "europe-central2-a"
state_bucket    = "wazuh-lab-516914-tfstate"
github_repo     = "iWieczor/wazuh-gcp"
github_repo_id  = "1488175032"
github_owner_id = "95318717"

wazuh_subnet_cidr = "10.20.0.0/24"
wazuh_manager_ip  = "10.20.0.10"

agent_cidrs = [
  "10.10.0.0/24", # Inkwell
]

inkwell_network = "https://www.googleapis.com/compute/v1/projects/devops-automation-514010/global/networks/inkwell-vpc"

ai_agent_operator = "igor.wieczorek.1994@gmail.com"
