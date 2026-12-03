/**
 * Computes per-option vote percentages for a poll without mutating the input.
 *
 * @param {Object} poll - Plain poll object with `options` array and `totalVotes` number.
 * @returns {Object} A new poll object with each option enriched by a `percentage` field.
 */
function calculatePollResults(poll) {
  const enrichedOptions = poll.options.map((option) => ({
    ...option,
    percentage:
      poll.totalVotes > 0
        ? Math.round((option.votes / poll.totalVotes) * 100 * 100) / 100
        : 0.0,
  }));

  return { ...poll, options: enrichedOptions };
}

module.exports = { calculatePollResults };
