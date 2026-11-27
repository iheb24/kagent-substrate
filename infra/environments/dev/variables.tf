variable "project_id" {
  description = "The GCP project ID"
  type        = string
}

variable "region" {
  description = "GCP region"
  type        = string
  default     = "us-central1"
}

variable "zone" {
  description = "GCP zone for the zonal GKE cluster"
  type        = string
  default     = "us-central1-a"
}

variable "cluster_name" {
  description = "Name of the GKE cluster"
  type        = string
  default     = "kagent-cluster"
}

variable "my_public_ip" {
  description = "Your public IP address (e.g. 203.0.113.5) for GKE master authorized networks"
  type        = string
}

variable "system_machine_type" {
  description = "Machine type for the system node pool (hosts kagent, Substrate workers, postgres, TEI)"
  type        = string
  default     = "e2-standard-4"
}

variable "snapshot_retention_days" {
  description = "Days before snapshot objects (current and noncurrent versions) expire from the bucket"
  type        = number
  default     = 30
}

variable "substrate_storage_ksas" {
  description = "Kubernetes ServiceAccounts in the ate-system namespace allowed to impersonate the snapshot storage account via Workload Identity; names confirmed against the installed Substrate chart during platform install"
  type        = list(string)
  default     = ["ate-api-server", "atelet"]
}
