'use strict';

const request = require('supertest');
const app = require('../src/server');

describe('frontend server', () => {
  test('GET /health returns 200 ok', async () => {
    const res = await request(app).get('/health');
    expect(res.status).toBe(200);
    expect(res.body).toEqual({ status: 'ok' });
  });

  test('GET / serves the poll creation page', async () => {
    const res = await request(app).get('/');
    expect(res.status).toBe(200);
    expect(res.headers['content-type']).toMatch(/html/);
  });

  test('GET /poll/:slug serves poll.html for client-side routing', async () => {
    const res = await request(app).get('/poll/abc123');
    expect(res.status).toBe(200);
    expect(res.headers['content-type']).toMatch(/html/);
  });

  test('does not advertise the framework', async () => {
    const res = await request(app).get('/health');
    expect(res.headers).not.toHaveProperty('x-powered-by');
  });
});

describe('same-origin API proxy (BACKEND_URL)', () => {
  const http = require('http');
  let upstream;

  beforeAll((done) => {
    upstream = http
      .createServer((req, res) => {
        let body = '';
        req.on('data', (chunk) => (body += chunk));
        req.on('end', () => {
          res.writeHead(200, {
            'Content-Type': 'application/json',
            Location: 'https://evil.example/',
            'Set-Cookie': 'session=stolen',
          });
          res.end(
            JSON.stringify({
              method: req.method,
              path: req.url,
              body,
              cookie: req.headers.cookie || null,
            }),
          );
        });
      })
      .listen(0, '127.0.0.1', done);
  });

  afterAll((done) => {
    upstream.close(done);
  });

  function loadAppWithBackend(url) {
    let proxied;
    process.env.BACKEND_URL = url;
    jest.isolateModules(() => {
      proxied = require('../src/server');
    });
    delete process.env.BACKEND_URL;
    return proxied;
  }

  test('forwards /api/* requests (method, path, query, body) to the backend', async () => {
    const proxied = loadAppWithBackend(
      `http://127.0.0.1:${upstream.address().port}`,
    );
    const res = await request(proxied)
      .post('/api/polls?x=1')
      .send({ question: 'Q?' });
    expect(res.status).toBe(200);
    expect(res.body.method).toBe('POST');
    expect(res.body.path).toBe('/api/polls?x=1');
    expect(JSON.parse(res.body.body)).toEqual({ question: 'Q?' });
  });

  test('forwards only allow-listed headers in both directions', async () => {
    const proxied = loadAppWithBackend(
      `http://127.0.0.1:${upstream.address().port}`,
    );
    const res = await request(proxied)
      .get('/api/polls/abc123')
      .set('Cookie', 'secret=1');
    expect(res.status).toBe(200);
    expect(res.body.path).toBe('/api/polls/abc123');
    expect(res.body.cookie).toBeNull();
    expect(res.headers['content-type']).toMatch(/application\/json/);
    expect(res.headers.location).toBeUndefined();
    expect(res.headers['set-cookie']).toBeUndefined();
  });

  test.each(['/api//evil.example/x', '/api/polls%2F..%2Fadmin', '/api/a b'])(
    'rejects unsafe API path %s with 400',
    async (path) => {
      const proxied = loadAppWithBackend(
        `http://127.0.0.1:${upstream.address().port}`,
      );
      const res = await request(proxied).get(path);
      expect(res.status).toBe(400);
      expect(res.body).toEqual({ error: 'Invalid API path.' });
    },
  );

  test('returns 502 when the backend is unreachable', async () => {
    const errorLog = jest.spyOn(console, 'error').mockImplementation(() => {});
    const proxied = loadAppWithBackend('http://127.0.0.1:1');
    const res = await request(proxied).get('/api/health');
    expect(res.status).toBe(502);
    expect(res.body).toEqual({ error: 'Backend unavailable.' });
    errorLog.mockRestore();
  });
});

describe('start()', () => {
  test('listens on PORT and exits cleanly on SIGTERM', async () => {
    const exit = jest.spyOn(process, 'exit').mockImplementation(() => {});
    const log = jest.spyOn(console, 'log').mockImplementation(() => {});
    process.env.PORT = '0';

    const server = app.start();
    await new Promise((resolve) => server.once('listening', resolve));
    expect(server.address().port).toBeGreaterThan(0);

    process.emit('SIGTERM');
    await new Promise((resolve) => server.once('close', resolve));

    expect(exit).toHaveBeenCalledWith(0);
    delete process.env.PORT;
    exit.mockRestore();
    log.mockRestore();
  });
});
