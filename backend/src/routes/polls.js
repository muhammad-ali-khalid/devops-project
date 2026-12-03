'use strict';

const express = require('express');
const PollModel = require('../models/Poll');
const { calculatePollResults } = require('../helpers/pollResults');
const { generateSlug } = require('../helpers/slugGenerator');
const { generateToken } = require('../helpers/tokenGenerator');
const {
  validateCreatePoll,
  validateVote,
} = require('../validators/pollValidator');

const router = express.Router();

// ─── POST /api/polls — create a new poll ──────────────────────────────────────
router.post('/polls', async (req, res, next) => {
  try {
    const { valid, errors } = validateCreatePoll(req.body);
    if (!valid) {
      return res.status(422).json({ error: 'Validation failed.', errors });
    }

    const ttlDays = Number(process.env.POLL_TTL_DAYS || 7);
    const expiresAt = new Date(Date.now() + ttlDays * 86400000);
    const question = req.body.question.trim();
    const options = req.body.options.map((opt) => ({ text: opt.trim() }));
    const creatorToken = generateToken();

    const MAX_ATTEMPTS = 5;
    let poll = null;

    for (let attempt = 0; attempt < MAX_ATTEMPTS; attempt++) {
      const slug = generateSlug();
      try {
        poll = await new PollModel({
          slug,
          question,
          options,
          expiresAt,
          creatorToken,
        }).save();
        break;
      } catch (err) {
        if (err.code === 11000) continue;
        throw err;
      }
    }

    if (!poll) {
      return res.status(500).json({ error: 'Could not generate unique slug.' });
    }

    // Return the full document including creatorToken so the client can store it
    return res.status(201).json({
      ...poll.toObject(),
      shareablePath: '/poll/' + poll.slug,
    });
  } catch (err) {
    next(err);
  }
});

// ─── GET /api/polls — list recent polls ───────────────────────────────────────
router.get('/polls', async (req, res, next) => {
  try {
    if (process.env.SIMULATE_ERROR === 'true') {
      return res
        .status(500)
        .json({ status: 'error', message: 'Simulated failure' });
    }

    const polls = await PollModel.find({}, 'slug question totalVotes createdAt')
      .sort({ createdAt: -1 })
      .lean();

    return res.status(200).json(polls);
  } catch (err) {
    next(err);
  }
});

// ─── GET /api/polls/:slug — view a poll ───────────────────────────────────────
// Optional ?token=<creatorToken> query param.
// If the token matches, full results (vote counts + percentages) are returned.
// Without a valid token, options are returned without vote counts.
router.get('/polls/:slug', async (req, res, next) => {
  try {
    const poll = await PollModel.findOne({ slug: req.params.slug });

    if (!poll) {
      return res.status(404).json({ error: 'Poll not found.' });
    }

    const isCreator = req.query.token && req.query.token === poll.creatorToken;

    if (isCreator) {
      // Creator sees full results with percentages
      const enriched = calculatePollResults(poll.toObject());
      return res.status(200).json({ ...enriched, isCreator: true });
    }

    // Voter sees options without vote counts — just text + index to vote on
    const safeOptions = poll.options.map((opt) => ({
      _id: opt._id,
      text: opt.text,
    }));

    return res.status(200).json({
      _id: poll._id,
      slug: poll.slug,
      question: poll.question,
      options: safeOptions,
      totalVotes: poll.totalVotes,
      createdAt: poll.createdAt,
      isCreator: false,
    });
  } catch (err) {
    next(err);
  }
});

// ─── POST /api/polls/:slug/vote — cast a vote ─────────────────────────────────
router.post('/polls/:slug/vote', async (req, res, next) => {
  try {
    const poll = await PollModel.findOne({ slug: req.params.slug });
    if (!poll) {
      return res.status(404).json({ error: 'Poll not found.' });
    }

    const { valid, errors } = validateVote(req.body, poll.options.length);
    if (!valid) {
      return res.status(422).json({ error: 'Validation failed.', errors });
    }

    let targetIndex;
    if (req.body.optionIndex !== undefined && req.body.optionIndex !== null) {
      targetIndex = req.body.optionIndex;
    } else {
      const idx = poll.options.findIndex(
        (opt) => String(opt._id) === String(req.body.optionId),
      );
      if (idx === -1) {
        return res.status(422).json({
          error: 'Validation failed.',
          errors: ['optionId not found.'],
        });
      }
      targetIndex = idx;
    }

    const inc = {
      [`options.${targetIndex}.votes`]: 1,
      totalVotes: 1,
    };

    const updated = await PollModel.findOneAndUpdate(
      { slug: req.params.slug },
      { $inc: inc },
      { new: true },
    );

    if (!updated) {
      return res.status(404).json({ error: 'Poll not found.' });
    }

    // Check if the voter provided a creator token — if so return full results
    const isCreator = req.body.token && req.body.token === updated.creatorToken;

    if (isCreator) {
      const enriched = calculatePollResults(updated.toObject());
      return res.status(200).json({ ...enriched, isCreator: true });
    }

    // Non-creator: confirm vote was counted, return updated totalVotes only
    return res.status(200).json({
      slug: updated.slug,
      question: updated.question,
      totalVotes: updated.totalVotes,
      votedIndex: targetIndex,
      isCreator: false,
    });
  } catch (err) {
    next(err);
  }
});

// ─── DELETE /api/polls/:slug — delete a poll (creator only) ──────────────────
router.delete('/polls/:slug', async (req, res, next) => {
  try {
    const { token } = req.body;

    if (!token) {
      return res.status(401).json({ error: 'Creator token required.' });
    }

    const poll = await PollModel.findOne({ slug: req.params.slug });

    if (!poll) {
      return res.status(404).json({ error: 'Poll not found.' });
    }

    if (token !== poll.creatorToken) {
      return res.status(403).json({ error: 'Invalid creator token.' });
    }

    await PollModel.deleteOne({ slug: req.params.slug });

    return res.status(200).json({ message: 'Poll deleted.' });
  } catch (err) {
    next(err);
  }
});

module.exports = router;
