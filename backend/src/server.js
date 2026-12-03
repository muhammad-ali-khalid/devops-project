'use strict';

require('dotenv/config');

const express = require('express');
const cors = require('cors');
const mongoose = require('mongoose');
const pollsRouter = require('./routes/polls');

const app = express();

// Running behind the AWS ALB — trust the first proxy hop for req.ip / protocol.
app.set('trust proxy', 1);
app.disable('x-powered-by');

// CORS — allow the frontend origin (port 3000) to call the API.
// Behind the ALB the frontend and API share one origin, so CORS is not needed there.
const allowedOrigin = process.env.FRONTEND_ORIGIN || 'http://localhost:3000';
app.use(cors({ origin: allowedOrigin }));

// JSON body parser
app.use(express.json({ limit: '10kb' }));

// Health check — used by Docker HEALTHCHECK, the ALB target group and smoke tests.
// Exposed on both /health (direct to container) and /api/health (through the ALB,
// where only /api/* is routed to the backend).
function healthHandler(req, res) {
  if (process.env.SIMULATE_ERROR === 'true') {
    return res
      .status(500)
      .json({ status: 'error', message: 'Simulated failure' });
  }

  const isConnected = mongoose.connection.readyState === 1;
  if (isConnected) {
    return res.status(200).json({ status: 'ok', db: 'connected' });
  }
  return res.status(503).json({ status: 'error', db: 'disconnected' });
}
app.get('/health', healthHandler);
app.get('/api/health', healthHandler);

// Routes
app.use('/api', pollsRouter);

// Central error-handling middleware (4-arg signature required by Express)
// eslint-disable-next-line no-unused-vars
app.use((err, req, res, next) => {
  console.error(err);
  res.status(500).json({ error: 'Internal server error.' });
});

function start() {
  const MONGODB_URI =
    process.env.MONGODB_URI || 'mongodb://localhost:27017/pollapp';

  mongoose.connect(MONGODB_URI).catch((err) => {
    console.error('MongoDB connection error:', err.message);
  });

  const PORT = process.env.PORT || 5000;
  const server = app.listen(PORT, () => {
    console.log(`Backend server listening on port ${PORT}`);
  });

  // Graceful shutdown: stop accepting connections, finish in-flight requests,
  // close the DB connection. Docker sends SIGTERM on `docker compose down`/redeploy.
  let shuttingDown = false;
  const shutdown = (signal) => {
    if (shuttingDown) return;
    shuttingDown = true;
    console.log(`${signal} received — shutting down gracefully`);
    const forceExit = setTimeout(() => process.exit(1), 10000);
    forceExit.unref();
    server.close(() => {
      clearTimeout(forceExit);
      mongoose.connection
        .close(false)
        .catch(() => {})
        .finally(() => process.exit(0));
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
