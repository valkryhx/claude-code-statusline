#!/usr/bin/env node
/**
 * Render the README's SVGs by running statusline-command.sh itself.
 *
 * The images are parsed from the script's own ANSI output, so they cannot drift
 * from what it renders. They did drift before this was checked in: it lived
 * outside the repo, was lost, and `widths.svg` kept showing the old grouping for
 * three commits after the layout changed.
 *
 *   node tools/make-assets.mjs            # rewrite all four under assets/
 *   node tools/make-assets.mjs --check    # exit 1 if any would change
 *
 * No dependencies. Each SVG is a run of <text> elements, one per colour change,
 * because SVG has no notion of a terminal cell.
 */
import { execFileSync } from 'node:child_process';
import { readFileSync, writeFileSync, mkdirSync, rmSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const SCRIPT = join(ROOT, 'statusline-command.sh');
const ASSETS = join(ROOT, 'assets');

const FONT = 'JetBrains Mono, Cascadia Mono, Consolas, DejaVu Sans Mono, monospace';
const SIZE = 13;
const CELL = 7.8;            // advance of one monospace cell at SIZE
const PAD = 22;
const LINE = 22;             // baseline-to-baseline
const BG = '#1a1b26';
const DEFAULT_FG = '#c8ccd4';

/** ANSI 30-37/90-97 and 38;2;r;g;b, mapped to what the SVG should draw. */
function ansiColour(params) {
  // 38;2;r;g;b -- true colour, what the script emits for everything but 32/31/33
  if (params[0] === '38' && params[1] === '2') {
    return `rgb(${params[2]},${params[3]},${params[4]})`;
  }
  // The themed 16-colour slots, resolved to the tone the README's dark
  // background actually produces. Only these three appear in the script.
  const fixed = { '31': '#cd3131', '32': '#0dbc79', '33': '#e5e510', '90': '#767676' };
  return fixed[params[0]] ?? null;
}

function hex(rgb) {
  const m = rgb.match(/rgba?\((\d+),(\d+),(\d+)\)/);
  if (!m) return rgb;
  return '#' + [m[1], m[2], m[3]].map((v) => Number(v).toString(16).padStart(2, '0')).join('');
}

/** Split one ANSI line into {text, fill, dim, bold} runs. */
function runs(line) {
  const out = [];
  let fill = DEFAULT_FG, dim = false, bold = false;
  // eslint-disable-next-line no-control-regex
  for (const tok of line.split(/(\u001b\[[0-9;?]*[a-zA-Z])/)) {
    if (!tok) continue;
    if (tok.startsWith('\u001b[')) {
      const body = tok.slice(2, -1);
      const p = body.split(';').filter((x) => x !== '');
      for (let i = 0; i < p.length; i++) {
        if (p[i] === '0') { fill = DEFAULT_FG; dim = false; bold = false; }
        else if (p[i] === '1') bold = true;
        else if (p[i] === '2') dim = true;
        else if (p[i] === '22') { bold = false; dim = false; }
        else if (p[i] === '38' && p[i + 1] === '2') { fill = ansiColour(p.slice(i, i + 5)); i += 4; }
        else if (ansiColour([p[i]])) fill = ansiColour([p[i]]);
      }
      continue;
    }
    out.push({ text: tok, fill, dim, bold });
  }
  return out;
}

/** Escape the five XML metacharacters. */
const esc = (s) => s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
  .replace(/"/g, '&quot;').replace(/'/g, '&apos;');

/**
 * Build an SVG from rows of {text, ...} runs laid out on a grid.
 * `rows` is an array of {y, runs} in baseline order.
 */
function svg({ title, width, height, rows }) {
  const body = rows.flatMap(({ y, runs: rs }) => {
    const parts = [];
    let x = PAD;
    for (const r of rs) {
      if (!r.text) continue;
      const attrs = [
        `x="${x.toFixed(1)}"`, `y="${y}"`,
        `fill="${hex(r.fill)}"`, 'xml:space="preserve"',
      ];
      if (r.bold) attrs.push('font-weight="700"');
      if (r.dim) attrs.push('fill-opacity="0.55"');
      parts.push(`<text ${attrs.join(' ')}>${esc(r.text)}</text>`);
      x += CELL * [...r.text].length;
    }
    return parts;
  });
  return `<svg xmlns="http://www.w3.org/2000/svg" width="${width}" height="${height}" `
    + `viewBox="0 0 ${width} ${height}" font-family="${FONT}" font-size="${SIZE}" role="img">\n`
    + `<title>${esc(title)}</title>\n`
    + `<rect width="${width}" height="${height}" rx="6" fill="${BG}"/>\n`
    + body.join('\n') + '\n</svg>\n';
}

/**
 * Run the script with a payload and return its lines.
 *
 * The child env is scrubbed of everything that would make the picture depend on
 * the machine that generated it: the `ANTHROPIC_*` model vars (which override the
 * payload's model name), the auto-compact window (set explicitly), and any
 * inherited `CLAUDE_BAR`. Without this the README showed whoever last ran the
 * generator's gateway route.
 */
function render(payload, env = {}) {
  const clean = { ...process.env };
  for (const k of Object.keys(clean)) {
    if (k.startsWith('ANTHROPIC_') || k === 'CLAUDE_BAR' || k === 'CLAUDE_BAR_TRACK'
        || k === 'CLAUDE_CODE_AUTO_COMPACT_WINDOW' || k === 'COLUMNS') {
      delete clean[k];
    }
  }
  const out = execFileSync('bash', [SCRIPT], {
    input: JSON.stringify(payload),
    env: { ...clean, ...env },
    encoding: 'utf8',
    cwd: DEMO,
  });
  return out.split('\n').filter((l, i, a) => i < a.length - 1 || l !== '');
}

/**
 * A throwaway git repo for the demo pictures, so the branch and diff column
 * shows real values instead of `no git`. Rebuilt each run: same branch name,
 * same line counts, so the SVGs are byte-stable.
 *
 * It lives under the home directory because the script shortens a path to
 * `~/...` only when it is inside `$HOME` -- and `~/…` is what the pictures
 * should show, not this checkout's absolute path.
 */
const DEMO = join(homedir(), '.cache', 'claude-statusline-demo');

function setupDemoRepo() {
  rmSync(DEMO, { recursive: true, force: true });
  mkdirSync(DEMO, { recursive: true });
  const git = (...args) =>
    execFileSync('git', args, { cwd: DEMO, stdio: 'ignore', env: { ...process.env } });
  // A fixed identity and dates keep the commit hash and the SVG bytes stable.
  git('init', '-q', '-b', 'main');
  git('config', 'user.name', 'demo');
  git('config', 'user.email', 'demo@example.invalid');
  writeFileSync(join(DEMO, 'app.js'), 'x\n'.repeat(22));
  writeFileSync(join(DEMO, 'old.js'), 'z\n'.repeat(22));
  git('add', '.');
  execFileSync('git', ['commit', '-q', '-m', 'demo'], {
    cwd: DEMO, stdio: 'ignore',
    env: { ...process.env, GIT_AUTHOR_DATE: '2020-01-01T00:00:00Z',
      GIT_COMMITTER_DATE: '2020-01-01T00:00:00Z' },
  });
  // `+216/-22`, matching the README. Deleting a file supplies the deletions;
  // growing another supplies the additions. Left UNSTAGED on purpose: the script
  // measures `git diff HEAD` against the working tree, and staging would read it
  // as a clean tree.
  writeFileSync(join(DEMO, 'app.js'), 'x\n'.repeat(238));
  rmSync(join(DEMO, 'old.js'));
}

const BASE = {
  model: { display_name: 'Opus 5', id: 'claude-opus-5' },
  effort: { level: 'high' },
  thinking: { enabled: true },
  workspace: { current_dir: DEMO },
  transcript_path: '',
};

/** A payload at a given percentage of a 400k budget. */
function at(pct) {
  const budget = 400000;
  return {
    ...BASE,
    context_window: {
      context_window_size: 1000000,
      total_input_tokens: Math.round((budget * pct) / 100),
      total_output_tokens: 420,
      current_usage: { input_tokens: 3500, cache_creation_input_tokens: 0,
        cache_read_input_tokens: 160900 },
    },
    prompt_cache: { warm: true, hit_ratio: 0.99 },
  };
}

const ENV = { CLAUDE_CODE_AUTO_COMPACT_WINDOW: '400000', COLUMNS: '200' };

// --- widths.svg: line 1 as the terminal narrows ----------------------------
function widthsSvg() {
  const cols = [140, 100, 85, 70, 55];
  const rows = [];
  let widest = 0;
  cols.forEach((c) => {
    // A long gateway route, because the ladder only has steps to show when line 1
    // is wide enough to overflow. `Opus 5` fits at every width and the picture
    // would be five identical rows.
    const lines = render(at(41), {
      ...ENV,
      COLUMNS: String(c),
      ANTHROPIC_DEFAULT_OPUS_MODEL_NAME: 'moma/deepseek-latest-flash',
    });
    const r = runs(lines[0]);
    rows.push({ label: `${String(c).padStart(4)} cols`, runs: r });
    widest = Math.max(widest, [...r.map((x) => x.text).join('')].length);
  });
  const labelW = 11;
  const width = Math.round(PAD * 2 + CELL * (labelW + widest));
  const height = PAD + LINE * rows.length + 12;
  const labelled = rows.map((r, i) => ({
    y: PAD + 13 + i * LINE,
    runs: [{ text: r.label + '  ', fill: '#767c86' }, ...r.runs],
  }));
  return svg({ title: 'Line 1 as the terminal narrows', width, height, rows: labelled });
}

// --- hero.svg: both rows, mid-budget ---------------------------------------
function heroSvg() {
  const lines = render(at(41), ENV);
  const width = Math.round(PAD * 2 + CELL * Math.max(...lines.map((l) => [...l.replace(/\u001b\[[0-9;?]*[a-zA-Z]/g, '')].length)));
  const height = PAD + LINE * (lines.length - 1) + 16;
  return svg({
    title: 'Claude Code status line, 41% of a 400k budget',
    width,
    height,
    rows: lines.map((l, i) => ({ y: PAD + 13 + i * LINE, runs: runs(l) })),
  });
}

// --- bar-levels.svg: the ramp at five fill levels --------------------------
function barLevelsSvg() {
  const levels = [5, 25, 50, 75, 95];
  const rows = [];
  let widest = 0;
  levels.forEach((pct) => {
    const lines = render(at(pct), ENV);
    // the bar is the first cell of line 2
    const cell = lines[1].split(/\s{3}\u001b\[38;2;110;116;126m\u2502/)[0];
    const r = runs(cell);
    rows.push(r);
    widest = Math.max(widest, [...r.map((x) => x.text).join('')].length);
  });
  const width = Math.round(PAD * 2 + CELL * widest);
  const height = PAD + LINE * (rows.length - 1) + 16;
  return svg({
    title: 'Context bar at 5, 25, 50, 75 and 95 percent',
    width,
    height,
    rows: rows.map((r, i) => ({ y: PAD + 13 + i * LINE, runs: r })),
  });
}

// --- palettes.svg: all eight ramps at 75% ---------------------------------
function palettesSvg() {
  const names = ['sky', 'rose', 'plasma', 'aurora', 'sunset', 'neon', 'sage', 'slate'];
  const rows = [];
  let widest = 0;
  names.forEach((name) => {
    const lines = render(at(75), { ...ENV, CLAUDE_BAR: name });
    const cell = lines[1].split(/\s{3}\u001b\[38;2;110;116;126m\u2502/)[0];
    const r = runs(cell);
    // label column, so the ramps line up
    rows.push([{ text: name.padEnd(9), fill: '#767c86' }, ...r]);
    widest = Math.max(widest, 9 + [...r.map((x) => x.text).join('')].length);
  });
  const width = Math.round(PAD * 2 + CELL * widest);
  const height = PAD + LINE * (rows.length - 1) + 16;
  return svg({
    title: 'The eight palettes at 75 percent',
    width,
    height,
    rows: rows.map((r, i) => ({ y: PAD + 13 + i * LINE, runs: r })),
  });
}

// --- write or check -------------------------------------------------------
const check = process.argv.includes('--check');

// The demo repo has to exist before anything renders against it, in --check mode
// too: the pictures include the branch and diff, so a stale demo tree would
// report every asset as stale for the wrong reason.
mkdirSync(ASSETS, { recursive: true });
setupDemoRepo();

const want = {
  'hero.svg': heroSvg(),
  'widths.svg': widthsSvg(),
  'bar-levels.svg': barLevelsSvg(),
  'palettes.svg': palettesSvg(),
};

let stale = 0;
for (const [name, content] of Object.entries(want)) {
  const path = join(ASSETS, name);
  let current = null;
  try { current = readFileSync(path, 'utf8'); } catch { /* absent */ }
  if (current === content) {
    console.log(`  ok       ${name}`);
    continue;
  }
  stale++;
  if (check) {
    console.log(`  STALE    ${name}`);
  } else {
    writeFileSync(path, content);
    console.log(`  wrote    ${name}`);
  }
}
if (check && stale) {
  console.error(`\n${stale} asset(s) out of date. Run: node tools/make-assets.mjs`);
  process.exit(1);
}
