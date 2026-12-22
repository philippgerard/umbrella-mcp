import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { assert, exec, imagePin, fingerprint, validateImage, registryTag } from './lifecycle.mjs';
import { api, currentRevision, promote, activeRollout } from './github.mjs';

const pause = ms => new Promise(resolve => setTimeout(resolve, ms));
export function scheduleScript(source, payload) {
  const encoded = Buffer.from(JSON.stringify(payload)).toString('base64');
  const busy = `TAILSCALE_RESULT=${JSON.stringify({ busy: true, owner: payload.owner, mode: payload.mode, sha: payload.sha })}`.replaceAll("'", "'\\''");
  return `set -eu\ninstall -d -m 700 /etc/dokploy/tailscale-maintenance\nexport TAILSCALE_MAINTENANCE_PAYLOAD='${encoded}'\nstatus=0\nflock -E 75 -w 120 /etc/dokploy/tailscale-maintenance/global.lock node --input-type=module <<'TAILSCALE_NODE' || status=$?\n${source}\nTAILSCALE_NODE\nif [ "$status" -eq 75 ]; then printf '%s\\n' '${busy}'; exit 0; fi\nexit "$status"\n`;
}
export async function dokploy(path, body, { request = fetch } = {}) {
  assert(process.env.DOKPLOY_API_KEY && process.env.DOKPLOY_URL, 'Dokploy credentials not configured');
  const url = new URL(`/api/${path}`, process.env.DOKPLOY_URL);
  const method = path.startsWith('deployment.all') || path === 'compose.one' || path === 'schedule.one' || path === 'deployment.readLogs' ? 'GET' : 'POST';
  if (method === 'GET') for (const [key, value] of Object.entries(body)) url.searchParams.set(key, value);
  const response = await request(url, {
    method, headers: { 'x-api-key': process.env.DOKPLOY_API_KEY, 'content-type': 'application/json' },
    ...(method === 'POST' ? { body: JSON.stringify(body) } : {}), signal: AbortSignal.timeout(90_000),
  });
  assert(response.ok, `Dokploy ${path} failed (${response.status})`);
  return response.json();
}
export async function waitDeployment(list, prior, match, { sleep = pause, attempts = 240, deploymentId } = {}) {
  let selected = deploymentId;
  assert(!selected || !prior.has(selected), 'Deployment response references an old receipt');
  for (let attempt = 0; attempt < attempts; attempt++) {
    const candidates = (await list()).filter(item => !prior.has(item.deploymentId) && (item.deploymentId === selected || match(item)));
    assert(candidates.length <= 1, 'Ambiguous deployment receipt; refusing to guess');
    if (candidates.length === 1) {
      const item = candidates[0];
      assert(!selected || selected === item.deploymentId, 'Deployment receipt changed; refusing to follow another operation');
      selected = item.deploymentId;
      if (item.status === 'done') return item;
      assert(!['error', 'failed', 'cancelled'].includes(item.status), 'Deployment failed; inspect its private Dokploy log');
    }
    await sleep(5000);
  }
  throw new Error('Deployment outcome remains unknown; inspect existing run before retrying');
}
const active = items => items.some(item => ['running', 'queued', 'idle'].includes(item.status));
const SCHEDULES = { deploy: ['DOKPLOY_TAILSCALE_SCHEDULE_ID', 'tailscale-lifecycle-v1'], audit: ['DOKPLOY_TAILSCALE_AUDIT_SCHEDULE_ID', 'tailscale-audit-v1'] };
const SUPERSEDED = { skipped: true, reason: 'A newer main revision supersedes this run; it was not applied' };
const DEFERRED = { deferred: true, reason: 'CI for this main revision is still validating or deploying; audit deferred' };
export async function maintenance(slot, mode, payload, { call = dokploy, sleep = pause, attempts = 40, guard } = {}) {
  const [variable, description] = SCHEDULES[slot];
  const scheduleId = process.env[variable];
  assert(scheduleId, `Dedicated Tailscale ${slot} schedule not configured`);
  const schedule = await call('schedule.one', { scheduleId });
  assert(schedule.scheduleType === 'dokploy-server' && !schedule.enabled && schedule.description === description, 'Maintenance schedule is not an owned disabled lifecycle job');
  const list = () => call('deployment.allByType', { id: scheduleId, type: 'schedule' });
  assert(!active(await list()), 'Maintenance schedule is still running an earlier operation');
  const source = readFileSync(new URL('./lifecycle.mjs', import.meta.url), 'utf8');
  await call('schedule.update', { scheduleId, name: schedule.name, command: '', script: scheduleScript(source, { ...payload, mode }), cronExpression: schedule.cronExpression, enabled: false, scheduleType: 'dokploy-server', shellType: 'bash', timezone: 'UTC', description: schedule.description });
  for (let attempt = 1; ; attempt++) {
    const stop = await guard?.();
    if (stop) return stop;
    const prior = new Set((await list()).map(item => item.deploymentId));
    // A timeout is not permission to replay an accepted maintenance operation.
    try { await call('schedule.runManually', { scheduleId }); } catch { /* Reconcile below. */ }
    const deployment = await waitDeployment(list, prior, () => true, { sleep });
    const logs = await call('deployment.readLogs', { deploymentId: deployment.deploymentId, tail: 60 });
    const text = typeof logs === 'string' ? logs : logs.logs ?? logs.content ?? '';
    const result = text.split('\n').filter(line => line.startsWith('TAILSCALE_RESULT='));
    assert(result.length === 1, 'Maintenance did not return one verified receipt');
    const receipt = JSON.parse(result[0].slice('TAILSCALE_RESULT='.length));
    assert(receipt.owner === payload.owner && receipt.mode === mode && receipt.sha === payload.sha, 'Maintenance receipt belongs to a different request');
    // Busy receipts are emitted before the host changes anything.
    if (!receipt.busy) return receipt;
    assert(attempt < attempts, 'Host maintenance stayed busy; this request changed nothing');
    await sleep(60_000);
  }
}
export async function deploy(payload, { call = dokploy, github = api, host = (mode, request, options) => maintenance('deploy', mode, request, { call, ...options }), current = currentRevision } = {}) {
  const composeId = process.env.DOKPLOY_COMPOSE_ID;
  assert(composeId, 'Dokploy Compose target missing');
  const repo = process.env.GITHUB_REPOSITORY;
  const list = () => call('deployment.allByCompose', { composeId });
  const idle = async () => assert(!active(await list()), 'Another application deployment is active');
  const fresh = async () => await current(repo, github) === payload.sha;
  const guard = async () => (await fresh()) ? null : SUPERSEDED;
  if (!(await fresh())) return SUPERSEDED;
  await idle();
  try {
    const plan = await host('plan', payload, { guard });
    if (plan.skipped || !(await fresh())) return SUPERSEDED;
    await idle();
    await promote(repo, payload.deploymentBranch, payload.sha, { call: github });
    if (plan.route === 'sidecar') return await host('apply', payload, { guard });
    if (plan.route === 'verify') return await host('verify', payload, { guard });
    assert(plan.route === 'full', 'Unknown deployment route');
    const prior = new Set((await list()).map(item => item.deploymentId));
    const title = `Validated revision ${payload.sha} (${payload.owner})`;
    let accepted;
    try { accepted = await call('compose.deploy', { composeId, title, description: 'CI-gated application deployment with private Tailscale verification' }); } catch { /* Reconcile accepted request. */ }
    // Dokploy replaces the title and description with Git commit metadata when
    // deployment finishes, including failures. A fast deployment may already
    // have been renamed before our first read. Keep its ID once identified.
    await waitDeployment(list, prior, item => item.title === title || item.description === `Commit: ${payload.sha}`, {
      deploymentId: typeof accepted?.deploymentId === 'string' ? accepted.deploymentId : undefined,
    });
    return await host('record', payload);
  } finally { await host('release', payload); }
}
export async function audit(payload, { call = dokploy, github = api, host = (mode, request, options) => maintenance('audit', mode, request, { call, ...options }), current = currentRevision } = {}) {
  const repo = process.env.GITHUB_REPOSITORY;
  const guard = async () => await current(repo, github) !== payload.sha ? SUPERSEDED : await activeRollout(repo, payload.sha, { call: github }) ? DEFERRED : null;
  const early = await guard();
  if (early) return early;
  try { return await host('audit', payload, { guard }); }
  catch (error) {
    // Audits never mutate, so a result made obsolete while queued is neutral.
    const obsolete = await guard();
    if (obsolete) return obsolete;
    throw error;
  } finally { await host('release', payload); }
}
export async function target(config, { call = dokploy } = {}) {
  const compose = await call('compose.one', { composeId: process.env.DOKPLOY_COMPOSE_ID });
  assert(compose.sourceType === 'github' && compose.branch === config.deploymentBranch && !compose.autoDeploy && compose.command === '', 'Dokploy must deploy only the validated branch with its normal command and CI-only gate');
  assert(`${compose.owner}/${compose.repository}` === process.env.GITHUB_REPOSITORY, 'Dokploy repository differs from this CI');
  return compose;
}
export async function main(mode) {
  const cwd = process.cwd();
  const config = JSON.parse(readFileSync(new URL('./config.json', import.meta.url)));
  const image = imagePin(readFileSync('docker-compose.yml', 'utf8'));
  if (mode === 'validate') {
    await validateImage(image);
    const compose = JSON.parse(exec('docker', ['compose', '-f', 'docker-compose.yml', 'config', '--no-interpolate', '--no-env-resolution', '--format', 'json']));
    const service = compose.services.tailscale;
    assert(service.image === image && service.environment.TS_AUTH_ONCE === 'true' && service.healthcheck, 'Missing persistent-auth or healthcheck contract');
    assert(service.volumes.some(volume => volume.target === '/var/lib/tailscale' && volume.type === 'volume'), 'Persistent Tailscale state is required');
    assert(config.networkMode ? service.network_mode === config.networkMode : !service.network_mode, 'Sidecar network ownership changed');
    exec('docker', ['pull', image], { timeout: 180_000 });
    const version = exec('docker', ['run', '--rm', '--network', 'none', '--entrypoint', 'tailscale', image, 'version']);
    assert(version.split('\n')[0] === image.split(':v')[1].split('@')[0], 'Image binary version differs from pin');
    const daemon = exec('docker', ['run', '--rm', '--network', 'none', '--entrypoint', '/bin/sh', image, '-ec', 'tailscaled --tun=userspace-networking --state=mem: --socket=/tmp/test.sock >/tmp/daemon.log 2>&1 & pid=$!; trap "kill $pid 2>/dev/null || true" EXIT; i=0; while [ ! -S /tmp/test.sock ]; do i=$((i+1)); [ "$i" -lt 20 ]; sleep 0.2; done; tailscale --socket=/tmp/test.sock status --json || test -S /tmp/test.sock'], { timeout: 30_000 });
    assert(['NoState', 'NeedsLogin', 'Stopped'].includes(JSON.parse(daemon).BackendState), 'Isolated daemon smoke failed');
    console.log('Compose, immutable image, binary and isolated daemon verified'); return;
  }
  assert(['deploy', 'audit'].includes(mode), 'Unknown lifecycle command');
  assert(process.env.GITHUB_REF === 'refs/heads/main', 'Deployment and audit require main');
  const sha = exec('git', ['rev-parse', 'HEAD']);
  assert(sha === process.env.GITHUB_SHA, 'Checkout does not match validated revision');
  if (process.env.EXPECTED_SHA && process.env.EXPECTED_SHA !== sha) { console.log(JSON.stringify(SUPERSEDED)); return; }
  const compose = await target(config);
  const payload = { ...config, project: compose.appName, peerProject: process.env.TAILSCALE_PEER_PROJECT, owner: `ci-${process.env.GITHUB_RUN_ID}-${process.env.GITHUB_RUN_ATTEMPT}`, sha, fingerprint: fingerprint(sha, cwd), image };
  if (mode === 'deploy') { console.log(JSON.stringify(await deploy(payload))); return; }
  const result = await audit(payload);
  console.log(JSON.stringify(result));
  if (result.skipped || result.deferred) return;
  const stable = await registryTag('stable');
  if (stable.digest !== image.split('@')[1]) {
    const age = Date.now() - Date.parse(stable.last_updated);
    assert(Number.isFinite(age) && age <= 48 * 60 * 60_000, 'Published stable image has not reached production within 48 hours');
    console.log('A newer stable image is within the 48-hour adoption window');
  }
}
if (process.argv[1] === fileURLToPath(import.meta.url)) {
  try { await main(process.argv[2]); }
  catch (error) { console.error(error.message); process.exitCode = 1; }
}
