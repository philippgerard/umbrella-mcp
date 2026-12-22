import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, writeFileSync, existsSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { execFileSync } from 'node:child_process';
import { scheduleScript, waitDeployment, maintenance, deploy, audit, target, dokploy } from './ci.mjs';
import { promote } from './github.mjs';

function environment(t, values) {
  const saved = Object.fromEntries(Object.keys(values).map(key => [key, process.env[key]]));
  Object.assign(process.env, values);
  t.after(() => { for (const [key, value] of Object.entries(saved)) { if (value === undefined) delete process.env[key]; else process.env[key] = value; } });
}

test('generated maintenance script executes its JSON payload without shell interpolation', t => {
  const dir = mkdtempSync(join(tmpdir(), 'tailscale-script-test-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  // Substitute only the host-lock commands; the generated Bash and Node program
  // actually execute, without touching the real Dokploy filesystem.
  writeFileSync(join(dir, 'install'), '#!/bin/sh\nexit 0\n', { mode: 0o755 });
  writeFileSync(join(dir, 'flock'), '#!/bin/sh\nshift 5\nexec "$@"\n', { mode: 0o755 });
  const marker = join(dir, 'unexpected-shell-effect');
  const payload = { owner: `test'; touch ${marker}; #`, value: '$(echo unexpected)\nline two', mode: 'audit' };
  const source = "console.log(Buffer.from(process.env.TAILSCALE_MAINTENANCE_PAYLOAD, 'base64').toString());";
  const script = scheduleScript(source, payload);
  const result = execFileSync('/bin/bash', ['-s'], { input: script, encoding: 'utf8', env: { ...process.env, PATH: `${dir}:${join(process.execPath, '..')}:${process.env.PATH}` } });
  assert.deepEqual(JSON.parse(result), payload);
  assert.equal(existsSync(marker), false);
});

test('host lock contention returns an owned busy receipt without running maintenance', t => {
  const dir = mkdtempSync(join(tmpdir(), 'tailscale-script-test-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  writeFileSync(join(dir, 'install'), '#!/bin/sh\nexit 0\n', { mode: 0o755 });
  writeFileSync(join(dir, 'flock'), '#!/bin/sh\nexit 75\n', { mode: 0o755 });
  const payload = { owner: "test'owner", mode: 'plan', sha: 'a'.repeat(40) };
  const result = execFileSync('/bin/bash', ['-s'], { input: scheduleScript('process.exit(9);', payload), encoding: 'utf8', env: { ...process.env, PATH: `${dir}:${process.env.PATH}` } });
  assert.deepEqual(JSON.parse(result.trim().slice('TAILSCALE_RESULT='.length)), { busy: true, ...payload });
});

test('host maintenance failures keep their exit status and are not reported busy', t => {
  const dir = mkdtempSync(join(tmpdir(), 'tailscale-script-test-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  writeFileSync(join(dir, 'install'), '#!/bin/sh\nexit 0\n', { mode: 0o755 });
  writeFileSync(join(dir, 'flock'), '#!/bin/sh\nshift 5\nexec "$@"\n', { mode: 0o755 });
  const script = scheduleScript("console.error('TAILSCALE_FAILURE=synthetic'); process.exitCode = 1;", { owner: 'test', mode: 'plan' });
  assert.throws(() => execFileSync('/bin/bash', ['-s'], { input: script, encoding: 'utf8', stdio: 'pipe', env: { ...process.env, PATH: `${dir}:${join(process.execPath, '..')}:${process.env.PATH}` } }), error => error.status === 1 && !error.stdout.includes('TAILSCALE_RESULT='));
});

test('deployment wait ignores old receipts and waits for a new matching terminal success', async () => {
  let read = 0, waits = 0;
  const result = await waitDeployment(async () => [{ deploymentId: 'old', title: 'expected', status: 'done' }, { deploymentId: 'new', title: 'expected', status: ++read > 1 ? 'done' : 'running' }], new Set(['old']), item => item.title === 'expected', { sleep: async () => { waits++; }, attempts: 3 });
  assert.equal(result.deploymentId, 'new');
  assert.equal(waits, 1);
});

test('ambiguous, failed and missing deployment results never count as success', async () => {
  const options = { sleep: async () => {}, attempts: 2 };
  await assert.rejects(waitDeployment(async () => [{ deploymentId: 'a', status: 'done' }, { deploymentId: 'b', status: 'done' }], new Set(), () => true, options), /Ambiguous/);
  await assert.rejects(waitDeployment(async () => [{ deploymentId: 'a', status: 'error' }], new Set(), () => true, options), /Deployment failed/);
  await assert.rejects(waitDeployment(async () => [], new Set(), () => true, options), /outcome remains unknown/);
});

test('deployment wait keeps the observed ID after Dokploy rewrites commit metadata', async () => {
  let read = 0;
  const result = await waitDeployment(async () => [{ deploymentId: 'owned', title: ++read === 1 ? 'request title' : 'Git commit subject', status: read === 1 ? 'running' : 'done' }], new Set(), item => item.title === 'request title', { sleep: async () => {}, attempts: 2 });
  assert.equal(result.deploymentId, 'owned');
  assert.equal(read, 2);
});

test('an accepted receipt ID binds renamed results and cannot be replaced or reused', async () => {
  const options = { deploymentId: 'owned', sleep: async () => {}, attempts: 2 };
  assert.equal((await waitDeployment(async () => [{ deploymentId: 'owned', status: 'done' }], new Set(), () => false, options)).deploymentId, 'owned');
  await assert.rejects(waitDeployment(async () => [{ deploymentId: 'other', status: 'done' }], new Set(), () => true, options), /receipt changed/);
  await assert.rejects(waitDeployment(async () => [], new Set(['owned']), () => true, options), /old receipt/);
});

const SHA = 'a'.repeat(40), NEXT = 'b'.repeat(40), BASELINE = 'f'.repeat(40);
const BRANCH = 'dokploy-validated';
// Simulates the GitHub refs and workflow-run listings used by deployment and audit.
function github({ main = SHA, validated = BASELINE, runs = [], update } = {}) {
  const state = { main, validated, runs, updates: [] };
  const call = async (path, options = {}) => {
    if (path === '/repos/example/service/git/ref/heads/main') return { object: { sha: state.main } };
    if (path === `/repos/example/service/git/ref/heads/${BRANCH}`) return { object: { sha: state.validated } };
    if (path === `/repos/example/service/git/refs/heads/${BRANCH}`) {
      assert.deepEqual(options, { method: 'PATCH', body: { sha: options.body.sha, force: false } });
      state.updates.push(options.body.sha);
      if (update) return update(options.body.sha, state);
      state.validated = options.body.sha; return {};
    }
    if (path.startsWith('/repos/example/service/actions/workflows/ci.yml/runs?head_sha=')) return { workflow_runs: state.runs.filter(run => path.includes(run.head_sha)) };
    assert.fail(`Unexpected GitHub request ${path}`);
  };
  return { state, call };
}
// Simulates both owned Dokploy maintenance schedules. Each manual run executes the
// payload uploaded to that schedule and answers with the scripted host receipt.
function schedules(t, { audit = 'audit-schedule', respond = () => ({ healthy: true }), runManually } = {}) {
  environment(t, { DOKPLOY_TAILSCALE_SCHEDULE_ID: 'deploy-schedule', DOKPLOY_TAILSCALE_AUDIT_SCHEDULE_ID: audit, DOKPLOY_COMPOSE_ID: 'compose-target', GITHUB_REPOSITORY: 'example/service' });
  const owned = { 'deploy-schedule': 'tailscale-lifecycle-v1', 'audit-schedule': 'tailscale-audit-v1' };
  const state = { runs: {}, scripts: {}, updates: [], executed: [], receipts: {}, sleeps: 0 };
  const call = async (path, body) => {
    if (path === 'schedule.one') return { name: 'maintenance', description: owned[body.scheduleId], scheduleType: 'dokploy-server', enabled: false, cronExpression: '0 0 1 1 *' };
    if (path === 'schedule.update') { assert.equal(body.enabled, false); state.updates.push(body.scheduleId); state.scripts[body.scheduleId] = body.script; return {}; }
    if (path === 'deployment.allByType') return structuredClone(state.runs[body.id] ?? []);
    if (path === 'deployment.allByCompose') return [];
    if (path === 'schedule.runManually') {
      const payload = JSON.parse(Buffer.from(/TAILSCALE_MAINTENANCE_PAYLOAD='([^']+)'/.exec(state.scripts[body.scheduleId])[1], 'base64'));
      state.executed.push([body.scheduleId, payload.mode]);
      const run = { deploymentId: `run-${state.executed.length}`, status: 'done' };
      state.receipts[run.deploymentId] = { ...respond(payload, state), owner: payload.owner, mode: payload.mode, sha: payload.sha };
      (state.runs[body.scheduleId] ??= []).push(run);
      return runManually?.(run);
    }
    if (path === 'deployment.readLogs') return `TAILSCALE_RESULT=${JSON.stringify(state.receipts[body.deploymentId])}\n`;
    assert.fail(`Unexpected API operation ${path}`);
  };
  return { state, call, sleep: async () => { state.sleeps++; } };
}

test('maintenance reconciles an accepted request timeout without executing it twice', async t => {
  const f = schedules(t, { runManually: () => { throw new Error('Gateway timeout after accepting execution'); } });
  assert.deepEqual(await maintenance('deploy', 'plan', { owner: 'test', sha: SHA }, f), { healthy: true, owner: 'test', mode: 'plan', sha: SHA });
  assert.deepEqual(f.state.executed, [['deploy-schedule', 'plan']]);
});

test('maintenance rejects a terminal receipt belonging to another request', async t => {
  const f = schedules(t);
  const call = async (path, body) => path === 'deployment.readLogs' ? `TAILSCALE_RESULT={"healthy":true,"owner":"someone-else","mode":"plan","sha":"${SHA}"}\n` : f.call(path, body);
  await assert.rejects(maintenance('deploy', 'plan', { owner: 'test', sha: SHA }, { call }), /different request/);
});

test('maintenance refuses to repurpose an enabled or unrelated schedule', async t => {
  environment(t, { DOKPLOY_TAILSCALE_SCHEDULE_ID: 'existing-schedule' });
  for (const schedule of [{ enabled: true, description: 'tailscale-lifecycle-v1', scheduleType: 'dokploy-server' }, { enabled: false, description: 'unrelated job', scheduleType: 'dokploy-server' }, { enabled: false, description: 'tailscale-audit-v1', scheduleType: 'dokploy-server' }]) {
    const calls = [];
    await assert.rejects(maintenance('deploy', 'apply', {}, { call: async path => { calls.push(path); return schedule; } }), /owned disabled lifecycle job/);
    assert.deepEqual(calls, ['schedule.one']);
  }
});

test('audit and its release use only the audit schedule while deployment uses only its own', async t => {
  const f = schedules(t, { respond: payload => payload.mode === 'plan' ? { route: 'verify' } : { healthy: true } });
  const gh = github();
  assert.equal((await audit({ owner: 'audit-run', sha: SHA }, { call: f.call, github: gh.call })).healthy, true);
  assert.equal((await deploy({ owner: 'deploy-run', sha: SHA, deploymentBranch: BRANCH }, { call: f.call, github: gh.call })).healthy, true);
  assert.deepEqual(f.state.executed, [['audit-schedule', 'audit'], ['audit-schedule', 'release'], ['deploy-schedule', 'plan'], ['deploy-schedule', 'verify'], ['deploy-schedule', 'release']]);
  assert.deepEqual(f.state.updates, f.state.executed.map(([id]) => id));
});

test('an audit configured with the deployment schedule is refused before overwriting it', async t => {
  const f = schedules(t, { audit: 'deploy-schedule' });
  await assert.rejects(audit({ owner: 'audit-run', sha: SHA }, { call: f.call, github: github().call }), /owned disabled lifecycle job/);
  assert.deepEqual(f.state.updates, []);
});

test('a schedule still running an earlier operation is never overwritten', async t => {
  const f = schedules(t);
  f.state.runs['deploy-schedule'] = [{ deploymentId: 'orphan', status: 'running' }];
  await assert.rejects(maintenance('deploy', 'plan', { owner: 'test', sha: SHA }, f), /still running an earlier operation/);
  assert.deepEqual(f.state.updates, []);
  assert.deepEqual(f.state.executed, []);
});

test('owned busy receipts queue the same request until the host lease is free', async t => {
  const f = schedules(t, { respond: (payload, state) => state.executed.length < 3 ? { busy: true } : { route: 'sidecar' } });
  assert.equal((await maintenance('deploy', 'plan', { owner: 'test', sha: SHA }, f)).route, 'sidecar');
  assert.equal(f.state.executed.length, 3);
  assert.equal(f.state.sleeps, 2);
  assert.deepEqual(f.state.updates, ['deploy-schedule']);
});

test('busy queuing is bounded', async t => {
  const f = schedules(t, { respond: () => ({ busy: true }) });
  await assert.rejects(maintenance('deploy', 'plan', { owner: 'test', sha: SHA }, { ...f, attempts: 3 }), /stayed busy; this request changed nothing/);
  assert.equal(f.state.executed.length, 3);
});

test('a failed host run is never replayed as busy', async t => {
  const f = schedules(t, { runManually: run => { run.status = 'error'; } });
  await assert.rejects(maintenance('deploy', 'apply', { owner: 'test', sha: SHA }, f), /Deployment failed/);
  assert.equal(f.state.executed.length, 1);
});

test('a busy receipt owned by another request is never replayed', async t => {
  const f = schedules(t);
  const call = async (path, body) => path === 'deployment.readLogs' ? `TAILSCALE_RESULT={"busy":true,"owner":"someone-else","mode":"apply","sha":"${SHA}"}\n` : f.call(path, body);
  await assert.rejects(maintenance('deploy', 'apply', { owner: 'test', sha: SHA }, { call, sleep: f.sleep }), /different request/);
  assert.equal(f.state.executed.length, 1);
});

test('a request superseded while queued is skipped before its next attempt', async t => {
  const f = schedules(t, { respond: () => ({ busy: true }) });
  const gh = github();
  const result = await maintenance('deploy', 'apply', { owner: 'test', sha: SHA }, { ...f, guard: async () => { if (f.state.executed.length) gh.state.main = NEXT; return gh.state.main === SHA ? null : { skipped: true }; } });
  assert.deepEqual(result, { skipped: true });
  assert.equal(f.state.executed.length, 1);
});

test('an audit made obsolete while queued is neutral, but a current drift failure is reported', async t => {
  environment(t, { GITHUB_REPOSITORY: 'example/service' });
  const gh = github(), modes = [];
  const host = async mode => { modes.push(mode); if (mode === 'audit') { gh.state.main = NEXT; throw new Error('Desired source has not completed a verified deployment'); } };
  assert.equal((await audit({ sha: SHA }, { github: gh.call, host })).skipped, true);
  assert.deepEqual(modes, ['audit', 'release']);
  const unchanged = github();
  await assert.rejects(audit({ sha: SHA }, { github: unchanged.call, host: async mode => { if (mode === 'audit') throw new Error('Runtime differs from verified deployment'); } }), /Runtime differs/);
});

test('audits defer only to recent pending push or dispatch CI for the same revision', async t => {
  environment(t, { GITHUB_REPOSITORY: 'example/service' });
  const started = minutes => new Date(Date.now() - minutes * 60_000).toISOString();
  const cases = [
    ['pending push', { event: 'push', status: 'in_progress', run_started_at: started(10) }, true],
    ['queued dispatch', { event: 'workflow_dispatch', status: 'queued', run_started_at: started(1) }, true],
    ['not-yet-started dispatch', { event: 'workflow_dispatch', status: 'queued', run_started_at: null, created_at: started(1) }, true],
    ['unbounded missing timestamp', { event: 'push', status: 'queued' }, false],
    ['future timestamp', { event: 'push', status: 'queued', created_at: started(-10) }, false],
    ['failed rollout', { event: 'push', status: 'completed', conclusion: 'failure', run_started_at: started(5) }, false],
    ['expired rollout', { event: 'workflow_dispatch', status: 'in_progress', run_started_at: started(61) }, false],
    ['scheduled audit itself', { event: 'schedule', status: 'in_progress', run_started_at: started(0) }, false],
    ['another revision', { event: 'push', status: 'in_progress', run_started_at: started(5), head_sha: NEXT }, false],
  ];
  for (const [name, run, deferred] of cases) {
    const modes = [];
    const result = await audit({ sha: SHA }, { github: github({ runs: [{ head_sha: SHA, ...run }] }).call, host: async mode => { modes.push(mode); return { healthy: true }; } });
    assert.equal(result.deferred === true, deferred, name);
    assert.deepEqual(modes, deferred ? [] : ['audit', 'release'], name);
  }
});

test('a superseded audit is a neutral skip that never contacts the host', async t => {
  const modes = [];
  const result = await audit({ sha: SHA }, { current: async () => 'b'.repeat(40), host: async mode => { modes.push(mode); } });
  assert.equal(result.skipped, true);
  assert.deepEqual(modes, []);
});

test('sidecar route promotes the validated revision, never deploys the application and always releases', async t => {
  environment(t, { DOKPLOY_COMPOSE_ID: 'compose-target', GITHUB_REPOSITORY: 'example/service' });
  const events = [], apiCalls = [];
  const gh = github({ update: (sha, state) => { events.push('promote'); state.validated = sha; return {}; } });
  const result = await deploy({ sha: SHA, owner: 'test', deploymentBranch: BRANCH }, {
    github: gh.call,
    call: async path => { apiCalls.push(path); assert.equal(path, 'deployment.allByCompose'); return []; },
    host: async mode => { events.push(mode); return mode === 'plan' ? { route: 'sidecar' } : { healthy: true }; },
  });
  assert.equal(result.healthy, true);
  assert.deepEqual(events, ['plan', 'promote', 'apply', 'release']);
  assert.equal(gh.state.validated, SHA);
  assert.equal(apiCalls.includes('compose.deploy'), false);
});

test('full route reconciles an accepted timeout after Dokploy has replaced the request title with commit metadata', async t => {
  environment(t, { DOKPLOY_COMPOSE_ID: 'compose-target', GITHUB_REPOSITORY: 'example/service' });
  const modes = [], gh = github(); let started = null, deployments = 0;
  const result = await deploy({ sha: SHA, owner: 'test', deploymentBranch: BRANCH }, {
    github: gh.call,
    call: async (path, body) => {
      if (path === 'deployment.allByCompose') return started ? [{ deploymentId: 'new-deploy', status: 'done', title: 'Git commit subject', description: `Commit: ${SHA}` }] : [];
      assert.equal(path, 'compose.deploy'); assert.equal(gh.state.validated, SHA); deployments++; started = body;
      throw new Error('Accepted request response lost');
    },
    host: async mode => { modes.push(mode); return mode === 'plan' ? { route: 'full' } : { healthy: true }; },
  });
  assert.equal(result.healthy, true);
  assert.equal(deployments, 1);
  assert.deepEqual(modes, ['plan', 'record', 'release']);
});

test('renamed failures and ambiguous commit receipts never record a verified deployment', async t => {
  environment(t, { DOKPLOY_COMPOSE_ID: 'compose-target', GITHUB_REPOSITORY: 'example/service' });
  for (const [receipts, error] of [
    [[{ deploymentId: 'new', status: 'error', description: `Commit: ${SHA}` }], /Deployment failed/],
    [[{ deploymentId: 'one', status: 'done', description: `Commit: ${SHA}` }, { deploymentId: 'two', status: 'done', description: `Commit: ${SHA}` }], /Ambiguous/],
  ]) {
    const modes = []; let started = false;
    await assert.rejects(deploy({ sha: SHA, owner: 'test', deploymentBranch: BRANCH }, {
      github: github().call,
      call: async path => {
        if (path === 'deployment.allByCompose') return started ? receipts : [];
        assert.equal(path, 'compose.deploy'); started = true; return { success: true, message: 'Deployment queued', composeId: 'compose-target' };
      },
      host: async mode => { modes.push(mode); return mode === 'plan' ? { route: 'full' } : {}; },
    }), error);
    assert.deepEqual(modes, ['plan', 'release']);
  }
});

test('main advancing during a deployment keeps the promoted branch on the deployed revision until the next job', async t => {
  environment(t, { DOKPLOY_COMPOSE_ID: 'compose-target', GITHUB_REPOSITORY: 'example/service' });
  const gh = github(), modes = [], deployments = [];
  const options = {
    github: gh.call,
    call: async (path, body) => {
      if (path === 'deployment.allByCompose') return deployments.map(title => ({ deploymentId: title, title, status: 'done' }));
      deployments.push(body.title); gh.state.main = NEXT; return {};
    },
    host: async mode => { modes.push(mode); return mode === 'plan' ? { route: 'full' } : { healthy: true }; },
  };
  assert.equal((await deploy({ sha: SHA, owner: 'first', deploymentBranch: BRANCH }, options)).healthy, true);
  assert.deepEqual(modes, ['plan', 'record', 'release']);
  assert.equal(gh.state.validated, SHA);
  assert.equal((await deploy({ sha: NEXT, owner: 'second', deploymentBranch: BRANCH }, options)).healthy, true);
  assert.deepEqual(gh.state.updates, [SHA, NEXT]);
});

test('an active application deployment, stale revision or refused promotion prevents mutation', async t => {
  environment(t, { DOKPLOY_COMPOSE_ID: 'compose-target', GITHUB_REPOSITORY: 'example/service' });
  const payload = { sha: SHA, deploymentBranch: BRANCH };
  const modes = [], calls = [];
  const gh = github();
  await assert.rejects(deploy(payload, { github: gh.call, call: async () => [{ status: 'running' }], host: async mode => { modes.push(mode); } }), /Another application deployment/);
  assert.deepEqual(modes, []);
  gh.state.main = NEXT;
  assert.equal((await deploy(payload, { github: gh.call, call: async path => { calls.push(path); return []; }, host: async mode => { modes.push(mode); } })).skipped, true);
  assert.deepEqual(modes, []);
  gh.state.main = SHA;
  const result = await deploy(payload, { github: gh.call, call: async path => { calls.push(path); return []; }, host: async mode => { modes.push(mode); if (mode === 'plan') gh.state.main = NEXT; return { route: 'sidecar' }; } });
  assert.equal(result.skipped, true);
  assert.deepEqual(modes, ['plan', 'release']);
  gh.state.main = SHA; modes.length = 0;
  const refused = github({ update: () => { throw new Error('GitHub request failed (422)'); } });
  await assert.rejects(deploy(payload, { github: refused.call, call: async path => { calls.push(path); return []; }, host: async mode => { modes.push(mode); return { route: 'full' }; } }), /422/);
  assert.deepEqual(modes, ['plan', 'release']);
  assert.equal(refused.state.validated, BASELINE);
  assert.deepEqual(gh.state.updates, []);
  assert.equal(calls.includes('compose.deploy'), false);
});

test('promotion fast-forwards without force, reconciles a lost response and refuses divergence', async t => {
  const lost = github({ update: (sha, state) => { state.validated = sha; throw new Error('Response lost after update'); } });
  await promote('example/service', BRANCH, SHA, { call: lost.call });
  assert.equal(lost.state.validated, SHA);
  const current = github({ validated: SHA });
  await promote('example/service', BRANCH, SHA, { call: current.call });
  assert.deepEqual(current.state.updates, []);
  const diverged = github({ update: () => { throw new Error('GitHub request failed (422)'); } });
  await assert.rejects(promote('example/service', BRANCH, SHA, { call: diverged.call }), /422/);
  assert.equal(diverged.state.validated, BASELINE);
  const raced = github({ update: (sha, state) => { state.validated = NEXT; return {}; } });
  await assert.rejects(promote('example/service', BRANCH, SHA, { call: raced.call }), /does not point to the approved revision/);
});

test('the platform must use the validated branch, normal command and CI-only deployment', async t => {
  environment(t, { DOKPLOY_COMPOSE_ID: 'compose-target', GITHUB_REPOSITORY: 'example/service' });
  const compose = { sourceType: 'github', branch: BRANCH, autoDeploy: false, command: '', owner: 'example', repository: 'service', appName: 'stack' };
  const calls = [];
  const call = value => async (path, body) => { calls.push(path); assert.deepEqual(body, { composeId: 'compose-target' }); return value; };
  assert.equal((await target({ deploymentBranch: BRANCH }, { call: call(compose) })).appName, 'stack');
  for (const change of [{ branch: 'main' }, { autoDeploy: true }, { command: 'docker compose up' }, { repository: 'other' }]) {
    await assert.rejects(target({ deploymentBranch: BRANCH }, { call: call({ ...compose, ...change }) }));
  }
  assert.ok(calls.every(path => path === 'compose.one'));
});

test('Dokploy GET and POST requests preserve typed arguments and bound credentials to the configured host', async t => {
  environment(t, { DOKPLOY_API_KEY: 'private-api-key', DOKPLOY_URL: 'https://deployment.example.test' });
  const requests = [];
  const request = async (url, options) => { requests.push({ url: new URL(url), options }); return { ok: true, json: async () => ({ success: true }) }; };
  await dokploy('compose.one', { composeId: 'target & value' }, { request });
  await dokploy('compose.deploy', { composeId: 'target & value' }, { request });
  assert.equal(requests[0].url.searchParams.get('composeId'), 'target & value');
  assert.equal(requests[0].options.method, 'GET');
  assert.deepEqual(JSON.parse(requests[1].options.body), { composeId: 'target & value' });
  assert.equal(requests[1].options.headers['x-api-key'], 'private-api-key');
  assert.equal(requests[1].url.origin, 'https://deployment.example.test');
});
