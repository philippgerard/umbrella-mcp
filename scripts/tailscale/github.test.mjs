import test from 'node:test';
import assert from 'node:assert/strict';
import { adopt, api, eligibleRun } from './github.mjs';

const REPO = 'example/service';
const BASE = 'a'.repeat(40), HEAD = 'b'.repeat(40), MERGE = 'c'.repeat(40);
const OLD = `tailscale/tailscale:v1.104.2@sha256:${'d'.repeat(64)}`;
const NEW = `tailscale/tailscale:v1.104.4@sha256:${'e'.repeat(64)}`;
const manifest = pin => `services:\n  tailscale:\n    image: ${pin}\n`;
const REQUIRED = ['application tests', 'Tailscale validation'];
const run = () => ({ path: '.github/workflows/ci.yml', repository: { full_name: REPO }, event: 'pull_request', status: 'completed', conclusion: 'success', actor: { login: 'dependabot[bot]' }, head_sha: HEAD, run_attempt: 1 });
const pr = () => ({ number: 42, user: { login: 'dependabot[bot]' }, head: { sha: HEAD, repo: { full_name: REPO } }, base: { ref: 'main', repo: { full_name: REPO } }, draft: false, state: 'open', merged: false });

function fixture(options = {}) {
  const state = { run: run(), pr: pr(), jobs: REQUIRED.map(name => ({ name, conclusion: 'success' })), current: BASE, comparison: { behind_by: 0, files: [{ filename: 'docker-compose.yml', status: 'modified' }] }, before: manifest(OLD), after: manifest(NEW), fileMode: '100644', calls: [], validations: [], dispatches: 0, merges: 0, prReads: 0, ...options };
  const call = async (path, options = {}) => {
    state.calls.push({ path, options });
    if (path === `/repos/${REPO}/actions/runs/123`) return structuredClone(state.run);
    if (path === `/repos/${REPO}/actions/runs/123/attempts/1/jobs?per_page=100`) return { jobs: structuredClone(state.jobs) };
    if (path === `/repos/${REPO}/commits/${HEAD}/pulls?per_page=100`) return [structuredClone(state.pr)];
    if (path === `/repos/${REPO}/pulls/42` && !options.method) {
      state.prReads++;
      state.beforePrRead?.(state.prReads, state);
      return structuredClone(state.pr);
    }
    if (path === `/repos/${REPO}/git/ref/heads/main`) return { object: { sha: state.current } };
    if (path === `/repos/${REPO}/compare/${BASE}...${HEAD}`) return structuredClone(state.comparison);
    if (path.startsWith(`/repos/${REPO}/contents/docker-compose.yml?ref=`)) return { type: 'file', encoding: 'base64', content: Buffer.from(path.endsWith(BASE) ? state.before : state.after).toString('base64') };
    if (path.startsWith(`/repos/${REPO}/git/trees/`)) return { tree: [{ path: 'docker-compose.yml', mode: state.fileMode }] };
    if (path === `/repos/${REPO}/pulls/42/merge`) {
      state.merges++;
      assert.equal(options.method, 'PUT');
      assert.deepEqual(options.body, { sha: HEAD, merge_method: 'squash' });
      if (state.mergeRefused) throw new Error('Merge rejected by branch protection');
      state.pr = { ...state.pr, merged: true, state: 'closed', merged_by: { login: 'github-actions[bot]' }, merge_commit_sha: MERGE };
      state.current = state.newerMainAfterMerge ?? MERGE;
      if (state.mergeTimedOut) throw new Error('Timeout after accepted merge');
      return { merged: true, sha: MERGE };
    }
    if (path === `/repos/${REPO}/actions/workflows/ci.yml/dispatches`) {
      state.dispatches++;
      assert.equal(options.method, 'POST');
      assert.deepEqual(options.body, { ref: 'main', inputs: { expected_sha: MERGE } });
      if (state.failDispatch) throw new Error('Dispatch temporarily unavailable');
      return null;
    }
    assert.fail(`Unexpected API request ${path}`);
  };
  const execute = () => adopt({ repo: REPO, runId: 123, requiredJobs: REQUIRED }, { call, validate: async (...args) => { state.validations.push(args); if (state.registryMismatch) throw new Error('Registry mismatch'); }, sleep: async () => {} });
  return { state, execute };
}

test('eligible validation requires the canonical successful workflow, bot actor and every successful job', () => {
  const jobs = REQUIRED.map(name => ({ name, conclusion: 'success' }));
  assert.equal(eligibleRun(run(), REPO, REQUIRED, jobs), true);
  for (const change of [{ path: '.github/workflows/untrusted.yml' }, { event: 'push' }, { conclusion: 'failure' }, { status: 'in_progress' }, { actor: { login: 'some-user' } }, { repository: { full_name: 'attacker/fork' } }]) {
    assert.equal(eligibleRun({ ...run(), ...change }, REPO, REQUIRED, jobs), false);
  }
  assert.equal(eligibleRun(run(), REPO, REQUIRED, [{ name: REQUIRED[0], conclusion: 'success' }, { name: REQUIRED[1], conclusion: 'skipped' }]), false);
});

test('eligible immutable image-only PR merges its exact head and explicitly dispatches merged main', async () => {
  const f = fixture();
  assert.deepEqual(await f.execute(), { adopted: true, dispatched: true, sha: MERGE });
  assert.deepEqual(f.state.validations, [[NEW, { current: true }]]);
  assert.equal(f.state.merges, 1);
  assert.equal(f.state.dispatches, 1);
});

test('skipped validation cannot authorize merge or registry execution', async () => {
  const f = fixture({ jobs: REQUIRED.map(name => ({ name, conclusion: 'skipped' })) });
  assert.equal((await f.execute()).adopted, false);
  assert.equal(f.state.merges, 0);
  assert.equal(f.state.validations.length, 0);
});

for (const [description, alter] of [
  ['fork head', value => { value.head.repo.full_name = 'attacker/fork'; }],
  ['stale successful run', value => { value.head.sha = 'f'.repeat(40); }],
  ['human author', value => { value.user.login = 'human'; }],
  ['non-main target', value => { value.base.ref = 'production'; }],
  ['draft PR', value => { value.draft = true; }],
]) {
  test(`automatic adoption rejects ${description}`, async () => {
    const f = fixture(); alter(f.state.pr);
    assert.equal((await f.execute()).adopted, false);
    assert.equal(f.state.merges, 0);
  });
}

for (const [description, change] of [
  ['extra files', { comparison: { behind_by: 0, files: [{ filename: 'docker-compose.yml', status: 'modified' }, { filename: 'app.mjs', status: 'modified' }] } }],
  ['stale base', { comparison: { behind_by: 1, files: [{ filename: 'docker-compose.yml', status: 'modified' }] } }],
  ['renamed manifest', { comparison: { behind_by: 0, files: [{ filename: 'docker-compose.yml', status: 'modified', previous_filename: 'other.yml' }] } }],
  ['unrelated Compose setting', { after: manifest(NEW) + '    privileged: true\n' }],
]) {
  test(`automatic adoption refuses ${description}`, async () => {
    const f = fixture(change);
    assert.equal((await f.execute()).adopted, false);
    assert.equal(f.state.merges, 0);
  });
}

test('registry mismatch and symlink manifest cannot be merged', async () => {
  for (const options of [{ registryMismatch: true }, { fileMode: '120000' }]) {
    const f = fixture(options);
    await assert.rejects(f.execute());
    assert.equal(f.state.merges, 0);
  }
});

test('head movement after candidate validation stops the merge', async () => {
  const f = fixture({ beforePrRead: (count, state) => { if (count === 2) state.pr.head.sha = 'f'.repeat(40); } });
  assert.equal((await f.execute()).adopted, false);
  assert.equal(f.state.merges, 0);
});

test('main movement after candidate validation stops the merge', async () => {
  const f = fixture({ beforePrRead: (count, state) => { if (count === 2) state.current = 'f'.repeat(40); } });
  assert.equal((await f.execute()).adopted, false);
  assert.equal(f.state.merges, 0);
});

test('a PR retargeted after validation cannot be merged into another branch', async () => {
  const f = fixture({ beforePrRead: (count, state) => { if (count === 2) state.pr.base.ref = 'production'; } });
  assert.equal((await f.execute()).adopted, false);
  assert.equal(f.state.merges, 0);
});

test('branch-protection refusal is surfaced without dispatch or repeated merge', async () => {
  const f = fixture({ mergeRefused: true });
  await assert.rejects(f.execute(), /branch protection/);
  assert.equal(f.state.merges, 1);
  assert.equal(f.state.dispatches, 0);
});

test('accepted merge with a lost response is reconciled and never merged twice', async () => {
  const f = fixture({ mergeTimedOut: true });
  assert.equal((await f.execute()).dispatched, true);
  assert.equal(f.state.merges, 1);
  assert.equal(f.state.dispatches, 1);
});

test('a dispatch failure is recoverable on rerun without another merge', async () => {
  const f = fixture({ failDispatch: true });
  await assert.rejects(f.execute(), /Dispatch temporarily unavailable/);
  assert.equal(f.state.merges, 1);
  assert.equal(f.state.dispatches, 3);
  f.state.failDispatch = false;
  assert.equal((await f.execute()).dispatched, true);
  assert.equal(f.state.merges, 1);
  assert.equal(f.state.dispatches, 4);
});

test('newer main after merge prevents dispatching a stale expected revision', async () => {
  const f = fixture({ newerMainAfterMerge: 'f'.repeat(40) });
  const result = await f.execute();
  assert.equal(result.adopted, true);
  assert.equal(result.dispatched, false);
  assert.equal(f.state.dispatches, 0);
});

test('GitHub dispatch accepts both documented response formats and does not leak authorization on errors', async () => {
  for (const status of [200, 204]) {
    const result = await api(`/repos/${REPO}/actions/workflows/ci.yml/dispatches`, { token: 'private-token', method: 'POST', body: { ref: 'main' }, request: async (url, options) => {
      assert.equal(options.headers.authorization, 'Bearer private-token');
      assert.equal(new URL(url).origin, 'https://api.github.com');
      return { ok: true, status, json: async () => ({ workflow_run_id: 123 }) };
    } });
    assert.deepEqual(result, status === 204 ? null : { workflow_run_id: 123 });
  }
  await assert.rejects(api('/example', { token: 'private-token', request: async () => ({ ok: false, status: 403 }) }), error => error.message === 'GitHub request failed (403)');
});
