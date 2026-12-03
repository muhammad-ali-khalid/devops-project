'use strict';

require('dotenv/config');

const express = require('express');
const http = require('http');
const https = require('https');
const path = require('path');

const app = express();

app.set('trust proxy', 1);
app.disable('x-powered-by');

// Optional same-origin API proxy for local development / docker compose.
// In AWS the ALB routes /api/* straight to the backend, so BACKEND_URL is unset.
//
// The proxy never forwards anything it has not explicitly allowed:
//   - the path must be an /api path made of plain URL characters, and is
//     rebuilt segment by segment (no host, scheme or "//" can reach upstream);
//   - only the request headers the API needs are forwarded;
//   - only safe response headers come back (never Location / Set-Cookie).
const API_PATH = /^\/api(?:\/[A-Za-z0-9._~-]+)*\/?$/;
const FORWARD_REQUEST_HEADERS = ['accept', 'content-type', 'content-length'];
const RETURN_RESPONSE_HEADERS = [
  'content-type',
  'content-length',
  'cache-control',
  'etag',
];
const SAFE_HEADER_VALUE = /^[\x20-\x7E]{1,256}$/;

function pickHeaders(source, allowed) {
  const picked = new Map();
  for (const name of allowed) {
    const value = source[name];
    if (typeof value === 'string' && SAFE_HEADER_VALUE.test(value)) {
      picked.set(name, value);
    }
  }
  return Object.fromEntries(picked);
}

// Returns a sanitised "/api/...?..." path, or null if the URL is not allowed.
function safeApiPath(originalUrl) {
  const parsed = new URL(originalUrl, 'http://localhost');
  if (!API_PATH.test(parsed.pathname)) {
    return null;
  }
  const segments = parsed.pathname
    .split('/')
    .filter(Boolean)
    .map((segment) => encodeURIComponent(segment));
  const query = new URLSearchParams(parsed.searchParams).toString();
  return `/${segments.join('/')}${query ? `?${query}` : ''}`;
}

const BACKEND_URL = process.env.BACKEND_URL;
if (BACKEND_URL) {
  const target = new URL(BACKEND_URL);
  const transport = target.protocol === 'https:' ? https : http;
  app.use('/api', (req, res) => {
    const upstreamPath = safeApiPath(req.originalUrl);
    if (!upstreamPath) {
      return res.status(400).json({ error: 'Invalid API path.' });
    }
    const upstream = transport.request(
      {
        protocol: target.protocol,
        hostname: target.hostname,
        port: target.port,
        path: upstreamPath,
        method: req.method,
        headers: {
          ...pickHeaders(req.headers, FORWARD_REQUEST_HEADERS),
          host: target.host,
        },
      },
      (upRes) => {
        res
          .status(upRes.statusCode)
          .set(pickHeaders(upRes.headers, RETURN_RESPONSE_HEADERS));
        upRes.pipe(res);
      },
    );
    upstream.on('error', (err) => {
      console.error('API proxy error:', err.message);
      if (!res.headersSent) {
        res.status(502).json({ error: 'Backend unavailable.' });
      }
    });
    req.pipe(upstream);
  });
}

// Serve static files from the public directory
app.use(express.static(path.join(__dirname, 'public')));

// Client-side routing: serve poll.html for any /poll/:slug URL
app.get('/poll/:slug', (req, res) => {
  res.sendFile('poll.html', { root: path.join(__dirname, 'public') });
});

// Health check endpoint (Docker HEALTHCHECK + ALB target group)
app.get('/health', (req, res) => {
  res.json({ status: 'ok' });
});

function start() {
  const PORT = process.env.PORT || 3000;
  const server = app.listen(PORT, () => {
    console.log(`Frontend server listening on port ${PORT}`);
  });

  // Graceful shutdown so in-flight requests finish during rolling deploys.
  const shutdown = (signal) => {
    console.log(`${signal} received — shutting down gracefully`);
    const forceExit = setTimeout(() => process.exit(1), 10000);
    forceExit.unref();
    server.close(() => {
      clearTimeout(forceExit);
      process.exit(0);
    });
  };
  process.on('SIGTERM', () => shutdown('SIGTERM'));
  process.on('SIGINT', () => shutdown('SIGINT'));

  return server;
}

// Only bind the port when run directly (not when imported by tests).
if (require.main === module) {
  start();
}

module.exports = app;
module.exports.start = start;
