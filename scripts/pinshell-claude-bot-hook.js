#!/usr/bin/env node
'use strict';

// Claude Code hook → PinShell bot templates.
//
// Reads the hook JSON from stdin, maps it to bot:* events, and calls the
// PinShell CLI. Any bot template that speaks the bot:* protocol can consume
// them (claude-bot natively; desktop-pet via its bot:* aliases). On
// UserPromptSubmit it checks the prompt locally for the "ultrathink" keyword
// (never displayed or stored) to play the rainbow animation. On Stop it also
// refreshes the claude-panel directly from Claude Code transcripts
// (`~/.claude/projects/**/*.jsonl`). All failures are silent: the hook must
// never block or alter a Claude Code turn.
//
// Install with `PinShell hooks install`. It registers SessionStart,
// UserPromptSubmit, PreToolUse, Notification, Stop and SessionEnd in
// ~/.claude/settings.json.

const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { execFileSync, spawn } = require('node:child_process');

const EMIT_TIMEOUT_MS = 1200;
const MAX_STDIN_BYTES = 2 * 1024 * 1024;
const CACHE_VERSION = 1;
const CACHE_DIR = path.join(os.homedir(), 'Library', 'Application Support', 'PinShell');
const CACHE_PATH = path.join(CACHE_DIR, 'claude-usage-cache.json');
const CACHE_BUILDING = CACHE_PATH + '.building';
const TRANSCRIPT_ROOT = path.join(os.homedir(), '.claude', 'projects');

function resolveCLI() {
  const candidates = [
    process.env.PINSHELL_CLI,
    '/Applications/PinShell.app/Contents/MacOS/PinShell',
    path.join(os.homedir(), '.local/bin/PinShell'),
    'PinShell'
  ].filter(Boolean);
  for (const candidate of candidates) {
    try {
      if (candidate === 'PinShell' || fs.existsSync(candidate)) { return candidate; }
    } catch (_error) {}
  }
  return null;
}

const CLI = resolveCLI();

function emit(name, data) {
  if (!CLI || process.env.PINSHELL_BOT_DISABLE === '1') { return; }
  try {
    execFileSync(CLI, ['emit', name, JSON.stringify(data || {})], {
      stdio: 'ignore',
      timeout: EMIT_TIMEOUT_MS
    });
  } catch (_error) {
    // PinShell is closed, the socket is stale, or the payload was rejected.
  }
}

function readStdin() {
  return new Promise((resolve) => {
    let raw = '';
    process.stdin.setEncoding('utf8');
    process.stdin.on('data', (chunk) => {
      raw += chunk;
      if (raw.length > MAX_STDIN_BYTES) {
        process.stdin.destroy();
        resolve(raw);
      }
    });
    process.stdin.on('end', () => resolve(raw));
    process.stdin.on('error', () => resolve(raw));
  });
}

function pad(value) {
  return value < 10 ? '0' + value : '' + value;
}

function localDay(date) {
  return date.getFullYear() + '-' + pad(date.getMonth() + 1) + '-' + pad(date.getDate());
}

function shiftLocalDay(key, delta) {
  const parts = String(key || '').split('-').map(Number);
  const date = new Date(parts[0], (parts[1] || 1) - 1, parts[2] || 1);
  date.setDate(date.getDate() + delta);
  return localDay(date);
}

// ── Claude Code transcript scanner ───────────────────────────
function walkTranscripts(dir, out = []) {
  let entries;
  try { entries = fs.readdirSync(dir, { withFileTypes: true }); } catch (_error) { return out; }
  for (const entry of entries) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) { walkTranscripts(full, out); }
    else if (entry.name.endsWith('.jsonl')) { out.push(full); }
  }
  return out;
}

function emptyUsageCache() {
  return { version: CACHE_VERSION, builtAt: '', messages: {}, files: {} };
}

function loadUsageCache() {
  try {
    const cache = JSON.parse(fs.readFileSync(CACHE_PATH, 'utf8'));
    if (!cache || cache.version !== CACHE_VERSION
        || typeof cache.messages !== 'object' || typeof cache.files !== 'object') {
      return null;
    }
    return cache;
  } catch (_error) {
    return null;
  }
}

function saveUsageCache(cache) {
  try {
    fs.mkdirSync(CACHE_DIR, { recursive: true });
    const tmp = CACHE_PATH + '.tmp-' + process.pid;
    fs.writeFileSync(tmp, JSON.stringify(cache));
    fs.renameSync(tmp, CACHE_PATH);
  } catch (_error) {}
}

function parseTranscriptFile(file, seen, messages) {
  let text;
  try { text = fs.readFileSync(file, 'utf8'); } catch (_error) { return; }
  for (const line of text.split('\n')) {
    if (!line.includes('"usage"')) { continue; }
    let entry;
    try { entry = JSON.parse(line); } catch (_error) { continue; }
    if (!entry || entry.type !== 'assistant'
        || !entry.message || !entry.message.usage) {
      continue;
    }
    const usage = entry.message.usage;
    const id = entry.message.id || entry.requestId || entry.uuid;
    if (!id || seen.has(id)) { continue; }
    const ms = Date.parse(entry.timestamp || '');
    if (!Number.isFinite(ms)) { continue; }
    const input = Number(usage.input_tokens) || 0;
    const cached = (Number(usage.cache_read_input_tokens) || 0)
      + (Number(usage.cache_creation_input_tokens) || 0);
    const output = Number(usage.output_tokens) || 0;
    const total = input + cached + output;
    if (total <= 0) { continue; }
    const model = String(entry.message.model || 'unknown');
    if (!model || model === '<synthetic>') { continue; }
    seen.add(id);
    messages[id] = [localDay(new Date(ms)), model, total, input, cached, output];
  }
}

function updateUsageCache(cache, options) {
  options = options || {};
  const files = walkTranscripts(TRANSCRIPT_ROOT);
  const present = new Set(files);
  if (options.full) {
    cache.messages = {};
    cache.files = {};
  }
  const seen = new Set(Object.keys(cache.messages));
  let changed = !!options.full;

  for (const file of files) {
    let stat;
    try { stat = fs.statSync(file); } catch (_error) { continue; }
    const previous = cache.files[file];
    if (!options.full && previous
        && previous.size === stat.size && previous.mtimeMs === stat.mtimeMs) {
      continue;
    }
    parseTranscriptFile(file, seen, cache.messages);
    cache.files[file] = { size: stat.size, mtimeMs: stat.mtimeMs };
    changed = true;
  }

  Object.keys(cache.files).forEach((file) => {
    if (!present.has(file)) {
      delete cache.files[file];
      changed = true;
    }
  });

  if (changed) { cache.builtAt = new Date().toISOString(); }
  return changed;
}

function zeroCounts() {
  return { tokens: 0, input: 0, cached: 0, output: 0 };
}

function countsToTotals(counts) {
  return {
    billable_total_tokens: counts.tokens,
    total_tokens: counts.tokens,
    total_cost_usd: 0,
    cached_input_tokens: counts.cached,
    input_tokens: counts.input,
    output_tokens: counts.output,
    reasoning_output_tokens: 0,
    conversation_count: 0
  };
}

function transcriptPayload(cache) {
  const messages = cache.messages || {};
  const today = localDay(new Date());
  const thirtyStart = shiftLocalDay(today, -29);
  const byDay = {};
  const model30 = {};
  const all = zeroCounts();

  Object.keys(messages).forEach((id) => {
    const row = messages[id];
    if (!Array.isArray(row) || row.length < 6) { return; }
    const day = String(row[0]);
    const model = String(row[1]);
    const total = Number(row[2]) || 0;
    const input = Number(row[3]) || 0;
    const cached = Number(row[4]) || 0;
    const output = Number(row[5]) || 0;
    if (!byDay[day]) { byDay[day] = zeroCounts(); }
    const bucket = byDay[day];
    bucket.tokens += total;
    bucket.input += input;
    bucket.cached += cached;
    bucket.output += output;
    all.tokens += total;
    all.input += input;
    all.cached += cached;
    all.output += output;
    if (day >= thirtyStart) {
      model30[model] = (model30[model] || 0) + total;
    }
  });

  const range = (startDay) => {
    const out = zeroCounts();
    Object.keys(byDay).forEach((day) => {
      if (day < startDay) { return; }
      const bucket = byDay[day];
      out.tokens += bucket.tokens;
      out.input += bucket.input;
      out.cached += bucket.cached;
      out.output += bucket.output;
    });
    return out;
  };
  const active = (startDay) => {
    let count = 0;
    Object.keys(byDay).forEach((day) => {
      if (day >= startDay && byDay[day].tokens > 0) { count += 1; }
    });
    return count;
  };

  const todayCounts = byDay[today] || zeroCounts();
  const seven = range(shiftLocalDay(today, -6));
  const thirty = range(thirtyStart);
  const allActive = Object.keys(byDay).filter((day) => byDay[day].tokens > 0).length;
  const daily = [];
  for (let i = 89; i >= 0; i--) {
    const day = shiftLocalDay(today, -i);
    daily.push({ day, tokens: byDay[day] ? byDay[day].tokens : 0 });
  }
  const models = Object.keys(model30)
    .map((name) => ({ name, tokens: model30[name] }))
    .filter((item) => item.tokens > 0)
    .sort((a, b) => b.tokens - a.tokens);

  return {
    today: { totals: countsToTotals(todayCounts) },
    seven: { totals: countsToTotals(seven) },
    thirty: { totals: countsToTotals(thirty), models },
    all: { totals: countsToTotals(all) },
    daily,
    activeDays: {
      seven: active(shiftLocalDay(today, -6)),
      thirty: active(thirtyStart),
      all: allActive
    },
    costKnown: false,
    updatedAt: new Date().toISOString()
  };
}

function spawnCacheBuild() {
  try {
    if (fs.existsSync(CACHE_BUILDING)) {
      const stat = fs.statSync(CACHE_BUILDING);
      if (Date.now() - stat.mtimeMs < 5 * 60 * 1000) { return; }
      fs.unlinkSync(CACHE_BUILDING);
    }
    fs.mkdirSync(CACHE_DIR, { recursive: true });
    fs.writeFileSync(CACHE_BUILDING, String(Date.now()));
    const child = spawn(process.execPath, [__filename, '--build-cache'], {
      detached: true,
      stdio: 'ignore',
      env: process.env
    });
    child.on('error', () => {
      try { fs.unlinkSync(CACHE_BUILDING); } catch (_error) {}
    });
    child.unref();
  } catch (_error) {
    try { fs.unlinkSync(CACHE_BUILDING); } catch (_e) {}
  }
}

async function buildTranscriptPayload(options) {
  options = options || {};
  let cache = loadUsageCache();
  if (!cache) {
    if (!options.isChild) {
      spawnCacheBuild();
      return false;
    }
    cache = emptyUsageCache();
  }
  updateUsageCache(cache, { full: options.forceFull === true });
  saveUsageCache(cache);
  const payload = transcriptPayload(cache);
  emit('claude-panel:data', payload);
  emit('bot:stats', {
    todayTokens: tokenTotal(payload.today.totals),
    todayCostUsd: 0,
    sevenDayTokens: tokenTotal(payload.seven.totals),
    topModel: payload.thirty.models[0] ? payload.thirty.models[0].name : '',
    costKnown: false
  });
  return true;
}

async function pushTokenUsage() {
  return buildTranscriptPayload({});
}

async function main() {
  if (process.env.PINSHELL_BOT_DISABLE === '1') { return; }
  const raw = await readStdin();
  let hook = null;
  try { hook = JSON.parse(raw); } catch (_error) { return; }
  if (!hook || typeof hook !== 'object') { return; }

  const event = String(hook.hook_event_name || '');
  switch (event) {
    case 'SessionStart':
      emit('bot:hello', { name: 'Claude' });
      break;
    case 'UserPromptSubmit': {
      emit('bot:prompt', { holdMs: 60000 });
      const prompt = typeof hook.prompt === 'string' ? hook.prompt : '';
      if (/\bultrathink\b/i.test(prompt)) {
        emit('bot:animate', { name: 'ultrathink' });
      }
      break;
    }
    case 'PreToolUse':
      emit('bot:task', {
        tool: String(hook.tool_name || ''),
        status: 'running'
      });
      break;
    case 'Notification': {
      const type = String(hook.notification_type || '');
      // Only user-actionable notification types should put the bot into waiting.
      // Auth/quota/elicitation-complete notices are informational.
      const actionable = [
        'permission_prompt',
        'idle_prompt',
        'elicitation_dialog',
        'elicitation_url_dialog',
        'agent_needs_input'
      ];
      if (type && !actionable.includes(type)) {
        break;
      }
      emit('bot:waiting', {
        text: String(hook.message || hook.title || '').slice(0, 240),
        title: String(hook.title || '').slice(0, 120),
        type
      });
      break;
    }
    case 'Stop':
      emit('bot:celebrate', {});
      await pushTokenUsage();
      break;
    case 'SessionEnd':
      emit('bot:reset', {});
      break;
    default:
      break;
  }
}

if (process.argv[2] === '--build-cache') {
  buildTranscriptPayload({ forceFull: true, isChild: true })
    .catch(() => {})
    .finally(() => {
      try { fs.unlinkSync(CACHE_BUILDING); } catch (_error) {}
      process.exit(0);
    });
} else {
  main().catch(() => {}).finally(() => {
    // Always exit cleanly; hook stdout would be treated as agent context.
    process.exit(0);
  });
}
