import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, rmSync, mkdirSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';

const yaml = readFileSync(new URL('../.github/workflows/factory-ci-heal.yml', import.meta.url), 'utf8');

// Extract a step's `run: |` block by step name (occurrence-th counted — the
// two jobs share step names), dedented to top level, ready for spawnSync.
function step(name, occurrence = 1) {
  const needle = `- name: '${name}'`;
  let at = -1;
  for (let i = 0; i < occurrence; i++) {
    at = yaml.indexOf(needle, at + 1);
    assert.ok(at > 0, `step not found: ${name} #${occurrence}`);
  }
  const runAt = yaml.indexOf('run: |', at);
  assert.ok(runAt > at, `${name}: run block`);
  const body = [];
  for (const line of yaml.slice(runAt + 6).split('\n').slice(1)) {
    if (line.trim() === '') { body.push(''); continue; }
    if (/^ {10}/.test(line)) body.push(line.slice(10));
    else break;
  }
  return body.join('\n');
}

const GATE = step('Config gate: ciHeal.enabled (default off)');
const GATE2 = step('Config gate: ciHeal.enabled (default off)', 2);
const PARAMS = step('Config params: monitored / exclude / branch (defaults from env)');
const DRYRUN = step('dryRun + machineAuthor (dryRun default true — the kit ships safe)');

// Structural: the gate is the FIRST step after checkout in BOTH jobs, and
// the file carries no schedule trigger (it can never self-fire).
test('gate is the first meaningful step in both jobs; trigger is dispatch-only', () => {
  for (const job of ['heal', 'analyst']) {
    const section = yaml.slice(yaml.indexOf(`\n  ${job}:\n`));
    const steps = section.slice(section.indexOf('\n    steps:\n')).split(/\n {6}- /);
    assert.match(steps[1], /name: Checkout/, `${job}: first step is checkout`);
    assert.match(steps[2], /name: 'Config gate: ciHeal\.enabled/, `${job}: gate is step 2`);
  }
  assert.doesNotMatch(yaml, /^ {2,6}schedule:/m, 'no schedule trigger');
  assert.match(yaml, /^on:\n  workflow_dispatch: \{\}/m);
});

const withRepo = (configJs, fn) => {
  const dir = mkdtempSync(join(tmpdir(), 'ci-heal-gate-'));
  mkdirSync(join(dir, '.dmtools'), { recursive: true });
  if (configJs !== null) writeFileSync(join(dir, '.dmtools/config.js'), configJs);
  const out = join(dir, 'job-output');
  const run = (script, extraEnv = {}) => spawnSync('bash', ['-e', '-c', script], {
    cwd: dir,
    encoding: 'utf8',
    env: { ...process.env, GITHUB_OUTPUT: out, ...extraEnv },
  });
  try { fn({ run, out }); } finally { rmSync(dir, { recursive: true, force: true }); }
};

const readOut = (out) => readFileSync(out, 'utf8').split('\n').filter(Boolean);

test('absent config file → gate is a green no-op (exit 0, enabled=false)', () => {
  withRepo(null, ({ run, out }) => {
    const r = run(GATE);
    assert.equal(r.status, 0, r.stderr);
    assert.deepEqual(readOut(out), ['enabled=false']);
    assert.match(r.stdout, /disabled for this repo/);
  });
});

test('config without a ciHeal block → gate is a green no-op (exit 0, enabled=false)', () => {
  withRepo("module.exports = { sm: { runners: {} }, machineAuthor: 'ai-bot' };\n", ({ run, out }) => {
    const r = run(GATE);
    assert.equal(r.status, 0, r.stderr);
    assert.deepEqual(readOut(out), ['enabled=false']);
  });
});

test('ciHeal.enabled true (both block shapes) → gate turns on', () => {
  const multiline = "module.exports = {\n  ciHeal: {\n    enabled: true,\n    dryRun: true,\n  },\n};\n";
  const singleLine = "module.exports = { ciHeal: { enabled: true, dryRun: true } };\n";
  for (const cfg of [multiline, singleLine]) {
    withRepo(cfg, ({ run, out }) => {
      const r = run(GATE);
      assert.equal(r.status, 0, r.stderr);
      assert.deepEqual(readOut(out), ['enabled=true']);
    });
  }
});

test('fail closed: false, quoted, commented-out, misspelled, wrong case → off', () => {
  const cases = [
    "module.exports = { ciHeal: { enabled: false } };\n",
    "module.exports = { ciHeal: { enabled: 'true' } };\n",
    "module.exports = { ciHeal: { enabled: True } };\n",
    "module.exports = { ciHealX: { enabled: true } };\n",
    "module.exports = { ciHeal: { enabledX: true } };\n",
    "module.exports = {};\n// module.exports = { ciHeal: { enabled: true } };\n",
  ];
  for (const cfg of cases) {
    withRepo(cfg, ({ run, out }) => {
      const r = run(GATE);
      assert.equal(r.status, 0, `${JSON.stringify(cfg)}: ${r.stderr}`);
      assert.deepEqual(readOut(out), ['enabled=false'], JSON.stringify(cfg));
    });
  }
  // the second job's gate carries the same fail-closed contract
  withRepo(null, ({ run, out }) => {
    const r = run(GATE2);
    assert.equal(r.status, 0, r.stderr);
    assert.deepEqual(readOut(out), ['enabled=false']);
  });
});

test('dryRun defaults to true; explicit false is honored; enforcement needs machineAuthor', () => {
  // dryRun absent, machineAuthor absent → dry tick, warning only, exit 0
  withRepo("module.exports = { ciHeal: { enabled: true } };\n", ({ run, out }) => {
    const r = run(DRYRUN);
    assert.equal(r.status, 0, r.stderr);
    assert.deepEqual(readOut(out), ['dry_run=true', 'machine_author=']);
    assert.match(r.stdout, /::warning::.*machineAuthor/);
  });
  // dryRun absent but machineAuthor present → dry tick, no warning
  withRepo("module.exports = { machineAuthor: 'ai-bot', ciHeal: { enabled: true } };\n", ({ run, out }) => {
    const r = run(DRYRUN);
    assert.equal(r.status, 0, r.stderr);
    assert.deepEqual(readOut(out), ['dry_run=true', 'machine_author=ai-bot']);
  });
  // dryRun: false (single- and multi-line shapes) → enforcement…
  for (const cfg of [
    "module.exports = { ciHeal: { enabled: true, dryRun: false }, machineAuthor: 'ai-bot' };\n",
    "module.exports = { ciHeal: {\n  enabled: true,\n  dryRun: false,\n}, machineAuthor: 'ai-bot' };\n",
  ]) {
    withRepo(cfg, ({ run, out }) => {
      const r = run(DRYRUN);
      assert.equal(r.status, 0, r.stderr);
      assert.deepEqual(readOut(out), ['dry_run=false', 'machine_author=ai-bot']);
    });
  }
  // …but dryRun: false without a machine identity refuses LOUDLY (real
  // filing would mis-attribute) — the token-burn loud-failure parity.
  withRepo("module.exports = { ciHeal: { enabled: true, dryRun: false } };\n", ({ run }) => {
    const r = run(DRYRUN);
    assert.equal(r.status, 1);
    assert.match(r.stdout, /::error::.*machineAuthor/);
  });
  // commented-out dryRun: false never reaches the extractor (fail toward dry)
  withRepo("module.exports = { ciHeal: { enabled: true }, machineAuthor: 'ai-bot' };\n// dryRun: false\n", ({ run, out }) => {
    const r = run(DRYRUN);
    assert.equal(r.status, 0, r.stderr);
    assert.deepEqual(readOut(out), ['dry_run=true', 'machine_author=ai-bot']);
  });
});

test('config knobs: monitored allow-list (both array shapes), branch and exclude overrides, env defaults', () => {
  const env = { HEAL_EXCLUDE_MONITORED: 'system-lane.yml', MONITORED_BRANCH: 'main' };
  const parse = (out) => Object.fromEntries(readOut(out).map((l) => l.split('=')));
  // no knobs → env defaults (exclude = the workflow's system-lane set)
  withRepo("module.exports = { ciHeal: { enabled: true } };\n", ({ run, out }) => {
    const r = run(PARAMS, env);
    assert.equal(r.status, 0, r.stderr);
    const o = parse(out);
    assert.equal(o.monitored, '');
    assert.equal(o.exclude, 'system-lane.yml');
    assert.equal(o.branch, 'main');
  });
  // single-line array allow-list + branch override
  withRepo("module.exports = { ciHeal: { enabled: true, monitored: ['quality.yml', 'docs.yml'], branch: 'master' } };\n", ({ run, out }) => {
    const r = run(PARAMS, env);
    assert.equal(r.status, 0, r.stderr);
    const o = parse(out);
    assert.equal(o.monitored, 'quality.yml docs.yml');
    assert.equal(o.branch, 'master');
    assert.equal(o.exclude, 'system-lane.yml');
  });
  // multi-line array + exclude override
  withRepo("module.exports = { ciHeal: {\n  enabled: true,\n  monitored: [\n    'quality.yml',\n    'pages.yml',\n  ],\n  exclude: ['noise.yml'],\n} };\n", ({ run, out }) => {
    const r = run(PARAMS, env);
    assert.equal(r.status, 0, r.stderr);
    const o = parse(out);
    assert.equal(o.monitored, 'quality.yml pages.yml');
    assert.equal(o.exclude, 'noise.yml');
  });
  // the workflow's default exclude set is non-empty (system lanes) and the
  // default branch contract stays 'main'
  const excludeDefault = yaml.match(/HEAL_EXCLUDE_MONITORED: '([^']+)'/)[1];
  assert.ok(excludeDefault.split(' ').length >= 5, 'system-lane exclude set present');
  assert.match(excludeDefault, /factory-ci-heal\.yml/, 'the lane excludes itself');
  assert.match(yaml, /MONITORED_BRANCH: 'main'/);
});

test('analyst runs ci_analyst via registry ref (no zips, no versions, no runner json)', () => {
  const runStep = [...yaml.matchAll(/dmtools run ([^\s\\]+)/g)].map((m) => m[1]);
  assert.deepEqual(runStep, ['ci_analyst@latest']);
  assert.match(yaml, /DMTOOLS_PACK_REGISTRY="https:\/\/github\.com\/IstiN\/dmtools-agents\/releases\/download\/\$\{AGENTS_TAG\}"/);
  assert.match(yaml, /AGENTS_VERSION: \$\{\{ vars\.AGENTS_VERSION \|\| 'latest' \}\}/);
  // machineAuthor/targetRepository semantics preserved from the ci-heal source
  assert.match(yaml, /\\"machineAuthor\\":\\"\$MA\\",\\"targetRepository\\":\\"\$GITHUB_REPOSITORY\\"/);
});
