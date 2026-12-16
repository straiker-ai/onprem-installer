data "aws_caller_identity" "current" {}

locals {
  common_tags = {
    vendor      = "Straiker"
    build       = "onprem"
    project     = var.cluster_name
    managed_by  = "terraform"
    environment = "onprem"
  }

  # Relative image paths — must match charts/straiker-artifact/values.yaml's
  # imageMirror.images[].destRepository (source of the actual mirror) and
  # charts/straiker-system's own image repository values (nvidia.devicePlugin.image.repository,
  # opensearch subchart's default repo, etc. — the chart's own pulls once
  # global.dockerRegistry points at the mirror). ECR repos are created as
  # "${var.prefix}/<name>". Add here whenever an image joins that list.
  image_names = [
    "nvidia/k8s-device-plugin",
    "opensearchproject/opensearch",
    "timberio/vector",
    "valkey/valkey",
    "library/postgres",
    "maximhq/bifrost",
    "dexidp/dex",
    "library/caddy",
    "redpandadata/connect",
    "aws-observability/aws-otel-collector",
    "aws-cli/aws-cli",
    "liquibase/liquibase",
    "clickhouse/clickhouse-server",
    "karpenter/controller",
    "eks/aws-load-balancer-controller",
    "external-dns/external-dns",
    "external-secrets/external-secrets",
    "confluentinc/cp-kafka-msk-iam",
    "keycloak/keycloak",
    "straiker/frontend",
    "straiker/frontend-migrate",
    "straiker/vllm",
    "straiker/kev-lw-server",
    "straiker/argus",
    "straiker/iris",
    "straiker/api-gateway",
    "straiker/foundation",
    "straiker/foundation-migrations",
    "straiker/registry",
    "straiker/registry-migrations",
    "straiker/databridge",
    "straiker/databridge-migrations",
    "straiker/grid",
    "straiker/grid-migrations",
    "straiker/portico",
    "straiker/connect",
    "straiker/connect-migrations",
    "straiker/policy-consumer",
    "straiker/policy-consumer-migrations",
    # Pathfinder suite, surveyor and the Skywalker bridge (--pathfinder / --surveyor); envoy fronts the bridge.
    "envoyproxy/envoy",
    "straiker/pathfinder",
    "straiker/3p-ingest-api",
    "straiker/3p-agent-scanner",
    "straiker/agent-scanner-migrations",
    "straiker/bridge",
    "straiker/prism",
    "straiker/job-watcher",
    "straiker/fingerprint",
    "straiker/llm-model-scanner",
    "straiker/mcp-scanner",
    "straiker/skill-scanner",
  ]
}
