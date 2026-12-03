# Security Policy

## Reporting a vulnerability

Please **do not open a public issue** for security problems. Report them
privately via GitHub → **Security → Report a vulnerability** (private
vulnerability reporting) on this repository, including:

- affected component (`frontend`, `backend`, infrastructure, pipeline),
- steps to reproduce / proof of concept,
- impact assessment.

We aim to acknowledge reports within **3 working days** and to ship a fix for
high/critical issues within **14 days**.

## Supported versions

Only the release currently deployed from `main` (latest `vX.Y.Z` tag) receives
security fixes. Older images can be redeployed with the Rollback workflow but
are not patched.

## Security controls in this repository

| Area                | Control                                                                                                            |
| ------------------- | ------------------------------------------------------------------------------------------------------------------ |
| Secrets in Git      | Gitleaks scans the **full history** on every push/PR (Stage 2)                                                     |
| Code quality / SAST | ESLint (Stage 3), SonarCloud Quality Gate (Stage 7)                                                                |
| Dependencies        | Snyk fails on high/critical (Stage 8); Dependabot update PRs                                                       |
| Containers          | Hadolint (Stage 5); Trivy fails on HIGH/CRITICAL (Stage 10); non-root, read-only, `cap_drop: ALL`                  |
| Supply chain        | Actions pinned to commit SHAs; ECR tag immutability + scan-on-push; images built once and promoted                 |
| Cloud access        | GitHub OIDC → short-lived STS credentials; no static AWS keys; separate least-privilege roles                      |
| Runtime secrets     | MongoDB URI in AWS Secrets Manager, read at deploy time, never written to disk or Git                              |
| Network             | EC2 in private subnets; app ports reachable **only** from the ALB security group; SSH closed (SSM Session Manager) |
| Instances           | IMDSv2 required, encrypted EBS, minimal IAM instance profile                                                       |

## Scanner exceptions

A scanner finding may only be suppressed when it is a **false positive**, **not
reachable** in our usage, or has **no fix available** and is mitigated by
another control. Every suppression requires:

1. An entry in the relevant tool config:
   - Gitleaks → `.gitleaksignore` (finding fingerprint)
   - Hadolint → `.hadolint.yaml` (`ignored:`) or an inline `# hadolint ignore=DLxxxx`
   - Snyk → `.snyk` (`snyk ignore --id=... --expiry=... --reason=...`)
   - Trivy → `.trivyignore` (`CVE-ID exp:YYYY-MM-DD`)
   - SonarCloud → "Won't fix / False positive" in the SonarCloud UI with a comment
2. A row in the table below, added **in the same PR** and approved by a reviewer.
3. An **expiry date** (max 90 days) after which the exception is re-reviewed.

| ID / Rule | Tool | Component | Severity | Justification | Mitigation | Owner | Added | Expires |
| --------- | ---- | --------- | -------- | ------------- | ---------- | ----- | ----- | ------- |
| _none_    |      |           |          |               |            |       |       |         |

<!--
Example row:
| CVE-2024-12345 | Trivy | poll-backend (libfoo 1.2.3) | HIGH | Vulnerable function only used by the CLI, not imported by the app | Container runs read-only as non-root, no shell exposure | @alice | 2025-01-10 | 2025-04-10 |
-->

## Incident response (quick reference)

1. **Contain** — roll back with _Actions → Rollback_ (`image_tag` = last known good SHA/version).
2. **Rotate** — if a secret leaked: rotate it in Secrets Manager (`poll-app/mongodb-uri`), then
   redeploy (instances read it at deploy time). Purge it from Git history and re-run Gitleaks.
3. **Investigate** — CloudWatch Logs `/poll-app/backend`, `/poll-app/frontend`,
   `/poll-app/deployments`; CloudTrail for IAM/API activity.
4. **Document** — add a post-incident note and any new controls to this file.
