import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, rmSync, existsSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { digest, imagePin, stablePin, imageOnly, fingerprint, registryTag, validateImage, runtime } from './lifecycle.mjs';

const OLD = `tailscale/tailscale:v1.104.2@sha256:${'a'.repeat(64)}`;
const NEW = `tailscale/tailscale:v1.104.4@sha256:${'b'.repeat(64)}`;
const OLD_ID = `sha256:${'1'.repeat(64)}`;
const NEW_ID = `sha256:${'2'.repeat(64)}`;
const REQUEST_LABEL = 'io.github.tailscale-maintenance.request';
const source = image => `services:\n  tailscale:\n    image: ${image}\n  app:\n    image: example/app:v1\n`;

test('image contract accepts one immutable image and rejects mutable, duplicate and development pins', () => {
  assert.equal(imagePin(source(OLD)), OLD);
  assert.equal(stablePin(NEW), NEW);
  assert.equal(stablePin(NEW.replace('1.104.4', '1.106.0')), NEW.replace('1.104.4', '1.106.0'));
  for (const invalid of ['tailscale/tailscale:stable', OLD.replace('@sha256:', '@sha512:'), OLD.replace('1.104.2', '1.105.0'), OLD.replace('1.104.2', '2.0.0')]) {
    assert.throws(() => stablePin(invalid));
  }
  assert.throws(() => imagePin(source(OLD) + `other:\n  image: ${NEW}\n`), /exactly one/);
  assert.throws(() => imagePin(source('tailscale/tailscale:latest')), /immutable/);
});

test('image-only classification refuses unrelated settings, comments and no-op changes', () => {
  assert.equal(imageOnly(source(OLD), source(NEW)), true);
  assert.equal(imageOnly(source(OLD), source(OLD)), false);
  assert.equal(imageOnly(source(OLD), source(NEW).replace('example/app:v1', 'example/app:v2')), false);
  assert.equal(imageOnly(source(OLD), source(NEW) + '# unrelated change\n'), false);
});

test('registry validation binds tag, manifest, stable channel and both deployment architectures', async () => {
  const images = [{ architecture: 'arm64', os: 'linux' }, { architecture: 'amd64', os: 'linux' }];
  const calls = [];
  const request = async url => { calls.push(url); return { ok: true, json: async () => ({ digest: NEW.split('@')[1], images }) }; };
  await validateImage(NEW, { current: true, request });
  assert.deepEqual(calls.map(url => url.split('/').at(-1)), ['v1.104.4', 'stable']);
  await assert.rejects(validateImage(OLD, { request }), /tag and digest disagree/);
  await assert.rejects(validateImage(NEW, { request: async () => ({ ok: true, json: async () => ({ digest: NEW.split('@')[1], images: images.slice(0, 1) }) }) }), /amd64 and arm64/);
  await assert.rejects(validateImage(NEW, { current: true, request: async url => ({ ok: true, json: async () => ({ digest: url.endsWith('/stable') ? OLD.split('@')[1] : NEW.split('@')[1], images }) }) }), /current published stable/);
  await assert.rejects(registryTag('v1.104.4', async () => ({ ok: false })), /unavailable/);
  await assert.rejects(registryTag('../../private', request), /Invalid registry/);
});

function fixture(t, options = {}) {
  const root = mkdtempSync(join(tmpdir(), 'tailscale-test-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const code = join(root, 'compose', 'test-project', 'code');
  mkdirSync(code, { recursive: true });
  writeFileSync(join(code, 'docker-compose.yml'), source(OLD));
  writeFileSync(join(code, '.env'), 'PRIVATE_TEST_VALUE=not-to-be-logged\n');
  const state = { app: 'app-1', sidecar: 'tailscale-1', image: OLD, imageId: OLD_ID, labels: { 'example.preserved': 'existing-label' }, sourceSha: 'c'.repeat(40), generation: 1, extraBlob: 'd'.repeat(40), mount: 'persistent-state', backend: [], pauses: 0, commands: [], probes: [], ...options };
  const imageId = image => image === OLD || image === OLD_ID ? OLD_ID : image === NEW || image === NEW_ID ? NEW_ID : assert.fail('Unexpected image reference');
  const running = () => !state.sidecarStopped && !(state.imageId === NEW_ID && (state.stoppedNew || state.failedStartNew));
  const execute = (command, args) => {
    state.commands.push([command, [...args]]);
    if (command === 'git') {
      if (args[0] === 'rev-parse') return state.sourceSha;
      if (args[0] === 'ls-tree') return `100644 blob ${state.extraBlob}\tapp.mjs\0${'100644'} blob ${'e'.repeat(40)}\tdocker-compose.yml\0`;
      if (args[0] === 'show') return source(OLD);
    }
    assert.equal(command, 'docker');
    if (args[0] === 'ps') {
      if (args.includes('label=com.docker.compose.project=peer-project')) return 'peer-sidecar';
      if (args.includes('label=com.docker.compose.service=tailscale') && !args.includes('-a') && !running()) return '';
      return args.includes('label=com.docker.compose.service=app') ? state.app : state.sidecar;
    }
    if (args[0] === 'inspect') return JSON.stringify([{ Config: { Image: state.image, Labels: state.labels }, Image: state.imageId, State: { Running: running(), Health: { Status: state.imageId === NEW_ID && state.unhealthyNew ? 'unhealthy' : 'healthy' } }, Mounts: [{ Destination: '/var/lib/tailscale', Type: 'volume', Name: state.imageId === NEW_ID && state.changedMount ? 'unexpected-state' : state.mount }] }]);
    if (args[0] === 'image') return JSON.stringify([{ Id: imageId(args[2]) }]);
    if (args[0] === 'exec' && args[3] === 'status') return JSON.stringify({ BackendState: state.backend.shift() ?? 'Running', Self: { ID: state.imageId === NEW_ID && state.changedIdentity ? 'another-node' : 'stable-node', DNSName: 'service.example.test.' }, TailscaleIPs: ['100.64.0.1'] });
    if (args[0] === 'exec' && args[3] === 'serve') return JSON.stringify({ Web: { 'service.example.test:443': { Handlers: { '/': { Proxy: 'http://127.0.0.1:4001' } } } } });
    if (args[0] === 'pull') { state.afterPull?.(); return ''; }
    if (args[0] === 'compose') {
      const flags = args.slice(args.indexOf('up'));
      assert.deepEqual(flags, ['up', '-d', '--no-deps', '--no-build', '--pull', 'never', 'tailscale']);
      const override = JSON.parse(readFileSync(args[args.lastIndexOf('-f') + 1]));
      assert.deepEqual(Object.keys(override.services), ['tailscale']);
      assert.deepEqual(Object.keys(override.services.tailscale).sort(), ['image', 'labels']);
      assert.deepEqual(override.services.tailscale.labels, { [REQUEST_LABEL]: 'test-owner' });
      state.labels = { ...state.labels, ...override.services.tailscale.labels };
      state.image = override.services.tailscale.image;
      state.imageId = imageId(state.image);
      state.sidecar = `tailscale-${++state.generation}`;
      state.afterCompose?.();
      if (state.failedStartNew && state.imageId === NEW_ID) throw new Error('Synthetic candidate startup failure');
      return '';
    }
    assert.fail(`Unexpected subprocess: ${command} ${args.join(' ')}`);
  };
  const payload = { project: 'test-project', peerProject: 'peer-project', appService: 'app', owner: 'test-owner', sha: state.sourceSha, image: OLD, serveTarget: 'http://127.0.0.1:4001', healthPath: '/healthz', fingerprint: fingerprint('HEAD', code, execute) };
  const run = (mode, extra = {}) => runtime({ ...payload, mode, ...extra }, { root, execute, pause: async () => { state.pauses++; }, probe: async (...args) => {
    state.probes.push(args);
    if (state.failNewProbe && state.imageId === NEW_ID) throw new Error('Synthetic private endpoint unavailable');
    state.afterProbe?.();
  } }).run();
  const journal = () => JSON.parse(readFileSync(join(root, 'tailscale-maintenance', 'test-project.json')));
  const bootstrap = async () => { assert.equal((await run('plan')).route, 'full'); await run('record'); state.commands.length = 0; state.probes.length = 0; state.pauses = 0; };
  return { root, code, state, payload, run, journal, bootstrap };
}

test('first deployment requires full source verification before recording a baseline', async t => {
  const f = fixture(t);
  assert.equal((await f.run('plan')).route, 'full');
  await assert.rejects(f.run('record', { sha: 'f'.repeat(40) }), /no longer owns/);
  await f.run('record');
  assert.equal(f.journal().image, OLD);
  assert.equal(f.journal().app, 'app-1');
  assert.equal(f.state.probes.length, 1);
});

test('plan and record wait for a Starting sidecar and then use its live identity', async t => {
  const f = fixture(t, { backend: ['Starting'] });
  assert.equal((await f.run('plan')).route, 'full');
  assert.equal(f.state.pauses, 1);
  Object.assign(f.state, { app: 'app-2', sidecar: 'tailscale-recreated', backend: ['NoState', 'Starting'] });
  assert.equal((await f.run('record')).healthy, true);
  assert.equal(f.state.pauses, 3);
  assert.equal(f.journal().app, 'app-2');
  assert.equal(f.journal().stateMount, 'persistent-state');
});

test('an unavailable runtime without a verified baseline fails closed after a bounded wait', async t => {
  const f = fixture(t, { sidecarStopped: true });
  await assert.rejects(f.run('plan'), /no verified identity baseline exists/);
  assert.equal(f.state.pauses, 23);
  assert.equal(existsSync(join(f.root, 'tailscale-maintenance', 'test-project.pending.json')), false);
});

test('source errors fail immediately instead of waiting for runtime readiness', async t => {
  const f = fixture(t);
  await f.bootstrap();
  f.state.sidecarStopped = true;
  rmSync(join(f.code, 'docker-compose.yml'));
  await assert.rejects(f.run('plan'), /ENOENT/);
  assert.equal(f.state.pauses, 0);
});

for (const outage of ['stopped', 'unauthenticated']) {
  test(`a sidecar that is ${outage} with a verified journal is repaired only by full deployment with its journaled identity and state`, async t => {
    const f = fixture(t);
    await f.bootstrap();
    const previous = f.journal();
    if (outage === 'stopped') f.state.sidecarStopped = true; else f.state.backend = Array(24).fill('NeedsLogin');
    assert.equal((await f.run('plan')).route, 'full');
    assert.equal(f.state.pauses, 23);
    Object.assign(f.state, { sidecarStopped: false, backend: [], app: 'app-2', sidecar: 'tailscale-redeployed' });
    await assert.rejects(f.run('apply'), /Application changed/);
    assert.equal(f.state.commands.some(([, args]) => ['pull', 'compose'].includes(args[0])), false);
    assert.equal((await f.run('record')).healthy, true);
    assert.equal(f.journal().app, 'app-2');
    assert.equal(f.journal().identity, previous.identity);
    assert.equal(f.journal().stateMount, previous.stateMount);
  });
}

for (const change of ['changedIdentity', 'changedMount']) {
  test(`full recovery of an unavailable sidecar is not recorded with a ${change}`, async t => {
    const f = fixture(t, { [change]: true });
    await f.bootstrap();
    const previous = f.journal();
    f.state.sidecarStopped = true;
    assert.equal((await f.run('plan', { image: NEW })).route, 'full');
    Object.assign(f.state, { sidecarStopped: false, image: NEW, imageId: NEW_ID, app: 'app-2', sidecar: 'tailscale-redeployed' });
    await assert.rejects(f.run('record', { image: NEW }), /identity|mount/);
    assert.deepEqual(f.journal(), previous);
  });
}

test('an unavailable sidecar on a different state volume is not redeployed', async t => {
  const f = fixture(t);
  await f.bootstrap();
  Object.assign(f.state, { sidecarStopped: true, mount: 'other-state' });
  await assert.rejects(f.run('plan'), /state volume differs/);
});

test('sidecar update preserves the application and state, verifies a peer request, and journals the resolved image ID', async t => {
  const f = fixture(t);
  await f.bootstrap();
  const desired = { image: NEW, sha: 'f'.repeat(40) };
  assert.equal((await f.run('plan', desired)).route, 'sidecar');
  const result = await f.run('apply', desired);
  assert.equal(result.applicationPreserved, true);
  assert.equal(result.identityPreserved, true);
  assert.equal(f.state.app, 'app-1');
  assert.equal(f.journal().imageId, NEW_ID);
  assert.equal(f.journal().desiredSha, desired.sha);
  assert.equal(f.journal().stateMount, 'persistent-state');
  assert.equal(f.state.labels[REQUEST_LABEL], 'test-owner');
  assert.equal(f.state.labels['example.preserved'], 'existing-label');
  assert.equal(f.state.probes[0][0], 'peer-sidecar');
  assert.equal(f.state.probes[0][2], '/healthz');
  assert.equal(readFileSync(join(f.code, 'docker-compose.yml'), 'utf8'), source(OLD));
  assert.equal(f.state.commands.filter(([, args]) => args[0] === 'compose').length, 1);
  assert.equal(existsSync(join(f.root, 'tailscale-maintenance', 'lease.json')), false);
});

for (const failure of ['unhealthyNew', 'changedIdentity', 'changedMount', 'failNewProbe', 'stoppedNew', 'failedStartNew']) {
  test(`failed ${failure} restores only the old image and retains the verified journal`, async t => {
    const f = fixture(t, { [failure]: true });
    await f.bootstrap();
    const previous = f.journal();
    assert.equal((await f.run('plan', { image: NEW })).route, 'sidecar');
    await assert.rejects(f.run('apply', { image: NEW }), /prior image restored and verified/);
    assert.equal(f.state.imageId, OLD_ID);
    assert.equal(f.state.app, 'app-1');
    assert.deepEqual(f.journal(), previous);
    assert.equal(f.state.commands.filter(([, args]) => args[0] === 'compose').length, 2);
  });
}

test('cumulative application changes select full deployment even if the requested image also changed', async t => {
  const f = fixture(t);
  await f.bootstrap();
  assert.equal((await f.run('plan', { image: NEW, fingerprint: digest('changed application tree') })).route, 'full');
  assert.equal(f.state.commands.some(([, args]) => args[0] === 'compose'), false);
});

test('a manual application replacement during the pull prevents sidecar mutation', async t => {
  const f = fixture(t);
  await f.bootstrap();
  await f.run('plan', { image: NEW });
  f.state.afterPull = () => { f.state.app = 'operator-app'; };
  await assert.rejects(f.run('apply', { image: NEW }), /Application changed/);
  assert.equal(f.state.commands.some(([, args]) => args[0] === 'compose'), false);
  assert.equal(f.state.app, 'operator-app');
});

test('a concurrent application replacement after update prevents rollback over the operator deployment', async t => {
  const f = fixture(t);
  await f.bootstrap();
  await f.run('plan', { image: NEW });
  f.state.afterCompose = () => { f.state.app = 'operator-app'; };
  await assert.rejects(f.run('apply', { image: NEW }), /Application changed/);
  assert.equal(f.state.commands.filter(([, args]) => args[0] === 'compose').length, 1);
  assert.equal(f.state.app, 'operator-app');
});

for (const changedField of ['sidecar', 'imageId']) {
  test(`a manual ${changedField} change during pull prevents all sidecar mutation`, async t => {
    const f = fixture(t);
    await f.bootstrap();
    await f.run('plan', { image: NEW });
    f.state.afterPull = () => { f.state[changedField] = changedField === 'sidecar' ? 'operator-sidecar' : NEW_ID; };
    await assert.rejects(f.run('apply', { image: NEW }), /Sidecar|sidecar/);
    assert.equal(f.state.commands.some(([, args]) => args[0] === 'compose'), false);
    assert.equal(f.state[changedField], changedField === 'sidecar' ? 'operator-sidecar' : NEW_ID);
  });
}

for (const ownership of ['missing', 'different']) {
  test(`a newer operator sidecar with ${ownership} ownership is neither accepted nor rolled back`, async t => {
    const f = fixture(t);
    await f.bootstrap();
    const previous = f.journal();
    await f.run('plan', { image: NEW });
    f.state.afterCompose = () => {
      f.state.sidecar = 'operator-sidecar';
      if (ownership === 'missing') delete f.state.labels[REQUEST_LABEL];
      else f.state.labels[REQUEST_LABEL] = 'operator-maintenance';
    };
    await assert.rejects(f.run('apply', { image: NEW }), /Sidecar|sidecar|ownership|owned/);
    assert.equal(f.state.commands.filter(([, args]) => args[0] === 'compose').length, 1);
    assert.equal(f.state.sidecar, 'operator-sidecar');
    assert.equal(f.state.imageId, NEW_ID);
    assert.deepEqual(f.journal(), previous);
  });
}

test('an operator sidecar replacement during the canary is not recorded as our verified update', async t => {
  const f = fixture(t);
  await f.bootstrap();
  const previous = f.journal();
  await f.run('plan', { image: NEW });
  f.state.afterProbe = () => {
    f.state.sidecar = 'operator-sidecar';
    f.state.labels[REQUEST_LABEL] = 'operator-maintenance';
  };
  await assert.rejects(f.run('apply', { image: NEW }), /Sidecar|sidecar|ownership|owned/);
  assert.equal(f.state.commands.filter(([, args]) => args[0] === 'compose').length, 1);
  assert.equal(f.state.sidecar, 'operator-sidecar');
  assert.deepEqual(f.journal(), previous);
});

test('audit checks the actual image and refuses drift without changing running services', async t => {
  const f = fixture(t);
  await f.bootstrap();
  assert.equal((await f.run('audit')).healthy, true);
  await assert.rejects(f.run('audit', { image: NEW }), /Running image/);
  assert.equal(f.state.commands.some(([, args]) => ['pull', 'compose'].includes(args[0])), false);
});

test('global lease reports another owner busy without changes and release cannot remove somebody else’s lease', async t => {
  const f = fixture(t);
  await f.run('plan');
  const pending = readFileSync(join(f.root, 'tailscale-maintenance', 'test-project.pending.json'), 'utf8');
  const lease = readFileSync(join(f.root, 'tailscale-maintenance', 'lease.json'), 'utf8');
  f.state.commands.length = 0;
  for (const mode of ['plan', 'apply', 'record', 'audit']) assert.deepEqual(await f.run(mode, { owner: 'other-owner', image: NEW }), { busy: true });
  assert.deepEqual(f.state.commands, []);
  assert.equal(readFileSync(join(f.root, 'tailscale-maintenance', 'test-project.pending.json'), 'utf8'), pending);
  assert.equal(readFileSync(join(f.root, 'tailscale-maintenance', 'lease.json'), 'utf8'), lease);
  await f.run('release', { owner: 'other-owner' });
  assert.equal(existsSync(join(f.root, 'tailscale-maintenance', 'lease.json')), true);
  await f.run('release');
  assert.equal(existsSync(join(f.root, 'tailscale-maintenance', 'lease.json')), false);
});
