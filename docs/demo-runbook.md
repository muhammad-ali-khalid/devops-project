# Demo runbook

A script for the live demo. Each scenario says what to run, what the audience should see, and
what evidence to capture (screenshot or CLI output) for the report. Run them in this order; the
whole demo takes about 45 minutes, most of it waiting for AWS.

## 0. Before the demo

```bash
export AWS_REGION=ap-southeast-2
export ALB_URL="$(grep ^ALB_URL infra/.state/poll-app-ap-southeast-2.env | cut -d= -f2-)"
scripts/smoke-test.sh "$ALB_URL"            # must pass before you start
aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names poll-app-asg \
  --query 'AutoScalingGroups[0].Instances[].[InstanceId,AvailabilityZone,HealthStatus]' --output table
```

Open in browser tabs:

- the app (`$ALB_URL`), with a poll created and its share link ready;
- CloudWatch → Dashboards → `poll-app-dashboard`;
- CloudWatch → Alarms (filter `poll-app`);
- EC2 → Target groups → `poll-app-frontend-tg` / `poll-app-backend-tg` → Targets;
- GitHub → Actions;
- the alert e-mail inbox (SNS subscription confirmed).

Keep a vote loop running in a terminal so the dashboard shows live traffic and you can prove
the app stays up:

```bash
while true; do
  printf '%s %s\n' "$(date +%T)" "$(curl -s -o /dev/null -w '%{http_code}' "$ALB_URL/api/health")"
  sleep 1
done
```

## 1. Instance failure: terminate an instance while the app is in use

**Goal:** show high availability and self-healing.

```bash
ID="$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names poll-app-asg \
  --query 'AutoScalingGroups[0].Instances[0].InstanceId' --output text)"
aws ec2 terminate-instances --instance-ids "$ID"
```

**Expect:**

- the vote loop keeps printing `200`, perhaps with a few non-200s during the 30 s
  deregistration;
- voting in the browser keeps working;
- the target shows `draining`, then disappears;
- within ~1 min the ASG launches a replacement in the same AZ;
- after ~3–5 min (boot + user data + `deploy.sh`) the replacement is `healthy`.

```bash
aws autoscaling describe-scaling-activities --auto-scaling-group-name poll-app-asg \
  --max-items 3 --query 'Activities[].[StartTime,StatusCode,Description]' --output table
```

**Evidence:**

- the vote loop output;
- the scaling activity table;
- the target group screenshot with 2 healthy targets again;
- the bootstrap log of the new instance (`/poll-app/deployments` log group).

## 2. Deliberate failure, alarm and diagnosis

**Goal:** break one container, get alerted, find the cause from logs, recover.

1. Open a shell on one instance. There is no SSH; use Session Manager:

   ```bash
   aws ssm start-session --target <instance-id>
   sudo docker ps --format 'table {{.Names}}\t{{.Status}}'
   sudo docker stop poll-app-backend-1          # restart policy is unless-stopped
   ```

2. **Expect within ~2 min:**
   - the backend target on that instance turns `unhealthy`;
   - alarm `poll-app-unhealthy-targets-backend` goes to **ALARM** and an e-mail arrives;
   - the app keeps working, because the ALB only routes to the healthy instance.

3. **Diagnose** like an on-call engineer would:

   ```bash
   sudo /opt/poll-app/health-check.sh          # shows backend container missing / endpoint down
   aws elbv2 describe-target-health --target-group-arn <backend-tg-arn> \
     --query 'TargetHealthDescriptions[].[Target.Id,TargetHealth.State,TargetHealth.Reason]' --output table
   ```

   For a more realistic error, use CloudWatch Logs Insights on `/poll-app/backend`:

   ```
   fields @timestamp, @logStream, @message
   | filter @message like /(?i)error|fail/
   | sort @timestamp desc | limit 50
   ```

4. **Recover:** `sudo docker start poll-app-backend-1` (or let the ASG replace the instance
   after the ELB health check grace period). The alarm returns to **OK** and the target to
   `healthy`.

**Optional: a full backend outage (fires the 5xx and no-healthy-backend alarms).** Stop the
backend on _both_ instances for about 5 minutes while the vote loop runs. Expect:

- `poll-app-no-healthy-backend` and `poll-app-high-5xx-error-rate` fire;
- the vote loop shows `502`/`503`.

Start both containers again afterwards.

**Evidence:**

- the alarm history (ALARM → OK);
- the SNS e-mail;
- the `health-check.sh` output;
- the Logs Insights query result.

Then fill in [post-incident-note.md](post-incident-note.md).

## 3. Load test and auto scaling

**Goal:** show scale-out and scale-in driven by target tracking.

```bash
k6 run -e BASE_URL="$ALB_URL" scripts/load-test.js          # ~16 min, 100 VUs
```

**Expect:**

- on the dashboard, `RequestCountPerTarget` goes above 600/min and/or CPU above 50 %;
- desired capacity rises to 3–4 within ~3–5 min and the new targets turn healthy;
- the k6 thresholds pass (failed requests < 2 %, p95 < 1.5 s);
- about 15 min after the test, capacity returns to 2.

**Evidence:**

- the k6 summary;
- a dashboard screenshot covering the capacity and request-count widgets;
- `describe-scaling-activities` showing launch, then terminate.

## 4. Rolling deploy of one service, then rollback

**Goal:** show independent per-service deploys, zero downtime, and rollback.

1. On a feature branch, change only the frontend. For example, edit the heading text in
   `frontend/src/public/index.html`. Open a PR, let CI pass, then merge.
2. In the CD run, the Stage 11 summary shows **frontend deploy, backend skip**. Stage 12 drains
   only the frontend target group, one instance at a time. The vote loop stays at `200`.
3. Roll it back: Actions → **Rollback** → `image_tag` = the previous version (e.g. `v1.2.0`),
   `service` = `frontend`.
4. Verify:

   ```bash
   aws ssm get-parameters --names /poll-app/image-tag/frontend /poll-app/image-tag/backend \
     /poll-app/prev-image-tag/frontend --query 'Parameters[].[Name,Value]' --output table
   ```

**Automatic rollback (optional):** merge a commit that breaks the smoke test. For example,
make `GET /api/polls/:slug` return 500 for every poll. Stage 12 deploys it, the smoke test
fails, the job rolls the backend back to `prev-image-tag/backend`, the second smoke test
passes, and the run ends red. Revert the commit afterwards.

**Evidence:**

- the CD run summary and the per-service plan;
- the rollback run;
- the SSM tag values before and after.

## 5. Security gate blocks a bad PR

**Goal:** show the pipeline refusing insecure changes. Use a throw-away branch and close the PR
afterwards **without merging**.

| Try one                                                                                                               | Stage that fails               |
| --------------------------------------------------------------------------------------------------------------------- | ------------------------------ |
| Add a dependency with a known high-severity CVE: `"lodash": "4.17.15"` in `backend/package.json` (then `npm install`) | Stage 8 (Snyk)                 |
| Change a Dockerfile base image to an end-of-life one, e.g. `FROM node:16-alpine`                                      | Stage 10 (Trivy HIGH/CRITICAL) |
| Remove the `USER 1000:1000` line or use `FROM node:latest`                                                            | Stage 5 (Hadolint)             |
| Add `eval(req.query.x)` to a route                                                                                    | Stage 7 (Sonar Quality Gate)   |

**Secret scanning: demo it locally, never through a PR.** A secret committed to any branch stays
in git history, and the brief deducts marks for any secret found there, even a fake one. Show
Gitleaks against a file outside the repository instead:

```bash
mkdir -p /tmp/leak-demo && printf 'aws_secret_access_key = %s\n' "$(openssl rand -base64 30)" > /tmp/leak-demo/creds.txt
gitleaks dir /tmp/leak-demo        # exits 1 and reports the finding; the same rule runs in Stage 2
```

**Expect:**

- the PR shows the failing stage as a red required check;
- the later stages are skipped;
- the merge button is blocked by branch protection.

**Evidence:** a screenshot of the blocked PR with the failing check and its log.

## 6. After the demo

- Set every alarm back to OK and restart any stopped containers.
- Run `scripts/smoke-test.sh "$ALB_URL"`.
- Do **not** run `infra/99-teardown.sh` until grading is complete.
