resource "google_service_account" "substrate_storage" {
  account_id   = "kagent-substrate-storage"
  display_name = "kagent Substrate snapshot storage (PoC)"
}

resource "google_storage_bucket_iam_member" "substrate_storage_object_user" {
  bucket = google_storage_bucket.kagent_snapshots.name
  role   = "roles/storage.objectUser"
  member = "serviceAccount:${google_service_account.substrate_storage.email}"
}

resource "google_project_iam_member" "substrate_storage_gar_reader" {
  project = var.project_id
  role    = "roles/artifactregistry.reader"
  member  = "serviceAccount:${google_service_account.substrate_storage.email}"
}

resource "google_service_account_iam_member" "workload_identity_user" {
  for_each = toset(var.substrate_storage_ksas)

  service_account_id = google_service_account.substrate_storage.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "serviceAccount:${var.project_id}.svc.id.goog[ate-system/${each.value}]"
}

resource "google_service_account_iam_member" "substrate_storage_token_creator" {
  service_account_id = google_service_account.substrate_storage.name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = "serviceAccount:${google_service_account.substrate_storage.email}"
}
