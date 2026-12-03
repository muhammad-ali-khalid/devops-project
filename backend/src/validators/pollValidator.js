/**
 * Validates a create-poll request payload.
 *
 * Rules:
 *  1. Trim `question`; reject if trimmed length < 3 or > 200.
 *  2. Reject if `options` is not an array, has length < 2, or length > 6.
 *  3. Reject if any option string is empty after trimming.
 *
 * @param {Object} body - Request body { question, options }
 * @returns {{ valid: boolean, errors: string[] }}
 */
function validateCreatePoll(body) {
  const errors = [];

  // Validate question
  const question =
    typeof body.question === 'string' ? body.question.trim() : '';
  if (question.length < 3 || question.length > 200) {
    errors.push('Question must be between 3 and 200 characters.');
  }

  // Validate options array
  const { options } = body;
  if (!Array.isArray(options)) {
    errors.push('Options must be an array.');
  } else {
    if (options.length < 2) {
      errors.push('Poll must have at least 2 options.');
    } else if (options.length > 6) {
      errors.push('Poll must have no more than 6 options.');
    }

    // Check for empty options (even if array size is out of range, still report empties)
    options.forEach((option, index) => {
      const text = typeof option === 'string' ? option.trim() : '';
      if (text.length === 0) {
        errors.push(`Option ${index + 1} must not be empty.`);
      }
    });
  }

  return { valid: errors.length === 0, errors };
}

/**
 * Validates a vote request payload.
 *
 * Rules:
 *  1. Reject if neither `optionId` nor `optionIndex` is present.
 *  2. If `optionIndex` is present, reject if < 0 or >= optionsLength.
 *
 * @param {Object} body          - Request body { optionId?, optionIndex? }
 * @param {number} optionsLength - Number of options on the target poll
 * @returns {{ valid: boolean, errors: string[] }}
 */
function validateVote(body, optionsLength) {
  const errors = [];

  const hasOptionId = body.optionId !== undefined && body.optionId !== null;
  const hasOptionIndex =
    body.optionIndex !== undefined && body.optionIndex !== null;

  if (!hasOptionId && !hasOptionIndex) {
    errors.push('Either optionId or optionIndex must be provided.');
  }

  if (hasOptionIndex) {
    const index = body.optionIndex;
    if (
      typeof index !== 'number' ||
      !Number.isInteger(index) ||
      index < 0 ||
      index >= optionsLength
    ) {
      errors.push(
        `optionIndex must be an integer between 0 and ${optionsLength - 1}.`,
      );
    }
  }

  return { valid: errors.length === 0, errors };
}

module.exports = { validateCreatePoll, validateVote };
