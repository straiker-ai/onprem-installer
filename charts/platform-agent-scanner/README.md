# Straiker Agent Scanner Helm Chart

This Helm chart deploys the Straiker Agent Scanner to Kubernetes with separate scheduler and worker deployments.

## Prerequisites

- Kubernetes cluster (1.29.0+)
- Helm 3.x
- AWS EKS cluster with IAM roles for service accounts (IRSA) configured
- AWS ECR repository with the Agent Scanner image
- PostgreSQL database

## Quick Start

```bash
helm upgrade --install agent-scanner ./deploy/helm/agent-scanner \
  --namespace straiker \
  --create-namespace \
  --values ./deploy/helm/agent-scanner/values.yaml
```

## Configuration

### Required Values

Update the following values in `values.yaml`:

```yaml
straiker:
  agentscanner:
    database:
      url: "postgres://user:pass@host:5432/agent_scanner?sslmode=require"
    sink:
      cognito:
        clientId: "YOUR_CLIENT_ID"
        clientSecret: "YOUR_CLIENT_SECRET"
    serviceAccount:
      annotations:
        eks.amazonaws.com/role-arn: "arn:aws:iam::YOUR_ACCOUNT:role/YOUR_POD_ROLE"
    image:
      registry: "YOUR_ACCOUNT.dkr.ecr.us-east-1.amazonaws.com/straiker"
      version: "latest"
```

### Environment-Specific Values

```bash
# Development
helm upgrade --install agent-scanner ./deploy/helm/agent-scanner \
  --namespace straiker-dev \
  --values ./deploy/helm/agent-scanner/values.yaml \
  --values ./deploy/helm/agent-scanner/values/values-dev.yaml

# Production
helm upgrade --install agent-scanner ./deploy/helm/agent-scanner \
  --namespace straiker-prod \
  --values ./deploy/helm/agent-scanner/values.yaml \
  --values ./deploy/helm/agent-scanner/values/values-prod.yaml
```

## Architecture

The chart creates two separate deployments:

1. **Scheduler** — Schedules scan jobs for enabled configs (leader-elected, 1 replica default)
2. **Worker** — Processes scan jobs from River queue (horizontally scalable, 2 replicas default)

Additional resources:
- **ServiceAccount** — For AWS IAM role integration (IRSA)
- **Service** — ClusterIP service for health/metrics endpoints
- **ConfigMap** — Application configuration

## Monitoring

### Health Checks

- **Liveness Probe**: `/health`
- **Readiness Probe**: `/ready`

### Metrics

- **Prometheus**: `/metrics`

## Scaling

Workers scale independently from the scheduler:

```bash
kubectl scale deployment agent-scanner-worker --replicas=5 -n straiker
```

HPA is available for workers:

```yaml
straiker:
  agentscanner:
    worker:
      hpa:
        enabled: true
        minReplicas: 3
        maxReplicas: 10
        targetCPUUtilizationPercentage: 70
```

## Troubleshooting

### Common Issues

1. **Image Pull Errors**
   ```bash
   aws ecr describe-images --repository-name straiker/3p-agent-scanner
   ```

2. **Service Account Issues**
   ```bash
   kubectl describe serviceaccount straiker-3p-scanner-sa -n straiker
   ```

3. **Health Check Failures**
   ```bash
   kubectl logs -f deployment/agent-scanner-worker -n straiker
   kubectl describe pod -l app.straiker.io/app=agent-scanner -n straiker
   ```

## Uninstall

```bash
helm uninstall agent-scanner -n straiker
```

## Values Reference

| Parameter | Description | Default |
|-----------|-------------|---------|
| `straiker.agentscanner.port` | Service port | `8080` |
| `straiker.agentscanner.logLevel` | Log level | `info` |
| `straiker.agentscanner.workerCount` | River worker concurrency | `10` |
| `straiker.agentscanner.database.url` | PostgreSQL connection string | Required |
| `straiker.agentscanner.database.maxOpenConns` | Max open DB connections | `25` |
| `straiker.agentscanner.database.maxIdleConns` | Max idle DB connections | `5` |
| `straiker.agentscanner.sink.compass.url` | Compass API URL | Required |
| `straiker.agentscanner.sink.pathfinder.url` | Pathfinder API URL | Required |
| `straiker.agentscanner.sink.configScanner.url` | Config Scanner API URL | Required |
| `straiker.agentscanner.sink.cognito.tokenUrl` | Cognito token URL | Required |
| `straiker.agentscanner.sink.cognito.clientId` | Cognito client ID | Required |
| `straiker.agentscanner.sink.cognito.clientSecret` | Cognito client secret | Required |
| `straiker.agentscanner.sqs.queueUrl` | SQS queue URL (optional) | `""` |
| `straiker.agentscanner.sqs.region` | SQS region | `""` |
| `straiker.agentscanner.scheduler.replicas` | Scheduler replicas | `1` |
| `straiker.agentscanner.worker.replicas` | Worker replicas | `2` |
| `straiker.agentscanner.worker.hpa.enabled` | Enable HPA for workers | `false` |
| `straiker.agentscanner.image.registry` | ECR registry | Required |
| `straiker.agentscanner.image.name` | Image name | `3p-agent-scanner` |
| `straiker.agentscanner.image.version` | Image tag | `latest` |
