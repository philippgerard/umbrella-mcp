import { spawn, execFileSync } from 'node:child_process';
import { createHash, randomUUID } from 'node:crypto';
import { mkdirSync, readFileSync, writeFileSync, renameSync, unlinkSync, existsSync, mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Duplex } from 'node:stream';
import tls from 'node:tls';

export const IMAGE = /^tailscale\/tailscale:v(\d+)\.(\d+)\.(\d+)@sha256:([a-f0-9]{64})$/;
export const digest = value => createHash('sha256').update(value).digest('hex');
export function assert(condition, message) { if (!condition) throw new Error(message); }
export function imagePin(source) {
  const pins = [...source.matchAll(/^\s*image:\s*(tailscale\/tailscale:[^\s#]+)\s*(?:#.*)?$/gm)];
  assert(pins.length === 1 && IMAGE.test(pins[0][1]), 'Expected exactly one immutable Tailscale image pin');
  return pins[0][1];
}
export function stablePin(pin) {
  const match = IMAGE.exec(pin);
  assert(match && Number(match[1]) === 1 && Number(match[2]) % 2 === 0, 'Only published stable Tailscale 1.x releases are eligible');
  return pin;
}
export function imageOnly(before, after) {
  const oldPin = imagePin(before), newPin = imagePin(after);
  return oldPin !== newPin && before.replace(oldPin, '<TAILSCALE_IMAGE>') === after.replace(newPin, '<TAILSCALE_IMAGE>');
}
export const exec = (command, args, options = {}) => {
  try { return execFileSync(command, args, { encoding: 'utf8', timeout: 30_000, maxBuffer: 8 * 1024 * 1024, stdio: ['ignore', 'pipe', 'pipe'], ...options }).trim(); }
  catch { throw new Error(`Command failed: ${command} ${args.slice(0, 2).join(' ')}`); }
};
export function fingerprint(ref, cwd, execute = exec) {
  assert(/^(HEAD|[a-f0-9]{40})$/.test(ref), 'Invalid source revision');
  const tree = execute('git', ['ls-tree', '-rz', ref], { cwd });
  const compose = execute('git', ['show', `${ref}:docker-compose.yml`], { cwd });
  const normalized = digest(compose.replace(imagePin(compose), '<TAILSCALE_IMAGE>'));
  return digest(tree.split('\0').filter(Boolean).map(entry => entry.endsWith('\tdocker-compose.yml') ? `compose\t${normalized}` : entry).sort().join('\0'));
}
export async function registryTag(tag, request = fetch) {
  assert(/^(stable|v\d+\.\d+\.\d+)$/.test(tag), 'Invalid registry tag');
  const response = await request(`https://hub.docker.com/v2/repositories/tailscale/tailscale/tags/${tag}`, { signal: AbortSignal.timeout(20_000) });
  assert(response.ok, 'Tailscale Docker tag unavailable');
  const data = await response.json();
  assert(/^sha256:[a-f0-9]{64}$/.test(data.digest), 'Invalid registry manifest digest');
  return data;
}
export async function validateImage(pin, { current = false, request = fetch } = {}) {
  stablePin(pin);
  const [tag, hash] = pin.split('@');
  const data = await registryTag(tag.split(':')[1], request);
  assert(data.digest === hash, 'Image tag and digest disagree');
  assert(['amd64', 'arm64'].every(architecture => data.images?.some(image => image.architecture === architecture && image.os === 'linux')), 'Image must support Linux amd64 and arm64');
  if (current) assert((await registryTag('stable', request)).digest === hash, 'Candidate is not the current published stable image');
  return data;
}

// A real peer-to-peer HTTPS request, without relying on container MagicDNS or
// disabling TLS verification. The transport is tailscaled's tailnet TCP stream.
export function probeThroughPeer(peer, target, path, { spawnProcess = spawn, connect = tls.connect, timeout = 20_000 } = {}) {
  return new Promise((resolve, reject) => {
    const dns = target.Self.DNSName.replace(/\.$/, '');
    const ip = target.TailscaleIPs.find(value => !value.includes(':'));
    assert(dns && ip && /^\/[a-zA-Z0-9/_-]*$/.test(path), 'Invalid private health target');
    const child = spawnProcess('docker', ['exec', '-i', peer, 'tailscale', 'nc', ip, '443'], { stdio: ['pipe', 'pipe', 'pipe'] });
    child.stderr.resume();
    const transport = Duplex.from({ readable: child.stdout, writable: child.stdin });
    const socket = connect({ socket: transport, servername: dns, rejectUnauthorized: true });
    let done = false, response = '';
    const finish = error => {
      if (done) return;
      done = true; clearTimeout(timer); socket.destroy(); child.kill('SIGTERM');
      if (error) reject(error); else resolve();
    };
    const timer = setTimeout(() => finish(new Error('Private HTTPS canary timed out')), timeout);
    child.on('error', () => finish(new Error('Private HTTPS transport failed')));
    socket.on('error', () => finish(new Error('Private HTTPS TLS or transport failed')));
    socket.on('secureConnect', () => socket.write(`GET ${path} HTTP/1.1\r\nHost: ${dns}\r\nConnection: close\r\n\r\n`));
    socket.on('data', bytes => {
      response += bytes.toString();
      if (response.includes('\r\n')) finish(/^HTTP\/1\.[01] 200 /.test(response) ? null : new Error('Private HTTPS canary was not HTTP 200'));
      else if (response.length > 4096) finish(new Error('Private HTTPS response exceeded limit'));
    });
    socket.on('end', () => finish(new Error('Private HTTPS ended before a status response')));
  });
}

const json = path => JSON.parse(readFileSync(path, 'utf8'));
function atomic(path, value) {
  const temporary = `${path}.${randomUUID()}.tmp`;
  writeFileSync(temporary, JSON.stringify(value), { mode: 0o600 });
  renameSync(temporary, path);
}
export function runtime(payload, { execute = exec, probe = probeThroughPeer, root = '/etc/dokploy', pause = ms => new Promise(resolve => setTimeout(resolve, ms)) } = {}) {
  assert(/^[a-zA-Z0-9][a-zA-Z0-9_-]+$/.test(payload.project), 'Invalid Compose project');
  assert(/^[a-zA-Z0-9][a-zA-Z0-9_-]+$/.test(payload.peerProject), 'Invalid peer project');
  assert(/^[a-z][a-z0-9_-]*$/.test(payload.appService), 'Invalid application service');
  assert(/^[a-f0-9]{40}$/.test(payload.sha) && /^[a-f0-9]{64}$/.test(payload.fingerprint), 'Invalid desired revision');
  stablePin(payload.image);
  const code = join(root, 'compose', payload.project, 'code');
  const stateDir = join(root, 'tailscale-maintenance');
  mkdirSync(stateDir, { recursive: true, mode: 0o700 });
  const journalPath = join(stateDir, `${payload.project}.json`);
  const leasePath = join(stateDir, 'lease.json');
  const command = (args, options) => execute('docker', args, options);
  const cid = (project, service, includeStopped = false) => {
    const ids = command(['ps', '-q', ...(includeStopped ? ['-a'] : []), '--filter', `label=com.docker.compose.project=${project}`, '--filter', `label=com.docker.compose.service=${service}`]).split('\n').filter(Boolean);
    assert(ids.length === 1, 'Expected one service container'); return ids[0];
  };
  const inspect = id => JSON.parse(command(['inspect', id]))[0];
  const status = id => JSON.parse(command(['exec', id, 'tailscale', 'status', '--json']));
  const identity = node => digest(JSON.stringify([node.Self.ID, [...node.TailscaleIPs].sort()]));
  const stateMount = config => {
    const mount = config.Mounts.find(item => item.Destination === '/var/lib/tailscale');
    assert(mount?.Type === 'volume' && mount.Name, 'Tailscale must retain its persistent state volume');
    return mount.Name;
  };
  const source = () => digest(readFileSync(join(code, 'docker-compose.yml')));
  const requestLabel = 'io.github.tailscale-maintenance.request';
  const live = () => {
    const app = cid(payload.project, payload.appService), sidecar = cid(payload.project, 'tailscale');
    const config = inspect(sidecar), node = status(sidecar);
    assert(node.BackendState === 'Running' && node.Self?.ID, 'Tailscale is not authenticated and running');
    return { app, sidecar, image: config.Config.Image, imageId: config.Image, identity: identity(node), stateMount: stateMount(config) };
  };
  const revision = () => ({ source: source(), sourceSha: execute('git', ['rev-parse', 'HEAD'], { cwd: code }), fingerprint: fingerprint('HEAD', code, execute) });
  const capture = () => ({ ...live(), ...revision() });
  // Containers may be absent or Starting while a deployment recreates them.
  const ready = async () => {
    for (let attempt = 1; ; attempt++) {
      try { return live(); } catch (error) { if (attempt === 24) throw error; }
      await pause(5000);
    }
  };
  const assertBaseline = before => {
    assert(cid(payload.project, payload.appService) === before.app, 'Application changed during maintenance');
    assert(source() === before.source && execute('git', ['rev-parse', 'HEAD'], { cwd: code }) === before.sourceSha, 'Deployment source changed during maintenance');
  };
  const verify = async (expectedImage, before, preserveApp = true) => {
    const wanted = JSON.parse(command(['image', 'inspect', expectedImage]))[0].Id;
    let lastError;
    for (let attempt = 0; attempt < 24; attempt++) {
      try {
        if (preserveApp) assertBaseline(before);
        const sidecar = cid(payload.project, 'tailscale'), config = inspect(sidecar), node = status(sidecar);
        if (before.maintenanceOwner) assert(config.Config.Labels?.[requestLabel] === before.maintenanceOwner, 'Sidecar was replaced by another operation');
        assert(config.Image === wanted, 'Running image does not match approved image');
        assert(config.State.Running && config.State.Health?.Status === 'healthy', 'Tailscale healthcheck has not passed');
        if (payload.networkMode) assert(config.HostConfig.NetworkMode === `container:${inspect(before.app).Id}`, 'Sidecar is attached to an obsolete application network namespace');
        assert(node.BackendState === 'Running' && identity(node) === before.identity, 'Tailscale identity or addresses changed');
        assert(stateMount(config) === before.stateMount, 'Tailscale state mount changed');
        const serve = command(['exec', sidecar, 'tailscale', 'serve', 'status', '--json']);
        assert(JSON.stringify(JSON.parse(serve)).includes(payload.serveTarget), 'Expected private Serve target missing');
        await probe(cid(payload.peerProject, 'tailscale'), node, payload.healthPath);
        if (preserveApp) assertBaseline(before);
        const after = capture();
        assert(after.sidecar === sidecar && after.imageId === wanted && after.identity === before.identity && after.stateMount === before.stateMount, 'Sidecar changed during private HTTPS verification');
        if (before.maintenanceOwner) assert(inspect(sidecar).Config.Labels?.[requestLabel] === before.maintenanceOwner, 'Sidecar ownership changed during private HTTPS verification');
        return { ...after, image: expectedImage };
      } catch (error) { lastError = error; }
      if (attempt < 23) await pause(5000);
    }
    throw lastError;
  };
  const applyImage = image => {
    const temporary = mkdtempSync(join(tmpdir(), 'tailscale-image-'));
    try {
      const override = join(temporary, 'image.json');
      writeFileSync(override, JSON.stringify({ services: { tailscale: { image, labels: { [requestLabel]: payload.owner } } } }), { mode: 0o600 });
      command(['compose', '-p', payload.project, '--project-directory', code, '--env-file', join(code, '.env'), '-f', join(code, 'docker-compose.yml'), '-f', override, 'up', '-d', '--no-deps', '--no-build', '--pull', 'never', 'tailscale'], { timeout: 120_000 });
    } finally { rmSync(temporary, { recursive: true, force: true }); }
  };
  const lease = () => {
    assert(/^[a-zA-Z0-9_-]+$/.test(payload.owner), 'Invalid maintenance owner');
    if (existsSync(leasePath)) {
      const current = json(leasePath);
      if (current.owner !== payload.owner && current.expires >= Date.now()) return false;
    }
    atomic(leasePath, { owner: payload.owner, expires: Date.now() + 40 * 60_000 });
    return true;
  };
  const release = () => {
    if (existsSync(leasePath) && json(leasePath).owner === payload.owner) unlinkSync(leasePath);
  };
  const record = verified => atomic(journalPath, { ...verified, desiredSha: payload.sha, desiredFingerprint: payload.fingerprint, verifiedAt: new Date().toISOString() });
  return { async run() {
    if (payload.mode === 'release') { release(); return { released: true }; }
    if (!lease()) return { busy: true };
    const head = revision();
    const current = await ready().catch(error => { if (payload.mode === 'plan') return null; throw error; });
    const before = { ...current, ...head };
    const previous = existsSync(journalPath) ? json(journalPath) : null;
    if (payload.mode === 'plan') {
      // Full source-tree equality catches cumulative app changes across skipped CI
      // runs. The journal binds the source baseline to the last verified runtime.
      const eligible = current && previous && previous.desiredFingerprint === payload.fingerprint && before.fingerprint === payload.fingerprint && before.app === previous.app && before.identity === previous.identity && before.stateMount === previous.stateMount && before.imageId === previous.imageId;
      if (!current) {
        // Only a full deployment may repair an unavailable runtime, and it must
        // come back with the journaled node identity and state volume.
        assert(previous, 'Tailscale runtime is unavailable and no verified identity baseline exists; restore the sidecar with a Dokploy deployment, then rerun CI');
        assert(stateMount(inspect(cid(payload.project, 'tailscale', true))) === previous.stateMount, 'Tailscale state volume differs from the verified deployment');
      }
      atomic(join(stateDir, `${payload.project}.pending.json`), { owner: payload.owner, before: current ? before : { ...head, identity: previous.identity, stateMount: previous.stateMount }, sha: payload.sha, fingerprint: payload.fingerprint, image: payload.image });
      return { route: eligible ? (previous.image === payload.image ? 'verify' : 'sidecar') : 'full' };
    }
    if (payload.mode === 'audit') {
      try {
        assert(previous && previous.desiredFingerprint === payload.fingerprint, 'Desired source has not completed a verified deployment');
        assert(before.app === previous.app && before.identity === previous.identity && before.stateMount === previous.stateMount, 'Runtime differs from verified deployment');
        await verify(payload.image, previous);
        return { healthy: true, image: payload.image };
      } finally { release(); }
    }
    const pending = json(join(stateDir, `${payload.project}.pending.json`));
    assert(pending.owner === payload.owner && pending.sha === payload.sha && pending.image === payload.image && pending.fingerprint === payload.fingerprint, 'Maintenance request no longer owns its plan');
    if (payload.mode === 'record') {
      try {
        assert(before.sourceSha === payload.sha && before.fingerprint === payload.fingerprint, 'Dokploy did not deploy the validated revision');
        const verified = await verify(payload.image, { ...before, identity: pending.before.identity, stateMount: pending.before.stateMount });
        record(verified); return { healthy: true, route: 'full', image: payload.image };
      } finally { release(); }
    }
    assert(['apply', 'verify'].includes(payload.mode), 'Unknown maintenance operation');
    const baseline = pending.before;
    let changed = false;
    try {
      assertBaseline(baseline);
      assert(before.imageId === baseline.imageId && before.sidecar === baseline.sidecar, 'Sidecar changed since deployment planning');
      if (payload.mode === 'apply') {
        command(['pull', payload.image], { timeout: 180_000 });
        assertBaseline(baseline);
        assert(cid(payload.project, 'tailscale') === baseline.sidecar && inspect(baseline.sidecar).Image === baseline.imageId, 'Sidecar changed while the candidate was being pulled');
        changed = true;
        applyImage(payload.image);
      }
      const verified = await verify(payload.image, changed ? { ...baseline, maintenanceOwner: payload.owner } : baseline);
      record(verified);
      return { healthy: true, route: payload.mode === 'apply' ? 'sidecar' : 'verify', image: payload.image, identityPreserved: true, applicationPreserved: true };
    } catch (error) {
      if (changed) {
        assertBaseline(baseline); // Never undo another operator's application deployment.
        const currentSidecar = cid(payload.project, 'tailscale', true);
        const currentConfig = inspect(currentSidecar);
        const original = currentSidecar === baseline.sidecar && currentConfig.Image === baseline.imageId;
        if (original && currentConfig.State.Running) {
          await verify(baseline.imageId, baseline);
          throw new Error('Sidecar replacement failed; original image remains running and verified');
        }
        assert(original || currentConfig.Config.Labels?.[requestLabel] === payload.owner, 'Sidecar ownership changed; refusing to roll back another operation');
        applyImage(baseline.imageId); // Retain and use the exact prior local image.
        await verify(baseline.imageId, { ...baseline, maintenanceOwner: payload.owner });
        if (previous) atomic(journalPath, previous);
        throw new Error(`Sidecar update failed; prior image restored and verified: ${error.message}`);
      }
      throw error;
    } finally { release(); }
  } };
}

if (process.env.TAILSCALE_MAINTENANCE_PAYLOAD) {
  try {
    const payload = JSON.parse(Buffer.from(process.env.TAILSCALE_MAINTENANCE_PAYLOAD, 'base64').toString());
    const result = await runtime(payload).run();
    console.log(`TAILSCALE_RESULT=${JSON.stringify({ ...result, owner: payload.owner, mode: payload.mode, sha: payload.sha })}`);
  } catch (error) { console.error(`TAILSCALE_FAILURE=${error.message}`); process.exitCode = 1; }
}
