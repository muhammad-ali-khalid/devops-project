const mongoose = require('mongoose');

const { Schema } = mongoose;

const optionSchema = new Schema(
  {
    text: {
      type: String,
      required: true,
      trim: true,
      maxlength: 100,
    },
    votes: {
      type: Number,
      default: 0,
      min: 0,
    },
  },
  { _id: true },
);

const pollSchema = new Schema(
  {
    slug: {
      type: String,
      required: true,
      unique: true,
      index: true,
      minlength: 6,
      maxlength: 8,
    },
    question: {
      type: String,
      required: true,
      trim: true,
      minlength: 3,
      maxlength: 200,
    },
    options: {
      type: [optionSchema],
      default: [],
    },
    totalVotes: {
      type: Number,
      default: 0,
      min: 0,
    },
    creatorToken: {
      type: String,
      required: true,
      index: true,
    },
    expiresAt: {
      type: Date,
      index: { expireAfterSeconds: 0 },
    },
  },
  { timestamps: true },
);

const PollModel = mongoose.model('Poll', pollSchema);

module.exports = PollModel;
