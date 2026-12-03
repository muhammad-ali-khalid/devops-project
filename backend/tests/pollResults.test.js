'use strict';

const { calculatePollResults } = require('../src/helpers/pollResults');

describe('calculatePollResults', () => {
  describe('equal votes (21 / 21, totalVotes 42)', () => {
    it('gives both options 50.00%', () => {
      const poll = {
        title: 'Test Poll',
        totalVotes: 42,
        options: [
          { text: 'Option A', votes: 21 },
          { text: 'Option B', votes: 21 },
        ],
      };

      const result = calculatePollResults(poll);

      expect(result.options[0].percentage).toBe(50.0);
      expect(result.options[1].percentage).toBe(50.0);
    });
  });

  describe('unequal votes (1 / 2, totalVotes 3)', () => {
    it('gives option A 33.33% and option B 66.67%', () => {
      const poll = {
        title: 'Test Poll',
        totalVotes: 3,
        options: [
          { text: 'Option A', votes: 1 },
          { text: 'Option B', votes: 2 },
        ],
      };

      const result = calculatePollResults(poll);

      expect(result.options[0].percentage).toBe(33.33);
      expect(result.options[1].percentage).toBe(66.67);
    });
  });

  describe('zero total votes', () => {
    it('gives all options 0% when totalVotes is 0', () => {
      const poll = {
        title: 'Empty Poll',
        totalVotes: 0,
        options: [
          { text: 'Option A', votes: 0 },
          { text: 'Option B', votes: 0 },
        ],
      };

      const result = calculatePollResults(poll);

      expect(result.options[0].percentage).toBe(0);
      expect(result.options[1].percentage).toBe(0);
    });
  });

  describe('immutability', () => {
    it('does not mutate the original poll object', () => {
      const originalOptions = [
        { text: 'Option A', votes: 10 },
        { text: 'Option B', votes: 20 },
      ];
      const poll = {
        title: 'Mutation Test Poll',
        totalVotes: 30,
        options: originalOptions,
      };

      // Deep-clone the original state to compare later
      const pollSnapshot = JSON.parse(JSON.stringify(poll));

      calculatePollResults(poll);

      expect(poll).toEqual(pollSnapshot);
    });
  });

  describe('output option fields', () => {
    it('preserves all original option fields in the output', () => {
      const poll = {
        title: 'Field Preservation Poll',
        totalVotes: 5,
        options: [
          { text: 'Option A', votes: 2, color: 'red', id: 'opt-1' },
          { text: 'Option B', votes: 3, color: 'blue', id: 'opt-2' },
        ],
      };

      const result = calculatePollResults(poll);

      // Every original field must still be present alongside the new `percentage`
      result.options.forEach((resultOpt, i) => {
        const originalOpt = poll.options[i];
        Object.keys(originalOpt).forEach((key) => {
          expect(resultOpt[key]).toBe(originalOpt[key]);
        });
        expect(resultOpt).toHaveProperty('percentage');
      });
    });
  });
});
