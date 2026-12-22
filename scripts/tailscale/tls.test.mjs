import test, { before, after } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { execFileSync } from 'node:child_process';
import { EventEmitter, once } from 'node:events';
import { PassThrough } from 'node:stream';
import net from 'node:net';
import tls from 'node:tls';
import { probeThroughPeer } from './lifecycle.mjs';

let directory, certificate, key;
before(() => {
  directory = mkdtempSync(join(tmpdir(), 'tailscale-tls-test-'));
  execFileSync('openssl', ['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1', '-keyout', join(directory, 'key.pem'), '-out', join(directory, 'cert.pem'), '-subj', '/CN=service.example.test', '-addext', 'subjectAltName=DNS:service.example.test'], { stdio: 'ignore' });
  certificate = readFileSync(join(directory, 'cert.pem'));
  key = readFileSync(join(directory, 'key.pem'));
});
after(() => rmSync(directory, { recursive: true, force: true }));

async function endpoint(t, response = 'HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n') {
  let received = '', closed = false;
  const server = tls.createServer({ key, cert: certificate }, socket => {
    socket.on('error', () => {});
    socket.on('data', bytes => { received += bytes.toString(); if (response !== null) socket.end(response); });
  });
  server.on('tlsClientError', () => {});
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => new Promise(resolve => server.close(resolve)));
  const calls = [];
  const spawnProcess = (command, args) => {
    calls.push([command, args]);
    const stream = net.connect(server.address().port, '127.0.0.1');
    const child = new EventEmitter();
    stream.on('error', () => {});
    child.stdout = stream; child.stdin = stream; child.stderr = new PassThrough();
    child.kill = () => { closed = true; stream.destroy(); return true; };
    return child;
  };
  const target = { Self: { DNSName: 'service.example.test.' }, TailscaleIPs: ['fd7a:115c:a1e0::1', '100.64.0.7'] };
  const connect = options => tls.connect({ ...options, ca: certificate });
  return { calls, target, spawnProcess, connect, received: () => received, closed: () => closed };
}

test('peer canary validates real TLS and sends the intended Host/path over the tailnet transport', async t => {
  const fixture = await endpoint(t);
  await probeThroughPeer('peer-container', fixture.target, '/healthz', fixture);
  assert.deepEqual(fixture.calls, [['docker', ['exec', '-i', 'peer-container', 'tailscale', 'nc', '100.64.0.7', '443']]]);
  assert.match(fixture.received(), /^GET \/healthz HTTP\/1\.1\r\nHost: service\.example\.test\r\n/);
  assert.equal(fixture.closed(), true);
});

test('peer canary rejects a real certificate for a different hostname', async t => {
  const fixture = await endpoint(t);
  fixture.target.Self.DNSName = 'wrong.example.test.';
  await assert.rejects(probeThroughPeer('peer-container', fixture.target, '/healthz', fixture), /TLS or transport failed/);
  assert.equal(fixture.received(), '');
  assert.equal(fixture.closed(), true);
});

test('peer canary rejects an untrusted certificate', async t => {
  const fixture = await endpoint(t);
  await assert.rejects(probeThroughPeer('peer-container', fixture.target, '/healthz', { ...fixture, connect: tls.connect }), /TLS or transport failed/);
  assert.equal(fixture.received(), '');
});

test('HTTP failure and oversized responses fail the canary and release the transport', async t => {
  for (const response of ['HTTP/1.1 503 Service Unavailable\r\n\r\n', 'x'.repeat(4097)]) {
    const fixture = await endpoint(t, response);
    await assert.rejects(probeThroughPeer('peer-container', fixture.target, '/healthz', fixture), /not HTTP 200|exceeded limit/);
    assert.equal(fixture.closed(), true);
  }
});

test('an unresponsive private endpoint hits the deadline and tears down its transport', async t => {
  const fixture = await endpoint(t, null);
  await assert.rejects(probeThroughPeer('peer-container', fixture.target, '/healthz', { ...fixture, timeout: 50 }), /timed out/);
  assert.equal(fixture.closed(), true);
});

test('invalid health paths are rejected before any transport is started', async () => {
  let started = false;
  await assert.rejects(probeThroughPeer('peer', { Self: { DNSName: 'service.example.test' }, TailscaleIPs: ['100.64.0.7'] }, '/healthz\r\nInjected: yes', { spawnProcess: () => { started = true; } }), /Invalid private health target/);
  assert.equal(started, false);
});
