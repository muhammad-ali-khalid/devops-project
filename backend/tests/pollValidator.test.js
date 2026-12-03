'use strict';

const {
  validateCreatePoll,
  validateVote,
} = require('../src/validators/pollValidator');

// ---------------------------------------------------------------------------
// validateCreatePoll
// ---------------------------------------------------------------------------

describe('validateCreatePoll', () => {
  // --- Rejection cases ---

  test('rejects question shorter than 3 chars after trim', () => {
    const result = validateCreatePoll({
      question: 'ab',
      options: ['Yes', 'No'],
    });
    expect(result.valid).toBe(false);
    expect(result.errors.length).toBeGreaterThan(0);
  });

  test('rejects question that is only whitespace (trims to < 3 chars)', () => {
    const result = validateCreatePoll({
      question: '  ',
      options: ['Yes', 'No'],
    });
    expect(result.valid).toBe(false);
    expect(result.errors.length).toBeGreaterThan(0);
  });

  test('rejects question longer than 200 chars', () => {
    const longQuestion = 'a'.repeat(201);
    const result = validateCreatePoll({
      question: longQuestion,
      options: ['Yes', 'No'],
    });
    expect(result.valid).toBe(false);
    expect(result.errors.length).toBeGreaterThan(0);
  });

  test('rejects when options is not an array', () => {
    const result = validateCreatePoll({
      question: 'Valid question?',
      options: 'not an array',
    });
    expect(result.valid).toBe(false);
    expect(result.errors.length).toBeGreaterThan(0);
  });

  test('rejects options array with only 1 element (< 2)', () => {
    const result = validateCreatePoll({
      question: 'Valid question?',
      options: ['Only one'],
    });
    expect(result.valid).toBe(false);
    expect(result.errors.length).toBeGreaterThan(0);
  });

  test('rejects options array with 7 elements (> 6)', () => {
    const options = ['A', 'B', 'C', 'D', 'E', 'F', 'G'];
    const result = validateCreatePoll({ question: 'Valid question?', options });
    expect(result.valid).toBe(false);
    expect(result.errors.length).toBeGreaterThan(0);
  });

  test('rejects options array containing a whitespace-only string', () => {
    const result = validateCreatePoll({
      question: 'Valid question?',
      options: ['Yes', '   '],
    });
    expect(result.valid).toBe(false);
    expect(result.errors.length).toBeGreaterThan(0);
  });

  test('rejects options array containing an empty string', () => {
    const result = validateCreatePoll({
      question: 'Valid question?',
      options: ['Yes', ''],
    });
    expect(result.valid).toBe(false);
    expect(result.errors.length).toBeGreaterThan(0);
  });

  // --- Acceptance cases ---

  test('accepts question of exactly 3 chars with 2 valid options', () => {
    const result = validateCreatePoll({
      question: 'abc',
      options: ['Yes', 'No'],
    });
    expect(result.valid).toBe(true);
    expect(result.errors).toHaveLength(0);
  });

  test('accepts question of exactly 200 chars with 6 valid options', () => {
    const question = 'a'.repeat(200);
    const options = ['A', 'B', 'C', 'D', 'E', 'F'];
    const result = validateCreatePoll({ question, options });
    expect(result.valid).toBe(true);
    expect(result.errors).toHaveLength(0);
  });

  // --- Return-shape contract ---

  test('returns valid:true and empty errors array on valid input', () => {
    const result = validateCreatePoll({
      question: 'Is this valid?',
      options: ['Yes', 'No'],
    });
    expect(result).toMatchObject({ valid: true, errors: [] });
  });

  test('returns valid:false and non-empty errors array on invalid input', () => {
    const result = validateCreatePoll({
      question: 'ab',
      options: ['Only one'],
    });
    expect(result.valid).toBe(false);
    expect(Array.isArray(result.errors)).toBe(true);
    expect(result.errors.length).toBeGreaterThan(0);
  });
});

// ---------------------------------------------------------------------------
// validateVote
// ---------------------------------------------------------------------------

describe('validateVote', () => {
  // --- Rejection cases ---

  test('rejects when neither optionId nor optionIndex is present', () => {
    const result = validateVote({}, 3);
    expect(result.valid).toBe(false);
    expect(result.errors.length).toBeGreaterThan(0);
  });

  test('rejects optionIndex of -1 (negative)', () => {
    const result = validateVote({ optionIndex: -1 }, 3);
    expect(result.valid).toBe(false);
    expect(result.errors.length).toBeGreaterThan(0);
  });

  test('rejects optionIndex equal to optionsLength (out of bounds)', () => {
    const result = validateVote({ optionIndex: 3 }, 3);
    expect(result.valid).toBe(false);
    expect(result.errors.length).toBeGreaterThan(0);
  });

  // --- Acceptance cases ---

  test('accepts valid optionIndex of 0 with length 3', () => {
    const result = validateVote({ optionIndex: 0 }, 3);
    expect(result.valid).toBe(true);
    expect(result.errors).toHaveLength(0);
  });

  test('accepts valid optionId as a truthy string', () => {
    const result = validateVote({ optionId: 'someObjectId' }, 3);
    expect(result.valid).toBe(true);
    expect(result.errors).toHaveLength(0);
  });
});
