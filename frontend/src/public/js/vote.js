'use strict';

// Same-origin API: the AWS ALB routes /api/* to the backend, and locally the
// frontend server proxies /api/* to BACKEND_URL. No hardcoded host needed.
const API_BASE_URL = '';

/* ── Utility ──────────────────────────────────────────────────────────────── */
function escapeHtml(str) {
  return String(str)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}
function $(id) {
  return document.getElementById(id);
}

/* ── Toast ────────────────────────────────────────────────────────────────── */
function toast(message, type = 'info') {
  const el = document.createElement('div');
  el.className = `toast toast-${type}`;
  el.textContent = message;
  $('toast-container').appendChild(el);
  setTimeout(() => {
    el.style.animation = 'slideOut .2s ease forwards';
    setTimeout(() => el.remove(), 200);
  }, 3500);
}

/* ── Badge helper ─────────────────────────────────────────────────────────── */
function setVoteCountBadge(n) {
  $('vote-count-badge').textContent = n === 1 ? '1 vote' : `${n} votes`;
}

/* ── CREATOR VIEW ─────────────────────────────────────────────────────────── */
// Renders options with vote counts + animated percentage bars.
// Also shows the radio buttons so the creator can vote too.
function renderCreatorView(poll, slug, token) {
  /* badges & actions */
  $('creator-badge').style.display = 'inline-flex';
  $('voter-badge').style.display = 'none';
  $('creator-actions').style.display = 'flex'; // ← explicit flex, not ''

  /* share box — plain voter link for sharing, creator link shown separately */
  $('share-box').classList.add('visible');
  $('share-link-input').value = `${window.location.origin}/poll/${slug}`;

  // Creator link includes the token so they can open it on any device/browser
  const creatorInput = $('creator-link-input');
  if (creatorInput) {
    creatorInput.value = `${window.location.origin}/poll/${slug}?token=${encodeURIComponent(token)}`;
  }

  /* vote count badge */
  setVoteCountBadge(poll.totalVotes);

  /* build option items */
  const list = $('options-list');
  list.innerHTML = '';

  poll.options.forEach((opt, i) => {
    const pct = opt.percentage != null ? opt.percentage : 0;
    const voteLabel = opt.votes === 1 ? '1 vote' : `${opt.votes} votes`;

    const item = document.createElement('div');
    item.className = 'option-item';
    item.dataset.index = i;
    item.innerHTML = `
      <div class="option-item-top">
        <input class="option-radio" type="radio" name="poll-option"
               id="opt-${i}" value="${i}" />
        <label class="option-text" for="opt-${i}">${escapeHtml(opt.text)}</label>
      </div>
      <div class="option-results">
        <div class="percentage-bar-container">
          <div class="percentage-bar" data-pct="${pct}" style="width:0%"></div>
        </div>
        <div class="result-meta">
          <span>${escapeHtml(voteLabel)}</span>
          <span class="result-pct">${pct}%</span>
        </div>
      </div>`;
    list.appendChild(item);
  });

  /* animate bars after paint */
  requestAnimationFrame(() => {
    requestAnimationFrame(() => {
      list.querySelectorAll('.percentage-bar').forEach((bar) => {
        bar.style.width = bar.dataset.pct + '%';
      });
    });
  });

  /* clicking an option card selects the radio and shows Submit Vote */
  list.querySelectorAll('.option-item').forEach((item) => {
    item.addEventListener('click', () => {
      list
        .querySelectorAll('.option-item')
        .forEach((el) => el.classList.remove('selected'));
      item.classList.add('selected');
      item.querySelector('input[type="radio"]').checked = true;
      $('vote-actions').style.display = 'flex';
    });
  });

  /* hide Submit Vote until something is selected */
  $('vote-actions').style.display = 'none';
}

/* ── VOTER VIEW ───────────────────────────────────────────────────────────── */
// Renders plain option cards with radio buttons. No vote counts shown.
function renderVoterView(poll) {
  $('voter-badge').style.display = 'inline-flex';
  $('creator-badge').style.display = 'none';
  $('creator-actions').style.display = 'none';
  $('share-box').classList.remove('visible');

  setVoteCountBadge(poll.totalVotes);

  const list = $('options-list');
  list.innerHTML = '';

  poll.options.forEach((opt, i) => {
    const item = document.createElement('div');
    item.className = 'option-item';
    item.dataset.index = i;
    item.innerHTML = `
      <div class="option-item-top">
        <input class="option-radio" type="radio" name="poll-option"
               id="opt-${i}" value="${i}" />
        <label class="option-text" for="opt-${i}">${escapeHtml(opt.text)}</label>
      </div>`;
    list.appendChild(item);
  });

  list.querySelectorAll('.option-item').forEach((item) => {
    item.addEventListener('click', () => {
      list
        .querySelectorAll('.option-item')
        .forEach((el) => el.classList.remove('selected'));
      item.classList.add('selected');
      item.querySelector('input[type="radio"]').checked = true;
      $('vote-actions').style.display = 'flex';
    });
  });

  $('vote-actions').style.display = 'none';
}

/* ── POST-VOTE CONFIRMATION (voters only) ─────────────────────────────────── */
function showVoteConfirmed() {
  $('vote-section').style.display = 'none';
  $('vote-confirmed-section').style.display = '';
}

/* ── API helpers ──────────────────────────────────────────────────────────── */
async function fetchPoll(slug, token) {
  const url = token
    ? `${API_BASE_URL}/api/polls/${slug}?token=${encodeURIComponent(token)}`
    : `${API_BASE_URL}/api/polls/${slug}`;
  const res = await fetch(url);
  if (res.status === 404) return null;
  if (!res.ok) throw new Error(`Server error ${res.status}`);
  return res.json();
}

async function submitVote(slug, optionIndex, token) {
  const body = { optionIndex };
  if (token) body.token = token;
  const res = await fetch(`${API_BASE_URL}/api/polls/${slug}/vote`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(body),
  });
  if (!res.ok) {
    const data = await res.json().catch(() => ({}));
    throw new Error(
      (data.errors && data.errors[0]) || data.error || `Error ${res.status}`,
    );
  }
  return res.json();
}

/* ── COPY BUTTON ──────────────────────────────────────────────────────────── */
function setupCopyBtn(slug) {
  // Voter share link copy
  const btn = $('copy-btn');
  if (btn) {
    btn.addEventListener('click', async () => {
      try {
        await navigator.clipboard.writeText(
          `${window.location.origin}/poll/${slug}`,
        );
        btn.textContent = '✓ Copied!';
        btn.classList.add('copied');
        toast('Voter link copied!', 'success');
        setTimeout(() => {
          btn.textContent = 'Copy';
          btn.classList.remove('copied');
        }, 2000);
      } catch {
        toast('Could not copy — copy the URL from the address bar.', 'error');
      }
    });
  }

  // Creator link copy
  const creatorBtn = $('copy-creator-btn');
  if (creatorBtn) {
    creatorBtn.addEventListener('click', async () => {
      const input = $('creator-link-input');
      try {
        await navigator.clipboard.writeText(input.value);
        creatorBtn.textContent = '✓ Copied!';
        creatorBtn.classList.add('copied');
        toast(
          'Creator link copied! Bookmark it to view results anywhere.',
          'success',
        );
        setTimeout(() => {
          creatorBtn.textContent = 'Copy';
          creatorBtn.classList.remove('copied');
        }, 2000);
      } catch {
        toast('Could not copy — copy the URL manually.', 'error');
      }
    });
  }
}

/* ── DELETE BUTTON ────────────────────────────────────────────────────────── */
function setupDeleteBtn(slug, token) {
  const deleteBtn = $('delete-poll-btn');
  const confirmBox = $('delete-confirm');
  const confirmYes = $('delete-confirm-yes');
  const confirmNo = $('delete-confirm-no');
  if (!deleteBtn) return;

  deleteBtn.addEventListener('click', () => {
    confirmBox.style.display = 'block';
    deleteBtn.disabled = true;
  });

  confirmNo.addEventListener('click', () => {
    confirmBox.style.display = 'none';
    deleteBtn.disabled = false;
  });

  confirmYes.addEventListener('click', async () => {
    confirmYes.disabled = true;
    confirmYes.innerHTML = '<span class="spinner"></span> Deleting…';
    try {
      const res = await fetch(`${API_BASE_URL}/api/polls/${slug}`, {
        method: 'DELETE',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ token }),
      });
      if (!res.ok) {
        const data = await res.json().catch(() => ({}));
        throw new Error(data.error || `Error ${res.status}`);
      }
      localStorage.removeItem(`poll_token_${slug}`);
      toast('Poll deleted.', 'success');
      setTimeout(() => {
        window.location.href = '/';
      }, 1200);
    } catch (err) {
      toast(err.message, 'error');
      confirmBox.style.display = 'none';
      deleteBtn.disabled = false;
      confirmYes.disabled = false;
      confirmYes.textContent = 'Yes, delete it';
    }
  });
}

/* ── BOOT ─────────────────────────────────────────────────────────────────── */
document.addEventListener('DOMContentLoaded', async () => {
  const slug = window.location.pathname.split('/').filter(Boolean).pop();

  // Token can come from localStorage (normal flow) OR from URL hash ?token=...
  // URL hash takes priority so creators can bookmark/share their creator link.
  const urlParams = new URLSearchParams(window.location.search);
  const urlToken = urlParams.get('token');
  if (urlToken) {
    localStorage.setItem(`poll_token_${slug}`, urlToken);
    // Clean the token out of the URL bar without reloading
    window.history.replaceState({}, '', `/poll/${slug}`);
  }

  const token = localStorage.getItem(`poll_token_${slug}`) || null;
  const isCreator = Boolean(token);

  console.log(
    '[QuickPoll] slug:',
    slug,
    '| isCreator:',
    isCreator,
    '| token present:',
    Boolean(token),
  );

  /* load poll */
  let poll;
  try {
    poll = await fetchPoll(slug, token);
  } catch {
    toast('Could not load the poll. Is the backend running?', 'error');
    return;
  }

  if (!poll) {
    $('poll-not-found').style.display = '';
    return;
  }

  /* reveal page */
  $('poll-content').style.display = '';
  $('poll-question').textContent = poll.question;
  document.title = `QuickPoll — ${poll.question}`;

  /* ── CREATOR ── */
  if (isCreator) {
    renderCreatorView(poll, slug, token);
    setupCopyBtn(slug);
    setupDeleteBtn(slug, token);

    /* refresh */
    $('refresh-btn').addEventListener('click', async () => {
      const btn = $('refresh-btn');
      btn.disabled = true;
      btn.innerHTML = '<span class="spinner"></span> Refreshing…';
      try {
        const updated = await fetchPoll(slug, token);
        if (updated) {
          renderCreatorView(updated, slug, token);
          toast('Results updated!', 'success');
        }
      } catch {
        toast('Could not refresh. Try again.', 'error');
      } finally {
        btn.disabled = false;
        btn.innerHTML = '↻ Refresh Results';
      }
    });

    /* submit vote (creator can vote too) */
    $('submit-vote-btn').addEventListener('click', async () => {
      const selected = $('options-list').querySelector(
        'input[type="radio"]:checked',
      );
      if (!selected) {
        toast('Please select an option first.', 'info');
        return;
      }
      const btn = $('submit-vote-btn');
      btn.disabled = true;
      btn.innerHTML = '<span class="spinner"></span> Submitting…';
      try {
        const result = await submitVote(slug, Number(selected.value), token);
        renderCreatorView(result, slug, token);
        toast('Vote submitted!', 'success');
      } catch (err) {
        toast(err.message, 'error');
      } finally {
        btn.disabled = false;
        btn.textContent = 'Submit Vote';
      }
    });

    /* ── VOTER ── */
  } else {
    renderVoterView(poll);

    $('submit-vote-btn').addEventListener('click', async () => {
      const selected = $('options-list').querySelector(
        'input[type="radio"]:checked',
      );
      if (!selected) {
        toast('Please select an option first.', 'info');
        return;
      }
      const btn = $('submit-vote-btn');
      btn.disabled = true;
      btn.innerHTML = '<span class="spinner"></span> Submitting…';
      try {
        await submitVote(slug, Number(selected.value), null);
        showVoteConfirmed();
      } catch (err) {
        toast(err.message, 'error');
        btn.disabled = false;
        btn.textContent = 'Submit Vote';
      }
    });
  }
});
