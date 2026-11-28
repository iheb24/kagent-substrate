output "labels" {
  description = "Common labels applied to all resources in this environment"
  value       = local.labels
}

output "cluster_name" {
  description = "Name of the GKE cluster"
  value       = google_container_cluster.kagent.name
}

output "cluster_location" {
  description = "Zone of the GKE cluster"
  value       = google_container_cluster.kagent.location
}

output "snapshot_bucket_name" {
  description = "GCS bucket for Agent Substrate snapshots"
  value       = google_storage_bucket.kagent_snapshots.name
}

output "substrate_storage_service_account_email" {
  description = "Google service account that Substrate storage sidecars impersonate via Workload Identity"
  value       = google_service_account.substrate_storage.email
}

output "nat_ip" {
  description = "Static external Cloud NAT IP for kagent-cluster egress (allowlist this /32 on vllm-gke)"
  value       = google_compute_address.nat.address
}
