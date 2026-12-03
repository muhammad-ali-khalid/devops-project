# Post-incident note — <short title>

> Blameless format: describe what the **system** did and what made the problem possible or
> hard to see. Don't assign fault to people. Copy this file to
> `docs/incidents/YYYY-MM-DD-<slug>.md` and fill it in within 48 hours.

| Field             | Value                                                        |
| ----------------- | ------------------------------------------------------------ |
| Date (UTC)        | YYYY-MM-DD                                                   |
| Severity          | SEV1 (full outage) / SEV2 (degraded) / SEV3 (no user impact) |
| Status            | Resolved / Monitoring                                        |
| Duration          | HH:MM detection → HH:MM resolution (total N min)             |
| Services affected | frontend / backend / both                                    |
| Release(s) live   | frontend `<sha / vX.Y.Z>`, backend `<sha / vX.Y.Z>`          |
| Author            | <name>                                                       |

## Summary

Two or three sentences covering what happened, what users saw, and how it was fixed.

## Impact

- **User-visible effect:** for example, voting returned HTTP 502 for N % of requests.
- **Scope:** requests or users affected, and the error rate peak (from the dashboard).
- **Data loss:** yes/no. If yes, what was lost and whether it was recovered.

## Timeline (UTC)

| Time  | Event                                                                         |
| ----- | ----------------------------------------------------------------------------- |
| HH:MM | Trigger. For example, a deploy of backend `<sha>`, or an instance terminated. |
| HH:MM | **Detected.** Alarm `<name>` went to ALARM; the SNS e-mail was received.      |
| HH:MM | Investigation started. First hypothesis: …                                    |
| HH:MM | Mitigation applied. For example, rollback to `<tag>` or a container restart.  |
| HH:MM | **Recovered.** Alarm back to OK, the smoke test passed.                       |

## Detection

- Which alarm or signal fired first, and how long after the trigger?
- Did anything users would have noticed go undetected? Which alarm should have caught it?

## Diagnosis

The evidence that led to the root cause. Paste the key lines.

- Dashboard widgets (5xx rate, healthy hosts, latency): screenshot.
- Target health reason, from `aws elbv2 describe-target-health …`.
- Logs Insights query and result from `/poll-app/backend`, `/poll-app/frontend` or
  `/poll-app/deployments`.
- Output of `scripts/health-check.sh` on the affected instance (via SSM Session Manager).

## Root cause

The underlying technical cause, plus any contributing factors (missing test, config drift,
capacity, a dependency outage). Use "5 whys" if it helps.

## Resolution and recovery

What fixed it: the exact commands, workflow run links and tags. Say whether auto-rollback
triggered and whether it worked.

## What went well / what was hard

- **Went well:** for example, the ALB kept serving from the healthy AZ, and the rollback took
  N min.
- **Was hard:** for example, the logs lacked a request ID, or the alarm fired late.

## Action items

| #   | Action                                                     | Type     | Owner  | Due        | Status |
| --- | ---------------------------------------------------------- | -------- | ------ | ---------- | ------ |
| 1   | e.g. add a smoke-test step covering `GET /api/polls/:slug` | prevent  | <name> | YYYY-MM-DD | open   |
| 2   | e.g. lower the unhealthy-target alarm to 1 datapoint       | detect   | <name> | YYYY-MM-DD | open   |
| 3   | e.g. document the Atlas IP allow-list step in the runbook  | mitigate | <name> | YYYY-MM-DD | open   |

## Links

- CD / Rollback workflow run:
- Alarm history:
- Related PR(s) / commit(s):
