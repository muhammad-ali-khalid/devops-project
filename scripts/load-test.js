/**
 * k6 load test — drives the ASG target-tracking policies to scale OUT under
 * load and back IN afterwards.
 *
 * Usage:
 *   k6 run -e BASE_URL=http://<alb-dns> scripts/load-test.js
 *   k6 run -e BASE_URL=http://<alb-dns> -e PEAK_VUS=150 -e HOLD=12m scripts/load-test.js
 *
 * While it runs, watch the CloudWatch dashboard ("poll-app-dashboard"):
 *   - RequestCountPerTarget / CPU climb past the targets (600 req/target/min, 50% CPU)
 *   - ASG desired capacity goes 2 → 3/4 (scale-out takes ~3–5 min)
 *   - after the ramp-down, capacity returns to 2 (scale-in is deliberately
 *     slower, ~15 min of low load)
 *
 * Traffic mix per iteration (weighted like real users):
 *   GET /              landing page (frontend)
 *   GET /api/polls     recent polls list
 *   GET /api/polls/:s  view a poll
 *   POST vote          cast a vote
 *   POST /api/polls    create a poll (10% of iterations)
 */

import http from 'k6/http';
import { check, group, sleep } from 'k6';
import { Counter, Trend } from 'k6/metrics';

const BASE_URL = (__ENV.BASE_URL || 'http://localhost:3000').replace(/\/$/, '');
const PEAK_VUS = Number(__ENV.PEAK_VUS || 100);
const HOLD = __ENV.HOLD || '10m';
const JSON_HEADERS = { headers: { 'Content-Type': 'application/json' } };

const votesCast = new Counter('votes_cast');
const voteLatency = new Trend('vote_latency', true);

export const options = {
  scenarios: {
    scale_out_then_in: {
      executor: 'ramping-vus',
      startVUs: 0,
      stages: [
        { duration: '2m', target: Math.round(PEAK_VUS / 2) }, // warm up
        { duration: '2m', target: PEAK_VUS }, // ramp to peak
        { duration: HOLD, target: PEAK_VUS }, // sustain → triggers scale-out
        { duration: '2m', target: 0 }, // ramp down → scale-in follows
      ],
      gracefulRampDown: '30s',
    },
  },
  thresholds: {
    http_req_failed: ['rate<0.02'], // < 2% errors, even while scaling
    http_req_duration: ['p(95)<1500'], // p95 under 1.5s
    checks: ['rate>0.98'],
  },
};

// Create a handful of polls up front so every VU has something to vote on.
export function setup() {
  const health = http.get(`${BASE_URL}/api/health`);
  if (health.status !== 200) {
    throw new Error(`API not healthy at ${BASE_URL} (HTTP ${health.status})`);
  }

  const polls = [];
  for (let i = 0; i < 5; i++) {
    const res = http.post(
      `${BASE_URL}/api/polls`,
      JSON.stringify({
        question: `Load test poll ${i + 1} — favourite colour?`,
        options: ['Red', 'Green', 'Blue', 'Yellow'],
      }),
      JSON_HEADERS,
    );
    if (res.status === 201) {
      const body = res.json();
      polls.push({ slug: body.slug, token: body.creatorToken });
    }
  }
  if (polls.length === 0) {
    throw new Error('Could not create any polls for the load test');
  }
  return { polls };
}

export default function (data) {
  const poll = data.polls[Math.floor(Math.random() * data.polls.length)];

  group('browse', () => {
    const home = http.get(`${BASE_URL}/`, { tags: { name: 'GET /' } });
    check(home, { 'home 200': (r) => r.status === 200 });

    const list = http.get(`${BASE_URL}/api/polls`, {
      tags: { name: 'GET /api/polls' },
    });
    check(list, { 'list 200': (r) => r.status === 200 });

    const view = http.get(`${BASE_URL}/api/polls/${poll.slug}`, {
      tags: { name: 'GET /api/polls/:slug' },
    });
    check(view, { 'view 200': (r) => r.status === 200 });
  });

  group('vote', () => {
    const res = http.post(
      `${BASE_URL}/api/polls/${poll.slug}/vote`,
      JSON.stringify({ optionIndex: Math.floor(Math.random() * 4) }),
      { ...JSON_HEADERS, tags: { name: 'POST /api/polls/:slug/vote' } },
    );
    if (check(res, { 'vote 200': (r) => r.status === 200 })) {
      votesCast.add(1);
    }
    voteLatency.add(res.timings.duration);
  });

  if (Math.random() < 0.1) {
    group('create', () => {
      const res = http.post(
        `${BASE_URL}/api/polls`,
        JSON.stringify({
          question: `k6 poll ${__VU}-${__ITER}?`,
          options: ['Yes', 'No'],
        }),
        { ...JSON_HEADERS, tags: { name: 'POST /api/polls' } },
      );
      check(res, { 'create 201': (r) => r.status === 201 });
    });
  }

  sleep(Math.random() * 1.5 + 0.5); // 0.5–2s think time
}

// Remove the polls created in setup().
export function teardown(data) {
  for (const poll of data.polls) {
    http.del(
      `${BASE_URL}/api/polls/${poll.slug}`,
      JSON.stringify({ token: poll.token }),
      JSON_HEADERS,
    );
  }
}
