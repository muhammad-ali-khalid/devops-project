'use strict';

// Same-origin API: the AWS ALB routes /api/* to the backend, and locally the
// frontend server proxies /api/* to BACKEND_URL. No hardcoded host needed.
const API_BASE_URL = '';
const MAX_OPTIONS = 6;
const MIN_OPTIONS = 2;

// ─── Toast ────────────────────────────────────────────────────────────────────
function toast(message, type = 'info') {
  const container = document.getElementById('toast-container');
  const el = document.createElement('div');
  el.className = `toast toast-${type}`;
  el.textContent = message;
  container.appendChild(el);
  setTimeout(() => {
    el.style.animation = 'slideOut .2s ease forwards';
    setTimeout(() => el.remove(), 200);
  }, 3500);
}

// ─── Recent polls ─────────────────────────────────────────────────────────────
async function loadRecentPolls() {
  const list = document.getElementById('polls-list');
  try {
    const res = await fetch(`${API_BASE_URL}/api/polls`);
    const polls = await res.json();

    if (!Array.isArray(polls) || polls.length === 0) {
      list.innerHTML = `<li><div class="empty-state"><div class="icon">📭</div>No polls yet — be the first!</div></li>`;
      return;
    }

    list.innerHTML = '';
    polls.forEach((poll) => {
      const li = document.createElement('li');
      const label =
        poll.totalVotes === 1 ? '1 vote' : `${poll.totalVotes} votes`;
      li.innerHTML = `
        <a href="/poll/${poll.slug}">
          <span class="poll-q">${escapeHtml(poll.question)}</span>
          <span class="poll-vote-count">${label}</span>
        </a>`;
      list.appendChild(li);
    });
  } catch {
    list.innerHTML = `<li><div class="empty-state"><div class="icon">⚠️</div>Could not load polls.</div></li>`;
  }
}

// ─── Option row helpers ───────────────────────────────────────────────────────
function getOptionRows() {
  return [...document.querySelectorAll('#options-container .option-row')];
}

function refreshOptionNumbers() {
  getOptionRows().forEach((row, i) => {
    const num = row.querySelector('.option-number');
    if (num) num.textContent = i + 1;
    const inp = row.querySelector('input');
    if (inp) inp.placeholder = `Option ${i + 1}`;
  });
}

function updateControls() {
  const rows = getOptionRows();
  const atMin = rows.length <= MIN_OPTIONS;
  const atMax = rows.length >= MAX_OPTIONS;

  rows.forEach((row) => {
    const btn = row.querySelector('.btn-remove-option');
    if (btn) btn.disabled = atMin;
  });

  const addBtn = document.getElementById('add-option-btn');
  addBtn.disabled = atMax;
  addBtn.textContent = atMax
    ? `Maximum ${MAX_OPTIONS} options reached`
    : '+ Add another option';
}

// ─── Add / remove options ─────────────────────────────────────────────────────
function handleAddOption() {
  if (getOptionRows().length >= MAX_OPTIONS) return;
  const container = document.getElementById('options-container');
  const n = getOptionRows().length + 1;
  const div = document.createElement('div');
  div.className = 'option-row';
  div.innerHTML = `
    <span class="option-number">${n}</span>
    <input type="text" placeholder="Option ${n}" autocomplete="off" />
    <button type="button" class="btn-remove-option" title="Remove">✕</button>`;
  container.appendChild(div);
  div.querySelector('input').focus();
  updateControls();
}

function handleOptionsClick(e) {
  if (!e.target.classList.contains('btn-remove-option')) return;
  if (getOptionRows().length <= MIN_OPTIONS) return;
  e.target.closest('.option-row').remove();
  refreshOptionNumbers();
  updateControls();
}

// ─── Form submit ──────────────────────────────────────────────────────────────
async function handleSubmit(e) {
  e.preventDefault();
  const btn = document.getElementById('submit-btn');
  btn.disabled = true;
  btn.innerHTML = `<span class="spinner"></span> Creating…`;

  const question = document.getElementById('question').value.trim();
  const options = getOptionRows().map((row) =>
    row.querySelector('input').value.trim(),
  );

  try {
    const res = await fetch(`${API_BASE_URL}/api/polls`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ question, options }),
    });

    const data = await res.json();

    if (res.status === 201) {
      // Store the creator token so this browser can see results
      localStorage.setItem(`poll_token_${data.slug}`, data.creatorToken);
      // Also pass token in URL so it's captured even if localStorage had a race condition
      window.location.href = `/poll/${data.slug}?token=${encodeURIComponent(data.creatorToken)}`;
      return;
    }

    const msg =
      (data.errors && data.errors[0]) || data.error || 'Something went wrong.';
    toast(msg, 'error');
  } catch {
    toast('Could not reach the server. Is the backend running?', 'error');
  } finally {
    btn.disabled = false;
    btn.textContent = 'Create Poll';
  }
}

// ─── Utility ─────────────────────────────────────────────────────────────────
function escapeHtml(str) {
  return String(str)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

// ─── Boot ─────────────────────────────────────────────────────────────────────
document.addEventListener('DOMContentLoaded', () => {
  loadRecentPolls();

  document
    .getElementById('add-option-btn')
    .addEventListener('click', handleAddOption);
  document
    .getElementById('options-container')
    .addEventListener('click', handleOptionsClick);
  document
    .getElementById('create-poll-form')
    .addEventListener('submit', handleSubmit);

  updateControls();
});
