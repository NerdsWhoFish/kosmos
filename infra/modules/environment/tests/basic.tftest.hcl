mock_provider "google" {
  mock_data "google_project" {
    defaults = {
      number = "123456789012"
    }
  }

  mock_resource "google_service_account" {
    defaults = {
      email = "kosmos-mock@kosmos-test.iam.gserviceaccount.com"
      name  = "projects/kosmos-test/serviceAccounts/kosmos-mock@kosmos-test.iam.gserviceaccount.com"
    }
  }

  mock_resource "google_cloud_run_v2_service" {
    defaults = {
      uri = "https://kosmos-mock-123456789012.us-east1.run.app"
    }
  }
}

mock_provider "grafana" {}

run "preserve_frontend_error_investigation_routing" {
  command = plan
  variables {
    project_id               = "kosmos-test"
    environment              = "test"
    integration_secret_value = "test-only-integration-secret-value"
    intake_secret_value      = "test-only-intake-signing-secret-value"
    manage_grafana           = true
    grafana_faro_app_id      = "902"
    grafana_frontend_error_labels = {
      autofix  = "true"
      severity = "critical"
    }
    grafana_frontend_error_contact_point = "Grok Bot autofix v3"
  }
  assert {
    condition = (
      one(grafana_rule_group.kosmos[0].rule).labels == tomap({
        environment = "test"
        service     = "kosmos"
        autofix     = "true"
        severity    = "critical"
      }) &&
      one(one(grafana_rule_group.kosmos[0].rule).notification_settings).contact_point == "Grok Bot autofix v3"
    )
    error_message = "Explicit investigation labels and direct contact point must survive unrelated deployments."
  }
  assert {
    condition = alltrue([
      for data in one(grafana_rule_group.kosmos[0].rule).data :
      jsondecode(data.model).conditions[0].reducer.type == "last" &&
      !contains(keys(jsondecode(data.model).conditions[0].reducer), "params") &&
      !contains(keys(jsondecode(data.model).conditions[0]), "type")
      if data.ref_id == "B"
    ])
    error_message = "The classic condition must preserve the live model without reintroducing omitted optional fields."
  }
}

run "external_otel_headers_preserve_shared_identity_and_rollback" {
  command = plan
  variables {
    project_id                  = "kosmos-test"
    environment                 = "test"
    image_digest                = "us-east1-docker.pkg.dev/kosmos-test/kosmos/kosmos@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    otel_exporter_otlp_endpoint = "https://otel.example.com"
    integration_secret_value    = "test-only-integration-secret-value"
    intake_secret_value         = "test-only-intake-signing-secret-value"
    otel_exporter_headers_secrets = {
      web  = { secret_id = "local-kosmos", version = "5" }
      jobs = { secret_id = "local-kosmos", version = "5" }
    }
  }
  assert {
    condition = alltrue(flatten([
      for service in [google_cloud_run_v2_service.kosmos[0], google_cloud_run_v2_service.jobs[0]] : [
        for env in service.template[0].containers[0].env :
        (
          env.value_source[0].secret_key_ref[0].secret == "local-kosmos" &&
          env.value_source[0].secret_key_ref[0].version == "5"
        ) if env.name == "OTEL_EXPORTER_OTLP_HEADERS"
      ]
    ]))
    error_message = "Both process roles must pin the same canonical-service credential."
  }
  assert {
    condition = (
      google_secret_manager_secret_iam_member.external_otel_headers["web"].member == "serviceAccount:${google_service_account.runtime.email}" &&
      google_secret_manager_secret_iam_member.external_otel_headers["jobs"].member == "serviceAccount:${google_service_account.worker.email}" &&
      alltrue([for grant in values(google_secret_manager_secret_iam_member.external_otel_headers) : grant.secret_id == "local-kosmos"]) &&
      contains(keys(google_secret_manager_secret.runtime), "otel_exporter_headers") &&
      contains(keys(google_secret_manager_secret_iam_member.worker), "OTEL_EXPORTER_OTLP_HEADERS")
    )
    error_message = "Grant only the specified secret to each runtime and preserve legacy access for rollback."
  }
}

run "reject_partial_external_otel_cutover" {
  command = plan
  variables {
    project_id                  = "kosmos-test"
    environment                 = "test"
    otel_exporter_otlp_endpoint = "https://otel.example.com"
    integration_secret_value    = "test-only-integration-secret-value"
    intake_secret_value         = "test-only-intake-signing-secret-value"
    otel_exporter_headers_secrets = {
      web = { secret_id = "local-kosmos", version = "1" }
    }
  }
  expect_failures = [var.otel_exporter_headers_secrets]
}

override_resource {
  target = google_service_account.worker
  values = {
    email = "kosmos-worker@kosmos-test.iam.gserviceaccount.com"
    name  = "projects/kosmos-test/serviceAccounts/kosmos-worker@kosmos-test.iam.gserviceaccount.com"
  }
}

run "bootstrap_defaults" {
  command = plan

  variables {
    project_id               = "kosmos-test"
    environment              = "test"
    integration_secret_value = "test-only-integration-secret-value"
    intake_secret_value      = "test-only-intake-signing-secret-value"
  }

  assert {
    condition     = output.region == "us-east1"
    error_message = "default region must be us-east1"
  }

  assert {
    condition     = output.name_prefix == "kosmos-test"
    error_message = "name prefix must include the environment"
  }

  assert {
    condition     = output.deploy_service == false && output.service_url == null
    error_message = "Cloud Run must not deploy until an immutable image digest is supplied"
  }

  assert {
    condition     = output.attachments_bucket == "kosmos-test-attachments"
    error_message = "attachment bucket must derive from the project by default"
  }

  assert {
    condition     = output.firestore_database == "(default)"
    error_message = "Kosmos must use the project's default Firestore database"
  }

  assert {
    condition     = length(output.secret_ids) == 5
    error_message = "all runtime secret containers must be managed by the environment module"
  }

  assert {
    condition     = length(google_iam_workload_identity_pool.github.display_name) <= 32
    error_message = "the workload identity pool display name must fit GCP's limit"
  }

  assert {
    condition     = var.min_instances == 0 && var.max_instances == 3
    error_message = "Cloud Run defaults must preserve scale-to-zero and the cost cap"
  }

  assert {
    condition     = var.uptime_check_enabled
    error_message = "reusable deployments must retain uptime monitoring by default"
  }

  assert {
    condition     = google_cloud_tasks_queue.jobs.rate_limits[0].max_concurrent_dispatches == 1
    error_message = "the async queue must serialize Google Contacts mutations and preserve the near-free cost cap"
  }

  assert {
    condition     = length(google_firestore_index.pagination) == 5
    error_message = "filtered cursor pagination must ship its required Firestore indexes"
  }

  assert {
    condition     = google_project_service.required["gmail.googleapis.com"].service == "gmail.googleapis.com"
    error_message = "the environment must enable the Gmail API used by Google Workspace jobs"
  }

  assert {
    condition     = google_project_service.required["people.googleapis.com"].service == "people.googleapis.com"
    error_message = "the environment must enable the People API used by shared Google Contacts sync"
  }
}

run "production_service" {
  command = plan

  variables {
    project_id                  = "kosmos-production"
    environment                 = "production"
    image_digest                = "us-east1-docker.pkg.dev/kosmos-production/kosmos/kosmos@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    public_url                  = "https://kosmos.nerdswhofish.com"
    google_client_id            = "client.apps.googleusercontent.com"
    allowed_google_domains      = ["nerdswhofish.com", "theoutdoorprogrammer.com", "apollorion.com"]
    organization_id             = "nerds-who-fish"
    faro_url                    = "https://faro.example.com/collect"
    otel_exporter_otlp_endpoint = "https://otlp.example.com/otlp"
    billing_account_id          = "000000-000000-000000"
    budget_notification_email   = "owner@example.com"
    manage_grafana              = true
    grafana_frontend_otlp_logs  = true
    integration_secret_value    = "test-only-integration-secret-value"
    intake_secret_value         = "test-only-intake-signing-secret-value"
    uptime_check_enabled        = false
  }

  assert {
    condition     = output.deploy_service
    error_message = "an immutable image digest must enable Cloud Run"
  }

  assert {
    condition     = length(google_cloud_run_v2_service.kosmos) == 1 && length(google_cloud_run_v2_service.jobs) == 1
    error_message = "production must create public web and private job services"
  }

  assert {
    condition     = google_cloud_run_v2_service.kosmos[0].template[0].scaling[0].min_instance_count == 0
    error_message = "production must scale to zero"
  }

  assert {
    condition     = google_cloud_run_v2_service.jobs[0].template[0].scaling[0].min_instance_count == 0 && google_cloud_run_v2_service.jobs[0].template[0].scaling[0].max_instance_count == 1
    error_message = "the private worker must scale to zero with a one-instance cost cap"
  }

  assert {
    condition     = google_cloud_run_v2_service.jobs[0].template[0].service_account == google_service_account.worker.email
    error_message = "the private worker must use its dedicated least-privilege identity"
  }

  assert {
    condition     = contains([for env in google_cloud_run_v2_service.jobs[0].template[0].containers[0].env : env.value if env.name == "KOSMOS_ATTACHMENTS_BUCKET"], google_storage_bucket.attachments.name)
    error_message = "durable cleanup jobs must use the real attachment bucket instead of an in-memory blob store"
  }

  assert {
    condition     = google_project_iam_custom_role.worker_signing_cleanup.permissions == toset(["storage.objects.delete"])
    error_message = "cleanup must only delete objects, without reading, listing, creating, or overriding retention"
  }

  assert {
    condition     = google_storage_bucket_iam_member.worker_signing_cleanup.bucket == google_storage_bucket.attachments.name && google_storage_bucket_iam_member.worker_signing_cleanup.member == "serviceAccount:${google_service_account.worker.email}" && google_storage_bucket_iam_member.worker_signing_cleanup.role == google_project_iam_custom_role.worker_signing_cleanup.name
    error_message = "the delete-only grant must belong to the dedicated worker and attachment bucket"
  }

  assert {
    condition     = google_storage_bucket_iam_member.worker_signing_cleanup.condition[0].expression == "resource.type == \"storage.googleapis.com/Object\" && resource.name.startsWith(\"projects/_/buckets/kosmos-production-attachments/objects/nerds-who-fish/signing/\")"
    error_message = "worker deletion must be restricted to this organization's signing object prefix"
  }

  assert {
    condition     = tonumber(google_storage_bucket.attachments.retention_policy[0].retention_period) == 2592000 && google_storage_bucket.attachments.uniform_bucket_level_access && google_storage_bucket.attachments.public_access_prevention == "enforced" && !google_storage_bucket.attachments.force_destroy
    error_message = "cleanup access must preserve 30-day retention, private bucket access, and deletion protection"
  }

  assert {
    condition = alltrue([
      for rule in google_storage_bucket.attachments.lifecycle_rule :
      one(rule.action).type != "Delete" || (
        coalesce(one(rule.condition).days_since_noncurrent_time, 0) > 0 &&
        coalesce(one(rule.condition).age, 0) == 0
      )
    ])
    error_message = "active documents must remain indefinitely; every lifecycle deletion must require a noncurrent version and omit age-based expiration"
  }

  assert {
    condition     = length([for env in google_cloud_run_v2_service.jobs[0].template[0].containers[0].env : env if contains(["KOSMOS_SESSION_SECRET", "KOSMOS_INTAKE_SECRET"], env.name)]) == 0
    error_message = "the private worker must not receive web-only signing secrets"
  }

  assert {
    condition     = length(google_cloud_run_v2_service_iam_member.jobs) == 1 && google_cloud_run_v2_service_iam_member.jobs[0].member == "serviceAccount:${google_service_account.job_invoker.email}"
    error_message = "only the dedicated job identity may invoke the private worker"
  }

  assert {
    condition     = contains([for env in google_cloud_run_v2_service.jobs[0].template[0].containers[0].env : env.value if env.name == "KOSMOS_JOB_INVOKER_SERVICE_ACCOUNT"], google_service_account.job_invoker.email)
    error_message = "the worker must sign Cloud Tasks requests with the dedicated invoker identity"
  }

  assert {
    condition     = contains([for env in google_cloud_run_v2_service.kosmos[0].template[0].containers[0].env : env.value if env.name == "KOSMOS_JOB_TARGET_URL"], google_cloud_run_v2_service.jobs[0].uri)
    error_message = "the web service must enqueue tasks to the actual private worker URL"
  }

  assert {
    condition     = length([for env in google_cloud_run_v2_service.jobs[0].template[0].containers[0].env : env.value if env.name == "KOSMOS_JOB_TARGET_URL"]) == 0
    error_message = "the worker must derive its generated Cloud Run URL from the authenticated scheduler request"
  }

  assert {
    condition     = google_cloud_scheduler_job.integration_sync[0].schedule == "0 9-17 * * 1-5" && google_cloud_scheduler_job.integration_sync[0].time_zone == "America/New_York"
    error_message = "integration synchronization must run hourly from 9 through 5 on weekdays"
  }

  assert {
    condition     = google_cloud_scheduler_job.integration_sync[0].http_target[0].oidc_token[0].service_account_email == google_service_account.job_invoker.email
    error_message = "the scheduler must authenticate as the dedicated job invoker"
  }

  assert {
    condition     = google_cloud_run_v2_service.kosmos[0].template[0].scaling[0].max_instance_count == 3
    error_message = "production must retain the default cost cap"
  }

  assert {
    condition     = contains([for env in google_cloud_run_v2_service.kosmos[0].template[0].containers[0].env : env.value if env.name == "KOSMOS_ALLOWED_GOOGLE_DOMAINS"], "apollorion.com,nerdswhofish.com,theoutdoorprogrammer.com")
    error_message = "production must pass the sorted Google domain allowlist to Cloud Run"
  }

  assert {
    condition     = contains([for env in google_cloud_run_v2_service.kosmos[0].template[0].containers[0].env : env.value if env.name == "KOSMOS_ORGANIZATION_ID"], "nerds-who-fish")
    error_message = "production must pass the shared organization scope to Cloud Run"
  }

  assert {
    condition     = length(google_billing_budget.kosmos) == 1 && length(google_monitoring_notification_channel.billing_email) == 1
    error_message = "billing inputs must enable both the project budget and email channel"
  }

  assert {
    condition     = length(google_monitoring_alert_policy.server_errors) == 1
    error_message = "production must alert on Cloud Run server errors"
  }

  assert {
    condition     = length(google_monitoring_alert_policy.uptime) == 0 && length(google_monitoring_alert_policy.job_failures) == 1 && length(google_monitoring_alert_policy.scheduler_failures) == 1 && google_monitoring_alert_policy.queue_backlog.enabled
    error_message = "production must disable only the opted-out uptime alert and retain operational alerts"
  }

  assert {
    condition     = length(google_monitoring_uptime_check_config.health) == 0
    error_message = "production must omit the opted-out public health check"
  }


  assert {
    condition     = length(grafana_dashboard.kosmos) == 1 && length(grafana_rule_group.kosmos) == 1
    error_message = "production must manage the Kosmos Grafana dashboard and alert rule"
  }
  assert {
    condition = (
      one([
        for panel in jsondecode(grafana_dashboard.kosmos[0].config_json).panels :
        panel.targets[0].expr if panel.title == "Frontend errors"
      ]) == "{service_name=\"kosmos\",service_namespace=\"browser\"} | deployment_environment_name=\"production\" | telemetry_synthetic!=\"true\" | detected_level=~\"error|fatal\"" &&
      one([
        for data in one(grafana_rule_group.kosmos[0].rule).data :
        jsondecode(data.model).expr if data.ref_id == "A"
      ]) == "sum(count_over_time({service_name=\"kosmos\",service_namespace=\"browser\"} | deployment_environment_name=\"production\" | telemetry_synthetic!=\"true\" | detected_level=~\"error|fatal\" [5m]))"
    )
    error_message = "The dashboard and alert must select production Kosmos browser relay errors."
  }
}

run "custom_signing_cleanup_scope" {
  command = plan

  variables {
    project_id               = "kosmos-other"
    environment              = "test"
    image_digest             = "us-east1-docker.pkg.dev/kosmos-other/kosmos/kosmos@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    attachments_bucket_name  = "custom-private-documents"
    organization_id          = "other-organization"
    integration_secret_value = "test-only-integration-secret-value"
    intake_secret_value      = "test-only-intake-signing-secret-value"
  }

  assert {
    condition     = contains([for env in google_cloud_run_v2_service.jobs[0].template[0].containers[0].env : env.value if env.name == "KOSMOS_ATTACHMENTS_BUCKET"], "custom-private-documents")
    error_message = "cleanup must follow a deployment's configured bucket instead of assuming the project default"
  }

  assert {
    condition     = google_storage_bucket_iam_member.worker_signing_cleanup.condition[0].expression == "resource.type == \"storage.googleapis.com/Object\" && resource.name.startsWith(\"projects/_/buckets/custom-private-documents/objects/other-organization/signing/\")"
    error_message = "cleanup IAM must follow the configured bucket and organization without exposing other document prefixes"
  }

  assert {
    condition     = google_storage_bucket_iam_member.worker_signing_cleanup.member != google_storage_bucket_iam_member.runtime_attachments.member && google_storage_bucket_iam_member.worker_signing_cleanup.role != google_storage_bucket_iam_member.runtime_attachments.role
    error_message = "worker cleanup must not reuse the web service's identity or broad object administrator role"
  }
}
