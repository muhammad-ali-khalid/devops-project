'use strict';

/**
 * Integration tests for the Express API routes.
 *
 * PollModel and mongoose are fully mocked so no real MongoDB connection is required.
 */

// ─── Mock mongoose before anything imports it ───────────────────────────────
jest.mock('mongoose', () => {
  const actual = jest.requireActual('mongoose');
  return {
    ...actual,
    connect: jest.fn().mockResolvedValue(undefined),
    connection: {
      readyState: 1, // default: connected
    },
    model: actual.model.bind(actual),
    Schema: actual.Schema,
  };
});

// ─── Mock PollModel ──────────────────────────────────────────────────────────
jest.mock('../src/models/Poll');

const mongoose = require('mongoose');
const request = require('supertest');
const app = require('../src/server');
const PollModel = require('../src/models/Poll');

// ─── Shared fixture data ─────────────────────────────────────────────────────
const MOCK_OPTION_ID_A = '665f1a2b3c4d5e6f7a8b9c01';
const MOCK_OPTION_ID_B = '665f1a2b3c4d5e6f7a8b9c02';

const CREATOR_TOKEN = 'test-creator-token';

const mockPollDoc = {
  _id: '665f1a2b3c4d5e6f7a8b9c00',
  creatorToken: CREATOR_TOKEN,
  slug: 'abc123',
  question: 'What is your fav color?',
  options: [
    { _id: MOCK_OPTION_ID_A, text: 'Red', votes: 3 },
    { _id: MOCK_OPTION_ID_B, text: 'Blue', votes: 1 },
  ],
  totalVotes: 4,
  createdAt: new Date('2024-01-01T00:00:00Z'),
  expiresAt: new Date('2024-01-08T00:00:00Z'),
};

// A poll doc that also exposes toObject() (used by GET/:slug and POST/:slug/vote)
function makePollInstance(overrides = {}) {
  const doc = { ...mockPollDoc, ...overrides };
  doc.toObject = () => ({ ...doc });
  return doc;
}

// ─── Helpers ─────────────────────────────────────────────────────────────────
function buildSortLeanChain(returnValue) {
  const lean = jest.fn().mockResolvedValue(returnValue);
  const sort = jest.fn().mockReturnValue({ lean });
  PollModel.find.mockReturnValue({ sort });
  return { sort, lean };
}

// ─────────────────────────────────────────────────────────────────────────────
// POST /api/polls — create a new poll
// ─────────────────────────────────────────────────────────────────────────────
describe('POST /api/polls', () => {
  beforeEach(() => {
    jest.resetAllMocks();
  });

  test('201 on valid payload — returns poll doc with shareablePath', async () => {
    // Arrange: mock new PollModel(...).save() to resolve with mock doc
    const pollInstance = makePollInstance();
    PollModel.mockImplementation(() => ({
      save: jest.fn().mockResolvedValue(pollInstance),
    }));

    // Act
    const res = await request(app)
      .post('/api/polls')
      .send({ question: 'What is your fav color?', options: ['Red', 'Blue'] });

    // Assert
    expect(res.status).toBe(201);
    expect(res.body).toMatchObject({
      slug: 'abc123',
      question: 'What is your fav color?',
      shareablePath: '/poll/abc123',
    });
  });

  test('422 on empty question', async () => {
    const res = await request(app)
      .post('/api/polls')
      .send({ question: '', options: ['Red', 'Blue'] });

    expect(res.status).toBe(422);
    expect(res.body).toHaveProperty('error', 'Validation failed.');
  });

  test('422 on too few options (only 1)', async () => {
    const res = await request(app)
      .post('/api/polls')
      .send({ question: 'Valid question here?', options: ['OnlyOne'] });

    expect(res.status).toBe(422);
    expect(res.body).toHaveProperty('error', 'Validation failed.');
  });
});

// ─────────────────────────────────────────────────────────────────────────────
// GET /api/polls — list polls
// ─────────────────────────────────────────────────────────────────────────────
describe('GET /api/polls', () => {
  beforeEach(() => {
    jest.resetAllMocks();
    delete process.env.SIMULATE_ERROR;
  });

  afterEach(() => {
    delete process.env.SIMULATE_ERROR;
  });

  test('200 returns an array of poll summaries', async () => {
    const summaries = [
      { slug: 'abc123', question: 'What is your fav color?', totalVotes: 4 },
      { slug: 'xyz789', question: 'Tea or coffee?', totalVotes: 10 },
    ];
    buildSortLeanChain(summaries);

    const res = await request(app).get('/api/polls');

    expect(res.status).toBe(200);
    expect(Array.isArray(res.body)).toBe(true);
    expect(res.body).toHaveLength(2);
    expect(res.body[0]).toMatchObject({ slug: 'abc123' });
  });

  test('500 when SIMULATE_ERROR=true', async () => {
    process.env.SIMULATE_ERROR = 'true';

    const res = await request(app).get('/api/polls');

    expect(res.status).toBe(500);
    expect(res.body).toMatchObject({ status: 'error' });
  });
});

// ─────────────────────────────────────────────────────────────────────────────
// GET /api/polls/:slug — view a single poll
// ─────────────────────────────────────────────────────────────────────────────
describe('GET /api/polls/:slug', () => {
  beforeEach(() => {
    jest.resetAllMocks();
  });

  test('200 with enriched poll (percentage fields) for the creator', async () => {
    PollModel.findOne = jest.fn().mockResolvedValue(makePollInstance());

    const res = await request(app).get(
      `/api/polls/abc123?token=${CREATOR_TOKEN}`,
    );

    expect(res.status).toBe(200);
    expect(res.body).toHaveProperty('slug', 'abc123');
    // Each option should have a percentage field added by calculatePollResults
    expect(res.body.options[0]).toHaveProperty('percentage');
    expect(res.body.options[1]).toHaveProperty('percentage');
    expect(res.body.isCreator).toBe(true);
  });

  test('200 without vote counts for a non-creator', async () => {
    PollModel.findOne = jest.fn().mockResolvedValue(makePollInstance());

    const res = await request(app).get('/api/polls/abc123');

    expect(res.status).toBe(200);
    expect(res.body.isCreator).toBe(false);
    expect(res.body.options[0]).not.toHaveProperty('votes');
    expect(res.body).not.toHaveProperty('creatorToken');
  });

  test('404 when poll not found', async () => {
    PollModel.findOne = jest.fn().mockResolvedValue(null);

    const res = await request(app).get('/api/polls/nosuchslug');

    expect(res.status).toBe(404);
    expect(res.body).toHaveProperty('error', 'Poll not found.');
  });
});

// ─────────────────────────────────────────────────────────────────────────────
// POST /api/polls/:slug/vote — cast a vote
// ─────────────────────────────────────────────────────────────────────────────
describe('POST /api/polls/:slug/vote', () => {
  beforeEach(() => {
    jest.resetAllMocks();
  });

  test('200 with updated enriched poll after a valid vote by optionIndex', async () => {
    // findOne returns the original poll (for validation)
    PollModel.findOne = jest.fn().mockResolvedValue(makePollInstance());

    // findOneAndUpdate returns the updated poll (Red gets an extra vote)
    const updatedDoc = makePollInstance({
      options: [
        { _id: MOCK_OPTION_ID_A, text: 'Red', votes: 4 },
        { _id: MOCK_OPTION_ID_B, text: 'Blue', votes: 1 },
      ],
      totalVotes: 5,
    });
    PollModel.findOneAndUpdate = jest.fn().mockResolvedValue(updatedDoc);

    const res = await request(app)
      .post('/api/polls/abc123/vote')
      .send({ optionIndex: 0, token: CREATOR_TOKEN });

    expect(res.status).toBe(200);
    expect(res.body.totalVotes).toBe(5);
    expect(res.body.options[0].votes).toBe(4);
    expect(res.body.options[0]).toHaveProperty('percentage');
  });

  test('422 on invalid vote payload (no optionId or optionIndex)', async () => {
    PollModel.findOne = jest.fn().mockResolvedValue(makePollInstance());

    const res = await request(app).post('/api/polls/abc123/vote').send({});

    expect(res.status).toBe(422);
    expect(res.body).toHaveProperty('error', 'Validation failed.');
  });

  test('404 when poll not found during vote', async () => {
    PollModel.findOne = jest.fn().mockResolvedValue(null);

    const res = await request(app)
      .post('/api/polls/nosuchslug/vote')
      .send({ optionIndex: 0 });

    expect(res.status).toBe(404);
    expect(res.body).toHaveProperty('error', 'Poll not found.');
  });
});

// ─────────────────────────────────────────────────────────────────────────────
// GET /health
// ─────────────────────────────────────────────────────────────────────────────
describe('GET /health', () => {
  afterEach(() => {
    delete process.env.SIMULATE_ERROR;
    // Reset readyState to connected after each test
    mongoose.connection.readyState = 1;
  });

  test('200 { status: ok, db: connected } when readyState = 1', async () => {
    mongoose.connection.readyState = 1;

    const res = await request(app).get('/health');

    expect(res.status).toBe(200);
    expect(res.body).toEqual({ status: 'ok', db: 'connected' });
  });

  test('503 when readyState != 1', async () => {
    mongoose.connection.readyState = 0;

    const res = await request(app).get('/health');

    expect(res.status).toBe(503);
    expect(res.body).toMatchObject({ status: 'error', db: 'disconnected' });
  });

  test('500 when SIMULATE_ERROR=true', async () => {
    process.env.SIMULATE_ERROR = 'true';

    const res = await request(app).get('/health');

    expect(res.status).toBe(500);
  });

  test('/api/health mirrors /health (routed through the ALB)', async () => {
    mongoose.connection.readyState = 1;

    const res = await request(app).get('/api/health');

    expect(res.status).toBe(200);
    expect(res.body).toEqual({ status: 'ok', db: 'connected' });
  });
});

// ─────────────────────────────────────────────────────────────────────────────
// start() — listen + graceful shutdown on SIGTERM
// ─────────────────────────────────────────────────────────────────────────────
describe('start()', () => {
  test('listens on PORT and exits cleanly on SIGTERM', async () => {
    mongoose.connect.mockResolvedValue(undefined);
    mongoose.connection.close = jest.fn().mockResolvedValue(undefined);
    const exit = jest.spyOn(process, 'exit').mockImplementation(() => {});
    const log = jest.spyOn(console, 'log').mockImplementation(() => {});
    process.env.PORT = '0';

    const server = app.start();
    await new Promise((resolve) => server.once('listening', resolve));
    expect(server.address().port).toBeGreaterThan(0);
    expect(mongoose.connect).toHaveBeenCalled();

    process.emit('SIGTERM');
    await new Promise((resolve) => server.once('close', resolve));
    await new Promise((resolve) => setImmediate(resolve));

    expect(mongoose.connection.close).toHaveBeenCalled();
    expect(exit).toHaveBeenCalledWith(0);

    delete process.env.PORT;
    exit.mockRestore();
    log.mockRestore();
  });
});
