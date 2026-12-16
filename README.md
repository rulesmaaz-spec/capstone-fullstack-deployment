# Full-Stack Deployment on AWS EKS: Terraform, Ansible, Helm and GitHub Actions

![Terraform](https://img.shields.io/badge/IaC-Terraform-7B42BC?logo=terraform&logoColor=white)
![AWS](https://img.shields.io/badge/Cloud-AWS%20EKS-FF9900?logo=amazonaws&logoColor=white)
![Kubernetes](https://img.shields.io/badge/Kubernetes-1.34-326CE5?logo=kubernetes&logoColor=white)
![Helm](https://img.shields.io/badge/Packaging-Helm-0F1689?logo=helm&logoColor=white)
![Ansible](https://img.shields.io/badge/Config-Ansible-EE0000?logo=ansible&logoColor=white)
![GitHub Actions](https://img.shields.io/badge/CI%2FCD-GitHub%20Actions-2088FF?logo=githubactions&logoColor=white)

A production-style delivery platform for a three-tier web application. **Terraform** builds the AWS foundation (network, EKS cluster, RDS database, container registry), **Ansible** installs the cluster add-ons, **Helm** packages the application, and three **GitHub Actions** pipelines handle infrastructure, application delivery and teardown. The pipelines authenticate to AWS with **OIDC (no stored AWS keys)** and every deployment to AWS waits for a **manual approval**.

The application is **Shortly**, a URL shortener built with Flask, PostgreSQL (source of truth) and Redis (cache, rate limiter and leaderboard).

---

## Table of Contents

1. [Architecture](#architecture)
2. [The three pipelines](#the-three-pipelines)
3. [Repository structure](#repository-structure)
4. [What each part does](#what-each-part-does)
5. [Security design](#security-design)
6. [Deploy it yourself](#deploy-it-yourself)
7. [Proof it works](#proof-it-works)
8. [Resilience tests](#resilience-tests)
9. [Design decisions](#design-decisions)
10. [Cost and teardown](#cost-and-teardown)
11. [Known limitations and roadmap](#known-limitations-and-roadmap)

---

## Architecture

```mermaid
flowchart TB
    U[User] -->|HTTP| NLB[Network Load Balancer]

    subgraph AWS["AWS ap-south-1"]
        subgraph VPC["VPC 10.0.0.0/16"]
            subgraph PUB["Public subnets (2 AZs)"]
                NLB
                NAT[NAT Gateway]
            end
            subgraph PRIV["Private subnets (2 AZs)"]
                subgraph EKS["EKS cluster: 2 x t3.small nodes"]
                    ING[ingress-nginx]
                    F1[Flask pod]
                    F2[Flask pod]
                    R[Redis pod]
                    MS[metrics-server]
                end
                RDS[(RDS PostgreSQL 15)]
            end
        end
        ECR[(ECR: capstone-app)]
        SSM[(SSM Parameter Store)]
    end

    NLB --> ING
    ING --> F1
    ING --> F2
    F1 --> R
    F2 --> R
    F1 --> RDS
    F2 --> RDS
    ECR -.->|image pull| EKS
```

| Layer | Resource | Notes |
|---|---|---|
| Network | VPC with 2 public and 2 private subnets | Single NAT gateway (cost saving for a lab) |
| Compute | EKS, managed node group of 2 `t3.small` (min 1, max 3) | Nodes live in private subnets |
| Database | RDS PostgreSQL, `db.t3.micro`, 20 GB | Private subnets, port 5432 open to the VPC only |
| Registry | ECR `capstone-app` | Scan on push enabled |
| Entry point | ingress-nginx behind an AWS Network Load Balancer | Installed by Ansible |
| Observability base | metrics-server | Enables `kubectl top` and autoscaling later |
| Contract between pipelines | SSM parameters `/capstone/ecr_url`, `/capstone/rds_endpoint`, `/capstone/cluster_name` | The app pipeline reads these instead of touching Terraform |

---

## The three pipelines

### Infrastructure pipeline: `infra-apply.yml`

Triggered by changes to `terraform/**` or `ansible/**`, or manually.

```mermaid
flowchart LR
    A[Push or manual run] --> B[Manual approval<br/>environment: infrastructure]
    B --> C[OIDC login<br/>infra role]
    C --> D[terraform fmt check]
    D --> E[terraform validate]
    E --> F[terraform plan]
    F --> G[terraform apply]
    G --> H[Publish outputs to SSM]
    H --> I[Ansible: ingress-nginx and metrics-server]
```

### Application pipeline: `app-deploy.yml`

Triggered by changes to `app/**` or `k8s/**`, or manually.

```mermaid
flowchart TD
    A[Push to main] --> B[Hadolint: lint Dockerfile]
    B --> C[Build image locally<br/>tag = commit SHA]
    C --> D[Trivy scan<br/>report in step summary and artifact]
    D --> E[Save the exact scanned image as an artifact]
    E --> F{Manual approval<br/>environment: production}
    F -->|Approved| G[OIDC login<br/>app role, least privilege]
    G --> H[Load scanned image, push to ECR]
    H --> I[Read ECR URL, RDS endpoint and cluster name from SSM]
    I --> J[helm upgrade --install<br/>--atomic --wait]
    J --> K[Smoke test through the load balancer<br/>GET /health]
    K -->|Fail| L[helm rollback]
    K -->|Pass| M[Live]
    F -->|Rejected| X[Stopped]
```

The first job has no AWS access at all. Only after a human approves does the second job get cloud credentials.

### Destroy pipeline: `infra-destroy.yml`

Manual only. The operator must type `destroy` to confirm, then it removes the Helm releases and Kubernetes load balancers first, waits for AWS to clean them up, runs `terraform destroy` and deletes the SSM parameters.

All three share one **concurrency group**, so an infrastructure change and an app deployment can never run at the same time, and an in-progress deployment is never cancelled halfway through.

---

## Repository structure

```
.
├── .github/workflows/
│   ├── infra-apply.yml      # Terraform + SSM + Ansible
│   ├── app-deploy.yml       # Lint, build, scan, approve, deploy, smoke test
│   └── infra-destroy.yml    # Confirmed teardown
├── bootstrap/
│   └── main.tf              # State bucket, lock table, GitHub OIDC provider, IAM roles
├── terraform/
│   ├── backend.tf           # S3 remote state with locking
│   ├── main.tf              # VPC, ECR, EKS, RDS, SSM parameters
│   ├── variables.tf
│   └── outputs.tf
├── ansible/
│   ├── configure_cluster.yml  # ingress-nginx and metrics-server via Helm
│   └── requirements.yml       # kubernetes.core, amazon.aws collections
├── k8s/capstone-app/        # Helm chart
│   ├── Chart.yaml
│   ├── values.yaml
│   └── templates/
│       ├── _helpers.tpl
│       ├── deployment.yaml  # Flask app
│       ├── service.yaml
│       ├── ingress.yaml
│       ├── configmap.yaml
│       ├── secret.yaml
│       └── redis.yaml       # Redis deployment and service
├── app/
│   ├── app.py               # Shortly (Flask)
│   ├── Dockerfile           # Multi-stage, non-root
│   └── requirements.txt
└── docs/                    # Screenshots
```

---

## What each part does

### 1. Bootstrap (`bootstrap/`)
Creates what everything else depends on, once, with local state:
- S3 bucket (versioned) and DynamoDB table for Terraform remote state and locking
- GitHub **OIDC identity provider** in AWS
- **Infra role**, assumable only by the `infrastructure` GitHub Environment of this repository
- **App role**, assumable only by the `production` GitHub Environment, with a narrow policy: push to one ECR repository, describe the EKS cluster and read `/capstone/*` SSM parameters

### 2. Infrastructure (`terraform/`)
- VPC from the community module (2 AZs, public and private subnets, NAT), tagged for Kubernetes load balancers
- ECR repository with scan-on-push
- EKS cluster and managed node group, with **access entries** giving the two pipeline roles and the administrator cluster access
- RDS PostgreSQL in private subnets behind a security group that only allows the VPC
- SSM parameters that publish the outputs the app pipeline needs
- State stored remotely in S3 with encryption and locking

### 3. Cluster configuration (`ansible/`)
Ansible runs from the pipeline and configures the cluster with the `kubernetes.core` collection:
- connects to EKS, installs **ingress-nginx** with an AWS Network Load Balancer and waits until the load balancer has an address
- installs **metrics-server** (with the kubelet TLS flag EKS needs)

### 4. Application chart (`k8s/capstone-app/`)
- Deployment with 2 replicas, `runAsNonRoot`, resource requests and limits, a **readiness probe** on `/health` (checks Redis and PostgreSQL) and a **liveness probe** on `/livez` (process only)
- ConfigMap for settings, Secret for the database password, ClusterIP service and an nginx Ingress
- Redis Deployment and Service with `redis-cli ping` probes and resource limits
- Image repository, tag, database host and password are injected at deploy time and never committed

### 5. Application (`app/`)
Shortly is a small service with real caching behaviour:

| Endpoint | Purpose |
|---|---|
| `POST /shorten` | Creates a short link (rate limited per client IP, idempotent for the same URL) |
| `GET /<code>` | Redirects and records the click. The `X-Cache` header shows `HIT` or `MISS` |
| `GET /stats/<code>` | Click count and last click time, read from PostgreSQL |
| `GET /api/top` | Leaderboard from a Redis sorted set |
| `DELETE /links/<code>` | Deletes a link and invalidates its cache entry |
| `GET /livez` | Liveness probe |
| `GET /health` | Readiness probe, reports `cache` and `database` status and the pod name |

Data design: **PostgreSQL is the source of truth** for links and clicks. **Redis holds derived data only**: the link cache (cache-aside with a TTL), the rate-limit counters and the leaderboard. If the Redis pod is restarted, the cache and leaderboard reset, but PostgreSQL remains the source of truth. Once Redis is available again, the app continues serving and repopulates the cache on demand.

The image is built in two stages (compile dependencies, then a slim runtime image), runs as a non-root user and serves with Gunicorn.

---

## Security design

- **No long-lived AWS keys anywhere.** Pipelines assume IAM roles through GitHub OIDC and receive short-lived credentials.
- **Two separate roles with different powers.** The app pipeline's role can only push one image, describe the cluster and read its own SSM parameters. Each role trusts a specific GitHub Environment claim.
- **Human approval before anything touches AWS.** Both the `infrastructure` and `production` environments require a reviewer, and GitHub emails the reviewer.
- **Scan before deploy, deploy what was scanned.** The image is built once, scanned, saved as an artifact and then loaded and pushed by the deploy job, so the pushed image is the one that was scanned.
- **Secrets stay out of Git.** The database password lives in GitHub Secrets and is passed to Terraform as an environment variable and to Helm with `--set-string`.
- **Private by default.** Worker nodes and the database sit in private subnets, the database accepts traffic from the VPC only, and only the load balancer is public.
- **Non-root workloads.** The container image runs as a dedicated user and the pod spec enforces `runAsNonRoot`.
- **Safe rollouts.** `helm --atomic` reverts a failed release, and a smoke test through the real load balancer triggers `helm rollback` if the new version is unhealthy.
- **Protected state.** Terraform state is versioned, encrypted and locked.
- **EKS access entry.** EKS access entries explicitly grant cluster access only to the two pipeline roles and the administrator, instead of relying on a shared aws-auth ConfigMap.

---

## Deploy it yourself

### Prerequisites
- AWS account and CLI configured with administrator access for the one-time bootstrap
- Terraform, `kubectl` and Helm on your machine
- A GitHub repository (fork or copy of this one)

### 1. Bootstrap

```bash
cd bootstrap
terraform init
terraform apply
# Note the outputs: infra_role_arn and app_role_arn
```

Update the repository name in the two trust policies in `bootstrap/main.tf` to match yours, and the bucket name in `terraform/backend.tf` to the bucket this step created.

### 2. Configure GitHub

**Settings → Secrets and variables → Actions**, add:

| Secret | Value |
|---|---|
| `INFRA_ROLE_ARN` | `infra_role_arn` output |
| `APP_ROLE_ARN` | `app_role_arn` output |
| `DB_PASSWORD` | A strong database password |

**Settings → Environments**, create `infrastructure` and `production`, each with **required reviewers**.

### 3. Provision the infrastructure

Run the **Infra Apply Pipeline** from the Actions tab and approve it. This creates the network, cluster and database, publishes the SSM parameters and installs ingress-nginx and metrics-server.

### 4. Deploy the application

Push a change under `app/` or `k8s/` (or run **App Deploy Pipeline** manually) and approve the deployment when asked.

### 5. Verify

```bash
aws eks update-kubeconfig --region ap-south-1 --name capstone-eks
kubectl get nodes
kubectl get pods
kubectl get ingress          # the ADDRESS column is your load balancer URL

curl http://<LOAD_BALANCER>/health
curl -s -X POST http://<LOAD_BALANCER>/shorten \
  -H 'Content-Type: application/json' \
  -d '{"url":"https://example.com/a/very/long/path"}'
```

### 6. Tear down

For normal cost saving, run only **Infra Destroy Pipeline**. The bootstrap layer costs effectively $0 and can be kept.
If you want to completely remove everything, including the S3 state bucket, DynamoDB lock table, OIDC provider and IAM roles, run **terraform destroy** inside **bootstrap/** after ensuring the S3 bucket has force_destroy = true or after emptying all object versions. Re-running the project later will then require repeating the bootstrap step and updating GitHub Secrets.

---

## Proof it works

**1. Bootstrap applied: 8 resources (state bucket, versioning, lock table, OIDC provider, two roles, policies)**

![Bootstrap](docs/1.bootstrap.png)

**2. Infrastructure pipeline run: all steps green (Terraform checks, plan, apply, SSM publish, Ansible)**

![Infra pipeline summary](docs/2.1.provision_infra.png)

![Infra pipeline steps](docs/2.2.provision_infra.png)

**3. Application pipeline: scan finished, then deployment waits for human approval**

![Waiting for approval](docs/3.2.png)

![Review dialog](docs/3.3.png)

![Approval email](docs/3.1deployment_review_notification_on_mail.png)

**4. After approval, the deployment succeeds**

![Deployed](docs/3.4.app_deployed_successfully.png)

**5. Trivy report published in the Actions run summary**

![Trivy summary](docs/4.1.trivy_report_as_proof.png)

![Trivy details](docs/4.2.triviy_report_as_proof.png)

**6. Artifacts kept by the run: the scanned image and the Trivy report**

![Artifacts](docs/5.artifacts.png)

**7. Cluster state: 2 nodes Ready, app and Redis pods running, ingress with an AWS load balancer address**

![Cluster check](docs/6.check_nodes.png)

**8. Live application through the load balancer**

![Web result](docs/8.web_result.png)

**9. Data recorded in the database**

![Link record](docs/record_of_link.png)

![Top clicks](docs/record_top_clicks.png)

---

## Resilience tests

| # | Test | What I did | Result |
|---|---|---|---|
| 1 | **Load balancing** | Called `/health` repeatedly through the load balancer | Responses came from two different pods, so traffic is spread across both replicas |
| 2 | **Self-healing** | Deleted one Flask pod | The Deployment started a replacement that was `Running` and `Ready` in about 25 seconds |
| 3 | **Cache is disposable** | Deleted the Redis pod | Redis keys and the leaderboard were gone. The dashboard still showed all links and clicks from PostgreSQL, and the app kept working |

**Load balancing**

![Pod 1](docs/9.1.load_balancing_both_nodes.png)

![Pod 2](docs/9.2.load_balancing_both_nodes.png)

**Self-healing**

![Auto healing](docs/10.auto_healing_pod.png)

**Redis pod deletion: the cache is empty afterwards, the data is not lost**

![Redis deletion](docs/11.1.redis_pod_deletion_stateless.png)

![Dashboard after Redis loss](docs/11.2.redis_data_gone.png)

![Leaderboard after Redis loss](docs/11.3.redis_data_gone.png)

```mermaid
flowchart LR
    A[Delete Redis pod] --> B[Cache and leaderboard empty]
    B --> C[PostgreSQL untouched<br/>links and clicks intact]
    C --> D[Cache refills on demand]
```

---

## Design decisions

**Why OIDC instead of access keys?** Keys can leak and rarely get rotated. OIDC gives each pipeline run short-lived credentials tied to a repository and environment.

**Why two IAM roles?** The infrastructure pipeline needs broad permissions, the app pipeline does not. Splitting them limits the damage if the app pipeline is ever compromised.

**Why publish outputs to SSM?** The app pipeline needs the registry URL, database endpoint and cluster name, but it should not run Terraform or read Terraform state. SSM acts as a small contract between the two pipelines.

**Why build once, scan, then deploy the same image?** Rebuilding in the deploy job could produce a different image from the one that was scanned. Passing the scanned image as an artifact guarantees they are identical.

**Why manual approval gates?** Provisioning and deploying to AWS are the actions with real cost and risk, so a person confirms them. The approval email makes it hard to miss.

**Why Terraform, Ansible and Helm together?** Each does what it is best at: Terraform owns cloud resources, Ansible configures the platform inside the cluster, and Helm packages the application.

**Why `--atomic` plus a smoke test?** `--atomic` catches releases that never become ready. The smoke test catches releases that start but are unhealthy, and the pipeline then rolls them back.

**Why delete load balancers before `terraform destroy`?** Kubernetes creates AWS load balancers that Terraform does not know about. If they still exist, they block VPC deletion and the destroy fails.

**Why a shared concurrency group?** Two pipelines changing the same environment at once can corrupt state or leave a half-deployed release. Queueing them avoids it.

---

## Cost and teardown

This project creates billable resources: the EKS control plane, two EC2 worker nodes, a NAT gateway, a load balancer and an RDS instance. Run the destroy pipeline as soon as you finish testing.

---

## Known limitations and roadmap

I know where this setup falls short of production, and these are the items I would close next:

- [ ] **Make the vulnerability scan a gate.** Trivy currently reports but does not block the pipeline (`exit-code: 0`). Trivy is run in report-only mode for the lab; in production it should be a blocking gate after upgrading Gunicorn and base image.
- [ ] **Pin apt package versions** in the Dockerfile (Hadolint reports DL3008 warnings)
- [ ] **Scope down the infrastructure role.** It has `AdministratorAccess`, which is acceptable for a lab but not for production.
- [ ] **Better secret handling.** Use AWS Secrets Manager with External Secrets instead of passing the password through Helm values.
- [ ] **Harden RDS:** Multi-AZ, encryption at rest, automated backups, final snapshot and deletion protection
- [ ] **HTTPS** with ACM or cert-manager (the ingress is HTTP only today)
- [ ] **Horizontal Pod Autoscaler**, since metrics-server is already installed
- [ ] **Managed Redis** (ElastiCache) if the cache ever needs to survive restarts
- [ ] **Monitoring and alerts** with Prometheus and Grafana
- [ ] **GitOps** with Argo CD instead of pushing deployments from CI
- [ ] **Use S3 native state locking** (`use_lockfile`) instead of the deprecated DynamoDB parameter

---

## Author

**Mohammad Maaz**
GitHub: [@rulesmaaz-spec](https://github.com/rulesmaaz-spec)