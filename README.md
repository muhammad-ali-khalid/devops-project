# Poll & Quick Vote — DevSecOps on AWS

A small polling app (`frontend`: static site + Express, `backend`: Express REST API +
Mongoose/MongoDB) wrapped in a complete DevOps/DevSecOps layer:

- **Containers:** multi-stage, non-root, pinned-base Docker images; one-command local stack.
- **12-stage pipeline** (GitHub Actions): secret scan → lint → format → Dockerfile lint →
  tests → SonarCloud → Snyk → build → Trivy → push to ECR → rolling deploy → smoke test
  with **automatic rollback**.
- **AWS (ap-southeast-2):** VPC over 2 AZs, ALB, Auto Scaling Group in private subnets,
  ECR, Secrets Manager, SSM, CloudWatch logs/dashboard/alarms → SNS. No SSH, no static keys.

---

## Contents

1. [Architecture](#1-architecture)
2. [Repository layout](#2-repository-layout)
3. [Branching strategy](#3-branching-strategy)
4. [Run locally](#4-run-locally)
5. [CI/CD pipeline](#5-cicd-pipeline)
6. [GitHub setup](#6-github-setup)
7. [AWS build (step by step)](#7-aws-build-step-by-step)
8. [Deployments, smoke tests and rollback](#8-deployments-smoke-tests-and-rollback)
9. [Scaling and load testing](#9-scaling-and-load-testing)
10. [Observability](#10-observability)
11. [Security](#11-security)
12. [Operations and troubleshooting](#12-operations-and-troubleshooting)
13. [Cost](#13-cost)
14. [Teardown](#14-teardown)

---

## 1. Architecture

```
                         Internet
                            │  :80 (:443 with ACM cert)
               ┌────────────▼─────────────┐
               │ Application Load Balancer │  public subnets (AZ a + AZ b)
               │  /api/* → backend TG :5000│  SG: 80/443 from 0.0.0.0/0
               │  /*     → frontend TG:3000│      egress only → app SG
               └──────┬──────────────┬─────┘
          ┌───────────▼───┐      ┌───▼───────────┐
          │ EC2 (AZ a)    │      │ EC2 (AZ b)    │  private subnets, ASG min 2 / max 4
          │ ┌───────────┐ │      │ ┌───────────┐ │  SG: 3000/5000 from ALB SG only
          │ │ frontend  │ │      │ │ frontend  │ │  no SSH — SSM Session Manager
          │ │ backend   │ │      │ │ backend   │ │  IMDSv2, encrypted EBS
          │ └───────────┘ │      │ └───────────┘ │
          └──────┬────────┘      └──────┬────────┘
                 └───── NAT instance ───┘──► ECR · Secrets Manager · SSM · CloudWatch
                                          └─► MongoDB Atlas (URI in Secrets Manager)
```

| Concern           | Implementation                                                                                                                                                                  |
| ----------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| High availability | 2 AZs, ALB across both, ASG keeps ≥ 2 healthy instances (ELB health checks)                                                                                                     |
| Scalability       | Target tracking on CPU (50 %) **and** ALB requests per target (600/min); k6 load test                                                                                           |
| Database          | One shared MongoDB (Atlas free tier works) — every instance is stateless                                                                                                        |
| Releases          | Immutable image tags (git SHA + SemVer) in ECR; `/poll-app/image-tag/{frontend,backend}` in SSM is the source of truth, so each service is versioned and deployed independently |
| Deployment        | Rolling, one instance at a time: drain from ALB → SSM Run Command → re-register → wait healthy                                                                                  |
| Cost guard        | AWS Budget (`00-budget.sh`) e-mails at 50/80/100 % actual and 100 % forecast spend                                                                                              |

### Network design and rationale

| Subnet                | CIDR                             | AZ    | Route             | Holds                          |
| --------------------- | -------------------------------- | ----- | ----------------- | ------------------------------ |
| VPC                   | `10.20.0.0/16`                   | —     | —                 | 65 536 addresses, room to grow |
| public-a / public-b   | `10.20.0.0/24`, `10.20.1.0/24`   | a / b | `0.0.0.0/0 → IGW` | ALB nodes, NAT instance        |
| private-a / private-b | `10.20.10.0/24`, `10.20.11.0/24` | a / b | `0.0.0.0/0 → NAT` | EC2 app instances (ASG)        |

- **Why these CIDRs.** `10.20.0.0/16` avoids the common `10.0.0.0/16` default and Docker's
  `172.17–31.x` ranges, so it won't clash with a peered VPC, a VPN or the local Compose network.
  `/24` per subnet (251 usable IPs) is far more than an ASG of max 4 needs while keeping the
  address plan readable: public subnets are `10.20.0–9.x`, private ones `10.20.10–19.x`.
- **Why public vs private.** Only the ALB (and the NAT instance) need to be reachable from or
  route directly to the internet. The instances have **no public IP** and live in private
  subnets, so the only way in is ALB → app security group. Admin access is SSM Session Manager,
  not SSH, so there is no bastion and no port 22 anywhere.
- **Why two AZs.** The ALB requires subnets in ≥ 2 AZs, and the ASG spreads instances across
  both, so losing an AZ (or one instance) leaves the app serving.
- **Why a NAT instance, and only one.** Instances need outbound HTTPS to ECR, Secrets Manager,
  SSM, CloudWatch and MongoDB Atlas. A `t4g.micro` NAT instance costs about US$0.26/day, against
  about US$1.42/day plus data for a managed NAT Gateway, which would be the biggest single cost
  of the stack. Its security group (`poll-app-nat-sg`) only forwards TCP 443 and 27017 from the
  VPC, with no SSH and no other inbound. Trade-offs:
  - It is a single point of failure for **outbound** traffic only. The ALB still reaches the
    app if it fails; what breaks is pulling images, reading secrets and reaching Atlas, and
    new instances can't bootstrap.
  - EC2 automatic recovery restarts it on a host failure. Re-running `01-network.sh` replaces
    it if it's terminated, and the Elastic IP (and so the Atlas allow-list) stays the same.
  - `NAT_MODE=gateway` switches to a managed NAT Gateway, and `NAT_PER_AZ=true` adds a second
    NAT for full AZ independence.

  S3 traffic (release bundles) goes through a free **S3 gateway endpoint** instead of the NAT.

- **Why no interface endpoints.** Endpoints for ECR/SSM/Secrets Manager/Logs would cost about
  US$0.30/day each per AZ, far more than the NAT instance.

**Security group rules** (stateful; nothing else is allowed):

| SG                | Direction | Port       | Peer              | Purpose                                     |
| ----------------- | --------- | ---------- | ----------------- | ------------------------------------------- |
| `poll-app-alb-sg` | in        | 80, 443    | `0.0.0.0/0`       | public HTTP/HTTPS                           |
| `poll-app-alb-sg` | out       | 3000, 5000 | `poll-app-app-sg` | forward to frontend / backend               |
| `poll-app-app-sg` | in        | 3000, 5000 | `poll-app-alb-sg` | only the ALB reaches the app                |
| `poll-app-app-sg` | out       | 443        | `0.0.0.0/0`       | ECR, SSM, Secrets Manager, CloudWatch, S3   |
| `poll-app-app-sg` | out       | 27017      | `0.0.0.0/0`       | MongoDB Atlas                               |
| `poll-app-nat-sg` | in        | 443, 27017 | `10.20.0.0/16`    | traffic to forward from the private subnets |
| `poll-app-nat-sg` | out       | 443, 27017 | `0.0.0.0/0`       | forwarded to the internet / Atlas           |

**Service discovery.**

- _On an instance_, the frontend and backend containers share the Compose bridge network
  `poll-net`; Docker's embedded DNS resolves the service name, so the frontend proxies `/api` to
  `http://backend:5000`. MongoDB is reached through the URI from Secrets Manager.
- _Across instances_, the ALB is the discovery layer: the ASG registers each new instance in
  both target groups, the listener sends `/api` and `/api/*` to the backend target group (`:5000`)
  and everything else to the frontend (`:3000`), and health checks (`GET /health`) take a bad
  target out of rotation. Clients only ever know the ALB DNS name.

---

## 2. Repository layout

```
.
├── backend/                 Express API (Dockerfile, .dockerignore, Jest tests)
├── frontend/                Static site + Express (Dockerfile, .dockerignore, Jest tests)
├── docker-compose.yml       Local stack: frontend + backend + mongo on a private bridge network
├── docker-compose.prod.yml  EC2 stack: ECR images, env from SSM/Secrets Manager, awslogs
├── scripts/
│   ├── smoke-test.sh        Post-deploy checks (health w/ backoff, create poll, vote, verify count)
│   ├── deploy.sh            Runs ON an EC2 instance: pull tag from ECR, compose up, verify health
│   ├── rolling-deploy.sh    Runs in CD: one-instance-at-a-time rollout over the ASG via SSM
│   ├── health-check.sh      Operator troubleshooting (containers, endpoints, disk, memory)
│   └── load-test.js         k6 load test that triggers scale-out / scale-in
├── infra/
│   ├── config.env           All tunables (region, CIDRs, instance type, ASG sizes, e-mail …)
│   ├── lib.sh               Shared helpers (state file, template rendering, logging)
│   ├── 00-budget.sh … 07-compute.sh    AWS CLI build scripts (idempotent)
│   ├── 99-teardown.sh       Deletes everything
│   ├── deploy-all.sh        Runs 00–06 (and 07 with --compute)
│   ├── policies/            IAM trust + permission policy templates (JSON)
│   └── templates/           EC2 user data, CloudWatch agent config, dashboard
├── .github/
│   ├── workflows/ci.yml     Stages 2–10 (every push / PR)
│   ├── workflows/cd.yml     Stages 11–12 (after CI passes on main)
│   ├── workflows/rollback.yml  Manual rollback to any tag (all / frontend / backend)
│   └── dependabot.yml       npm, Docker, Compose and Actions updates
├── docs/
│   ├── demo-runbook.md      Step-by-step live demo: failures, alarms, scaling, rollback, security gate
│   └── post-incident-note.md  Template for the post-incident note
├── SECURITY.md              Vulnerability reporting + scanner-exception register
├── .hadolint.yaml  .trivyignore  .snyk  sonar-project.properties  .prettierrc
```

---

## 3. Branching strategy

**Trunk-based with short-lived feature branches** (GitHub Flow):

- `main` is always deployable and is **protected**: no direct pushes, no force-pushes.
- Every change starts on a branch named `feature/<topic>`, `fix/<topic>` or `chore/<topic>`
  from the latest `main`.
- Open a **Pull Request** into `main` early. CI (Stages 2–10) runs on every push to the branch
  and on the PR. **At least one approving review** and **all required checks green** are needed
  to merge; stale approvals are dismissed when new commits are pushed.
- Use **squash merge** with a [Conventional Commit](https://www.conventionalcommits.org) title —
  the CD pipeline derives the next version from it: `feat:` → minor, `feat!:` / `BREAKING CHANGE`
  → major, anything else → patch.
- Merging to `main` triggers CD (Stages 11–12). Delete the branch after merging.

```bash
git switch main && git pull
git switch -c feature/poll-expiry-banner
# …commit…
git push -u origin feature/poll-expiry-banner   # then open a PR on GitHub
```

---

## 4. Run locally

### With Docker (recommended)

```bash
docker compose up --build
```

Open <http://localhost:3000>. The frontend proxies `/api/*` to the backend over the private
`poll-net` bridge network (exactly like the ALB does in AWS); MongoDB and the API are not
exposed on the host. Stop with `Ctrl+C`; `docker compose down -v` also deletes the DB volume.

### Without Docker

Requires Node.js ≥ 22 and a MongoDB on `localhost:27017`.

```bash
npm ci && npm ci --prefix backend && npm ci --prefix frontend
cp backend/.env.example backend/.env
cp frontend/.env.example frontend/.env
npm start
```

> macOS: port 5000 is used by **AirPlay Receiver**. Either disable it (System Settings →
> General → AirDrop & Handoff) or set `PORT=5050` in `backend/.env` and
> `BACKEND_URL=http://localhost:5050` in `frontend/.env`.

### Quality checks (same as CI)

```bash
npm run lint            # ESLint, backend + frontend
npm run format:check    # Prettier
npm test                # Jest with coverage, backend + frontend
shellcheck -x scripts/*.sh infra/*.sh infra/lib.sh
```

---

## 5. CI/CD pipeline

| #   | Stage               | Job (status check name)                                       | Tool                                          | Fails on                       |
| --- | ------------------- | ------------------------------------------------------------- | --------------------------------------------- | ------------------------------ |
| 1   | Feature branch + PR | —                                                             | GitHub branch protection                      | unreviewed / red PR            |
| 2   | Secret scan         | `Stage 2: secret-scan (Gitleaks)`                             | Gitleaks, **full history** (`fetch-depth: 0`) | any leak                       |
| 3   | Lint                | `Stage 3: lint (ESLint + ShellCheck)`                         | ESLint, ShellCheck                            | any error/warning              |
| 4   | Format              | `Stage 4: format-check (Prettier)`                            | `prettier --check .`                          | unformatted file               |
| 5   | Dockerfile lint     | `Stage 5: dockerfile-lint (Hadolint frontend/backend)`        | Hadolint                                      | warning or worse               |
| 6   | Unit tests          | `Stage 6: unit-tests (Jest + coverage)`                       | Jest + LCOV                                   | failing test                   |
| 7   | Static analysis     | `Stage 7: static-analysis (SonarCloud Quality Gate)`          | SonarCloud                                    | Quality Gate not passed        |
| 8   | Dependencies        | `Stage 8: dependency-scan (Snyk)`                             | Snyk (+ Dependabot PRs)                       | high / critical                |
| 9   | Build               | `Stage 9: build-image (frontend/backend)`                     | Buildx, multi-stage                           | build error (runs after 2–8)   |
| 10  | Image scan          | `Stage 10: image-scan (Trivy frontend/backend)`               | Trivy                                         | HIGH / CRITICAL                |
| 11  | Push                | `Stage 11: push-image (ECR, SHA + SemVer tags)`               | ECR (immutable tags)                          | —                              |
| 12  | Deploy              | `Stage 12: rolling-deploy (ASG + smoke test + auto-rollback)` | SSM Run Command, `smoke-test.sh`              | smoke test → **auto-rollback** |

**Strictly sequential.** Each job `needs` the previous one (2 → 3 → … → 10), so a failure stops
the pipeline at that stage and every later stage shows as skipped. The final `ci-passed` job
summarises the run.

**Build once, promote the scanned artefact.** Stage 9 saves each image as an archive; Stage 10
scans that archive; Stage 11 (in `cd.yml`, triggered by the successful CI run on `main`)
downloads the _same_ archive and pushes it. Nothing is rebuilt between scan and deploy.

**Versioning.** Each release is pushed as `poll-<svc>:<git-sha>` **and** `poll-<svc>:vX.Y.Z`
(plus a matching git tag). ECR tag immutability guarantees a tag always means the same bits.

**Supply chain.** All third-party actions are pinned to commit SHAs; Dependabot keeps them,
npm packages, Docker base images and Compose images up to date.

---

## 6. GitHub setup

### 6.1 Third-party services

| Service        | What to do                                                                                                                                                                 |
| -------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **SonarCloud** | Import the repo at <https://sonarcloud.io>, choose _GitHub Actions_ analysis, **disable Automatic Analysis**, note the organisation key and project key, generate a token. |
| **Snyk**       | Sign in at <https://app.snyk.io> with GitHub → _Account settings_ → copy the API token.                                                                                    |

### 6.2 Secrets and variables (Settings → Secrets and variables → Actions)

| Kind     | Name                  | Value / source                                                                                 |
| -------- | --------------------- | ---------------------------------------------------------------------------------------------- |
| Secret   | `SONAR_TOKEN`         | SonarCloud token                                                                               |
| Secret   | `SNYK_TOKEN`          | Snyk API token                                                                                 |
| Secret   | `AWS_CICD_ROLE_ARN`   | printed by `infra/03-iam.sh`                                                                   |
| Secret   | `AWS_DEPLOY_ROLE_ARN` | printed by `infra/03-iam.sh`                                                                   |
| Variable | `SONAR_ORGANIZATION`  | SonarCloud organisation key                                                                    |
| Variable | `SONAR_PROJECT_KEY`   | SonarCloud project key                                                                         |
| Variable | `ARTIFACT_BUCKET`     | printed by `infra/04-registry-secrets.sh`                                                      |
| Variable | `ALB_URL`             | printed by `infra/05-alb.sh` (e.g. `http://poll-app-alb-123.ap-southeast-2.elb.amazonaws.com`) |
| Variable | `ASG_NAME`            | optional, default `poll-app-asg`                                                               |

No AWS access keys are stored anywhere — the workflows exchange GitHub's OIDC token for
1-hour STS credentials.

### 6.3 Environment

Settings → Environments → **New environment** `production`. Optionally add required reviewers
(manual approval before Stage 12) and restrict it to the `main` branch. The deploy role's trust
policy only accepts tokens from jobs running in this environment.

### 6.4 Branch protection for `main`

Settings → Branches → _Add rule_ (or _Rulesets_) for `main`: require a PR with 1 approval,
dismiss stale approvals, require status checks (strict), block force-pushes. Or with the
GitHub CLI (run once after the first CI run so the check names exist):

```bash
gh api -X PUT repos/AbubakarMajid/devops-project/branches/main/protection --input - <<'EOF'
{
  "required_status_checks": {
    "strict": true,
    "checks": [
      { "context": "Stage 2: secret-scan (Gitleaks)" },
      { "context": "Stage 3: lint (ESLint + ShellCheck)" },
      { "context": "Stage 4: format-check (Prettier)" },
      { "context": "Stage 5: dockerfile-lint (Hadolint frontend)" },
      { "context": "Stage 5: dockerfile-lint (Hadolint backend)" },
      { "context": "Stage 6: unit-tests (Jest + coverage)" },
      { "context": "Stage 7: static-analysis (SonarCloud Quality Gate)" },
      { "context": "Stage 8: dependency-scan (Snyk)" },
      { "context": "Stage 9: build-image (frontend)" },
      { "context": "Stage 9: build-image (backend)" },
      { "context": "Stage 10: image-scan (Trivy frontend)" },
      { "context": "Stage 10: image-scan (Trivy backend)" },
      { "context": "CI passed" }
    ]
  },
  "enforce_admins": true,
  "required_pull_request_reviews": { "required_approving_review_count": 1, "dismiss_stale_reviews": true },
  "restrictions": null,
  "allow_force_pushes": false,
  "allow_deletions": false
}
EOF
```

Also enable **Dependabot alerts / security updates** and **Private vulnerability reporting**
under Settings → Code security.

---

## 7. AWS build (step by step)

### 7.0 Prerequisites

- AWS CLI v2 with **administrator** credentials for the one-off build
  (`aws configure sso` / `aws login`); region `ap-southeast-2`.
- A MongoDB connection string. Free option: MongoDB Atlas M0 cluster → _Network Access_
  → add the NAT Elastic IP (printed at the end of step 1; or `0.0.0.0/0` for a demo) →
  create a DB user → copy the `mongodb+srv://…` URI.
- `ALERT_EMAIL` (required by `00-budget.sh` for budget alerts, also used for alarms);
  `BUDGET_LIMIT_USD` (default 20). Optional: `CERTIFICATE_ARN` (ACM, same region) for HTTPS.

All settings live in [`infra/config.env`](infra/config.env) and can be overridden per run.
Every script is **idempotent**: IDs are recorded in `infra/.state/` (git-ignored) and finished
steps are skipped on re-run.

### 7.1 One-shot

```bash
export ALERT_EMAIL=you@example.com          # optional
infra/deploy-all.sh                         # steps 0–6: budget first (prompts for the Mongo URI once)
# → configure GitHub (section 6), merge a PR to main: CI passes, CD Stage 11 pushes images,
#   Stage 12 notes the ASG doesn't exist yet.
infra/07-compute.sh                         # launches the ASG on the latest release
```

### 7.2 What each step creates

| Script                   | Resources                                                                                                                                                                                                                                                                                                                                                                                                                                                                     |
| ------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `00-budget.sh`           | **AWS Budget** `poll-app-monthly-cost` (`BUDGET_LIMIT_USD`, default 20 USD/month) with e-mail alerts on actual spend > 50 / 80 / 100 % and forecast > 100 %. Run first, before anything billable.                                                                                                                                                                                                                                                                             |
| `01-network.sh`          | VPC `10.20.0.0/16` (DNS on); **2 public** subnets + **2 private** subnets in 2 AZs; Internet Gateway; public route table (`0.0.0.0/0 → IGW`); Elastic IP + **NAT instance** (`t4g.micro`, AL2023 arm64, IMDSv2, encrypted disk, source/dest check off, `poll-app-nat-sg`); one private route table per AZ (`0.0.0.0/0 → NAT`); free S3 gateway endpoint. `NAT_MODE=gateway` uses a managed NAT Gateway instead; `NAT_PER_AZ=true` adds a second NAT for full AZ independence. |
| `02-security-groups.sh`  | `poll-app-alb-sg` (80/443 in from anywhere; out only to app SG on 3000/5000). `poll-app-app-sg` (3000/5000 **only from the ALB SG**; **no port 22**; out 443 + 27017).                                                                                                                                                                                                                                                                                                        |
| `03-iam.sh`              | GitHub OIDC provider; **CI/CD role** (main branch only → ECR push, S3 bundle upload, prev-tag param); **deploy role** (`production` environment only → SSM SendCommand to `Project=poll-app` instances, drain/register targets, suspend/resume ASG processes); **EC2 role + instance profile** (ECR pull, read the one secret and `/poll-app/*` params, logs, CloudWatch agent, `AmazonSSMManagedInstanceCore`). Policies: [`infra/policies/`](infra/policies).               |
| `04-registry-secrets.sh` | ECR `poll-frontend`, `poll-backend` (**immutable tags**, scan on push, lifecycle); private, encrypted, TLS-only S3 bucket for release bundles; **Secrets Manager** `poll-app/mongodb-uri` (hidden prompt or `MONGODB_URI` env); SSM parameters `/poll-app/{ecr-registry,artifact-bucket,bundle-tag,config/POLL_TTL_DAYS,cloudwatch-agent-config}` and per service `/poll-app/image-tag/{frontend,backend}`, `/poll-app/prev-image-tag/{frontend,backend}`.                    |
| `05-alb.sh`              | Target groups (`:3000` and `:5000`, health check `GET /health`, 30 s deregistration delay); internet-facing **ALB** in the public subnets; listener `:80` → frontend, rule `/api/*` → backend (HTTPS + redirect if `CERTIFICATE_ARN` set).                                                                                                                                                                                                                                    |
| `06-observability.sh`    | Log groups `/poll-app/{frontend,backend,deployments}` (14-day retention); SNS topic `poll-app-alerts` (+ e-mail); **6 alarms**; **dashboard** `poll-app-dashboard`.                                                                                                                                                                                                                                                                                                           |
| `07-compute.sh`          | **Launch Template** (AL2023, `t3.micro`, IMDSv2 required, encrypted 10 GB gp3, basic monitoring, no key pair, user data); **ASG** in private subnets (min 2 / desired 2 / max 4, ELB health checks, both target groups); target-tracking policies (CPU 50 %, 600 req/target/min). Waits for healthy targets and prints the URL.                                                                                                                                               |

### 7.3 Key raw AWS CLI commands (excerpt)

The scripts wrap commands like these (IDs come from earlier steps):

```bash
aws ec2 create-vpc --cidr-block 10.20.0.0/16
aws ec2 create-subnet --vpc-id $VPC --cidr-block 10.20.10.0/24 --availability-zone ap-southeast-2a
aws ec2 create-nat-gateway --subnet-id $PUBLIC_SUBNET_A --allocation-id $EIP
aws ec2 create-route --route-table-id $PRIVATE_RT_A --destination-cidr-block 0.0.0.0/0 --nat-gateway-id $NAT
aws ec2 authorize-security-group-ingress --group-id $APP_SG \
  --ip-permissions 'IpProtocol=tcp,FromPort=5000,ToPort=5000,UserIdGroupPairs=[{GroupId='$ALB_SG'}]'
aws ecr create-repository --repository-name poll-backend --image-tag-mutability IMMUTABLE \
  --image-scanning-configuration scanOnPush=true
aws elbv2 create-target-group --name poll-app-backend-tg --protocol HTTP --port 5000 \
  --vpc-id $VPC --health-check-path /health
aws elbv2 create-rule --listener-arn $LISTENER --priority 10 \
  --conditions Field=path-pattern,Values='/api/*' --actions Type=forward,TargetGroupArn=$BACKEND_TG
aws autoscaling create-auto-scaling-group --auto-scaling-group-name poll-app-asg \
  --launch-template LaunchTemplateName=poll-app-lt,Version='$Default' \
  --min-size 2 --desired-capacity 2 --max-size 4 \
  --vpc-zone-identifier "$PRIVATE_SUBNET_A,$PRIVATE_SUBNET_B" \
  --target-group-arns $FRONTEND_TG $BACKEND_TG --health-check-type ELB
aws autoscaling put-scaling-policy --auto-scaling-group-name poll-app-asg \
  --policy-name poll-app-cpu-target-tracking --policy-type TargetTrackingScaling \
  --target-tracking-configuration '{"PredefinedMetricSpecification":{"PredefinedMetricType":"ASGAverageCPUUtilization"},"TargetValue":50}'
```

### 7.4 Verify

```bash
source infra/.state/poll-app-ap-southeast-2.env
scripts/smoke-test.sh "$ALB_URL"
aws elbv2 describe-target-health --target-group-arn "$TG_BACKEND_ARN" \
  --query 'TargetHealthDescriptions[].[Target.Id,TargetHealth.State]' --output table
```

---

## 8. Deployments, smoke tests and rollback

**Each service is versioned and deployed independently.** SSM holds one live tag per service
(`/poll-app/image-tag/frontend`, `/poll-app/image-tag/backend`) and one previous tag per service
for rollback. On an instance, `docker compose up` only recreates the container whose image tag
changed; the other container keeps running untouched.

**Automatic (merge to `main`).**

1. CD Stage 11 pushes `:<sha>` and `:vX.Y.Z` for both images and uploads `deploy.sh`,
   `health-check.sh` + `docker-compose.prod.yml` to `s3://<bucket>/releases/<sha>/`.
2. **Plan per service:** for each of `frontend` and `backend`, CD compares the live tag with
   `git diff <live>..<sha>` over that service's directory (plus `docker-compose.prod.yml` and
   `scripts/deploy.sh`). Only changed services are deployed; their live tag is saved in
   `/poll-app/prev-image-tag/<svc>`. A frontend-only commit never restarts the backend.
3. Stage 12 runs e.g. `scripts/rolling-deploy.sh frontend=<sha>`: sets
   `/poll-app/image-tag/frontend` and `/poll-app/bundle-tag`, suspends ASG health replacement,
   then for each instance — deregister from the **affected** target group(s) (30 s drain) →
   **SSM Run Command** runs `deploy.sh --from-ssm` → re-register → wait for ALB `healthy`. The
   other instance serves traffic throughout. Processes are always resumed (trap).
4. `scripts/smoke-test.sh $ALB_URL`: `/health` + `/api/health` with exponential backoff, home
   page, create poll, vote, **verify the count went up by 1**, delete the test poll.
5. **If the rollout or smoke test fails**, the job rolls back only the services it deployed to
   their `prev-image-tag/<svc>` with the same rolling procedure, re-runs the smoke test, and the
   run is marked failed.

New instances (scale-out, replacements) read `/poll-app/image-tag/{frontend,backend}` in their
user data, so they always start on the live release of each service.

**Manual rollback.** Actions → **Rollback** → _Run workflow_ → `image_tag` = a commit SHA or a
version like `v1.4.2`, `service` = `all`, `frontend` or `backend`. The tag is resolved to its
immutable SHA tag in each selected ECR repository, then deployed with the same rolling procedure
and smoke-tested. It shares the `deploy-production` concurrency group with CD, so the two never
overlap.

**Run a deployment step by hand** (with deploy-role or admin credentials):

```bash
ARTIFACT_BUCKET=<bucket> scripts/rolling-deploy.sh backend=<git-sha>
ARTIFACT_BUCKET=<bucket> scripts/rolling-deploy.sh frontend=<sha1> backend=<sha2>
ARTIFACT_BUCKET=<bucket> scripts/rolling-deploy.sh all=<git-sha>
```

---

## 9. Scaling and load testing

The ASG has two target-tracking policies (scale **out** if either is above target, **in** only
when both are below): average CPU 50 % and 600 ALB requests per target per minute.

Install k6 (`brew install k6`, or see <https://grafana.com/docs/k6/latest/set-up/install-k6/>) and run:

```bash
k6 run -e BASE_URL="$ALB_URL" scripts/load-test.js                     # 100 VUs, ~16 min
k6 run -e BASE_URL="$ALB_URL" -e PEAK_VUS=200 -e HOLD=15m scripts/load-test.js
```

What to observe on the dashboard: request rate and `RequestCountPerTarget` exceed the target →
within ~3–5 min **desired capacity rises to 3–4** and new targets turn healthy → per-target load
drops. After the ramp-down, about 15 min of low traffic → **capacity returns to 2**.

```bash
aws autoscaling describe-scaling-activities --auto-scaling-group-name poll-app-asg \
  --max-items 10 --query 'Activities[].[StartTime,Description]' --output table
```

---

## 10. Observability

| What                           | Where                                                                                                                                             |
| ------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------- |
| Container logs                 | CloudWatch Logs `/poll-app/frontend`, `/poll-app/backend` (stream `<instance-id>/<service>`, via the Docker `awslogs` driver)                     |
| Deploy & bootstrap logs        | `/poll-app/deployments` (SSM Run Command output + user-data log)                                                                                  |
| Host metrics                   | CloudWatch agent → `CWAgent` namespace: `mem_used_percent`, `disk_used_percent` per ASG                                                           |
| Dashboard                      | `poll-app-dashboard`: request rate, 4xx/5xx, latency p50/p95/p99, CPU, memory/disk, capacity & healthy hosts, alarm status, recent backend errors |
| Alarms → SNS `poll-app-alerts` | 5xx error rate > 5 % · unhealthy targets (frontend, backend) · no healthy backend · p95 latency > 1 s · ASG CPU > 80 %                            |

Try an alarm: open a shell on one instance with Session Manager and stop its backend container
(`sudo docker stop poll-app-backend-1`). Within ~2 min the backend target is unhealthy, the
`poll-app-unhealthy-targets-backend` alarm e-mails you, the ALB keeps serving from the other
instance, and the ASG replaces the bad one. Full walkthrough, with failure, diagnosis, load,
rollback and security-gate demos: [docs/demo-runbook.md](docs/demo-runbook.md).

---

## 11. Security

See [SECURITY.md](SECURITY.md) for vulnerability reporting, the full control list and the
**scanner-exception register** (every suppressed finding needs a justification, owner and
expiry). Highlights: Gitleaks on full history; Snyk/Trivy gates at high/critical; non-root,
read-only containers with all capabilities dropped; OIDC-only cloud access with three separate
least-privilege roles; DB URI only in Secrets Manager; private subnets, ALB-only ingress,
SSH closed, IMDSv2.

---

## 12. Operations and troubleshooting

**Shell on an instance (no SSH, no bastion):**

```bash
aws ssm start-session --target <instance-id>        # needs the Session Manager plugin
sudo /opt/poll-app/health-check.sh                  # containers, health endpoints, disk, memory
sudo docker compose -p poll-app -f /opt/poll-app/docker-compose.prod.yml logs --tail 100
```

Locally: `scripts/health-check.sh --backend-url http://127.0.0.1:3000` (the API is reached
through the frontend proxy).

| Symptom                                      | Check                                                                                                               |
| -------------------------------------------- | ------------------------------------------------------------------------------------------------------------------- |
| Targets `unhealthy` after boot               | `/poll-app/deployments` log group (bootstrap stream); Atlas network access allows the NAT EIP?                      |
| Backend `503 db: disconnected`               | Secret value (`aws secretsmanager get-secret-value --secret-id poll-app/mongodb-uri` as admin), Atlas IP allow-list |
| Stage 12 `AccessDenied` on `ssm:SendCommand` | Instances must carry tag `Project=poll-app` (set by the launch template / ASG)                                      |
| Stage 11 `tag already exists`                | Expected on re-runs: existing immutable tags are skipped                                                            |
| Stage 12 says "Nothing to deploy"            | No file of either service changed since the live tags; use the Rollback workflow to force a redeploy                |
| CD didn't start                              | It only runs when the **CI** run for a push to `main` succeeded                                                     |
| ASG processes left suspended (cancelled job) | `aws autoscaling resume-processes --auto-scaling-group-name poll-app-asg`                                           |

---

## 13. Cost

Every component is required by the brief, so each one uses the smallest variant that works.
Approximate on-demand prices for ap-southeast-2 while the stack runs (check the AWS pricing
pages for current figures):

| Resource                                         | Choice                            | ≈ US$/day              |
| ------------------------------------------------ | --------------------------------- | ---------------------- |
| 2 app instances (ASG minimum required)           | `t3.micro` (1 GiB RAM)            | 0.63                   |
| Application Load Balancer (required)             | 1 ALB, HTTP only                  | 0.65                   |
| NAT for the private subnets                      | `t4g.micro` NAT instance          | 0.26                   |
| Public IPv4 addresses (2 for the ALB, 1 for NAT) | US$0.005/hour each                | 0.36                   |
| EBS volumes                                      | 2 × 10 GB + 8 GB gp3              | 0.09                   |
| CloudWatch, Secrets Manager, ECR, S3, SNS        | basic EC2 monitoring, 14-day logs | ~0.05                  |
| **Total**                                        |                                   | **≈ 2.0 (≈ 61/month)** |

The bigger variants are opt-in: `INSTANCE_TYPE=t3.small`, `NAT_MODE=gateway` (+ US$1.3/day),
`DETAILED_MONITORING=true` (1-minute EC2 metrics, + US$0.14/day). The **AWS Budget** from
`00-budget.sh` e-mails you before spend runs away. Scale-out during the load test adds
US$0.32/day per extra `t3.micro` while it runs.

---

## 14. Teardown

```bash
infra/99-teardown.sh                    # asks for confirmation
# ASSUME_YES=true infra/99-teardown.sh  # non-interactive
# KEEP_DATA=true …                      # keep ECR images, S3 bundles and the secret
# KEEP_OIDC_PROVIDER=true …             # keep the account-wide GitHub OIDC provider
# KEEP_BUDGET=true …                    # keep the AWS Budget alert
```

Deletes, in order: ASG (terminates instances) and launch template → ALB, listeners and target
groups → alarms, dashboard, SNS topic, log groups → VPC endpoint, NAT instance / Gateway(s), Elastic IPs,
Internet Gateway, subnets, route tables, security groups, VPC → ECR repositories, S3 bucket,
secret (no recovery window) → SSM parameters → IAM roles, instance profile, OIDC provider → AWS Budget.
It finds resources by name and `Project=poll-app` tag, so it works even without `infra/.state`.

**Don't tear down before grading is complete** (the brief requires the deployment to stay up).
Afterwards: remove the GitHub secrets/variables, and the Atlas cluster if you created one for this.
Double-check in the console that **EC2 → Instances**, **VPC → NAT gateways**, **Elastic IPs** and
**EC2 → Load balancers** are empty.
