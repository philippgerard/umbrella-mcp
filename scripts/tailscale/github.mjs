import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { assert, imagePin, imageOnly, validateImage } from './lifecycle.mjs';

export async function api(path, { method = 'GET', body, token = process.env.GH_TOKEN, request = fetch } = {}) {
  assert(token, 'GitHub token missing');
  const response = await request(`https://api.github.com${path}`, {
    method, headers: { authorization: `Bearer ${token}`, accept: 'application/vnd.github+json', 'x-github-api-version': '2022-11-28', 'content-type': 'application/json' },
    ...(body ? { body: JSON.stringify(body) } : {}), signal: AbortSignal.timeout(30_000),
  });
  assert(response.ok, `GitHub request failed (${response.status})`);
  return response.status === 204 ? null : response.json();
}
export async function currentRevision(repo, call = api, branch = 'main') {
  return (await call(`/repos/${repo}/git/ref/heads/${branch}`)).object.sha;
}
// With force disabled, GitHub accepts only a fast-forward of the deployment branch.
export async function promote(repo, branch, sha, { call = api } = {}) {
  if (await currentRevision(repo, call, branch) !== sha) {
    try { await call(`/repos/${repo}/git/refs/heads/${branch}`, { method: 'PATCH', body: { sha, force: false } }); }
    catch (error) { if (await currentRevision(repo, call, branch) !== sha) throw error; }
  }
  assert(await currentRevision(repo, call, branch) === sha, 'Validated deployment branch does not point to the approved revision');
}
export async function activeRollout(repo, sha, { call = api, now = Date.now() } = {}) {
  const { workflow_runs: runs } = await call(`/repos/${repo}/actions/workflows/ci.yml/runs?head_sha=${sha}&per_page=100`);
  return runs.some(run => {
    const age = now - Date.parse(run.run_started_at || run.created_at);
    return run.head_sha === sha && ['push', 'workflow_dispatch'].includes(run.event) &&
      run.status !== 'completed' && Number.isFinite(age) && age >= 0 && age < 60 * 60_000;
  });
}
export function eligibleRun(run, repo, jobNames, jobs) {
  return run.path === '.github/workflows/ci.yml' && run.repository?.full_name === repo &&
    run.event === 'pull_request' && run.status === 'completed' && run.conclusion === 'success' &&
    run.actor?.login === 'dependabot[bot]' && jobNames.every(name => jobs.some(job => job.name === name && job.conclusion === 'success'));
}
const eligiblePr = (pr, repo, sha) => pr.user?.login === 'dependabot[bot]' && pr.head?.sha === sha && pr.head?.repo?.full_name === repo && pr.base?.repo?.full_name === repo && pr.base.ref === 'main' && !pr.draft;
const automationMerge = (pr, repo, sha) => pr.merged && pr.merged_by?.login === 'github-actions[bot]' && eligiblePr(pr, repo, sha);
export async function adopt({ repo, runId, requiredJobs }, { call = api, validate = validateImage, sleep = ms => new Promise(resolve => setTimeout(resolve, ms)) } = {}) {
  const run = await call(`/repos/${repo}/actions/runs/${runId}`);
  const jobs = await call(`/repos/${repo}/actions/runs/${runId}/attempts/${run.run_attempt}/jobs?per_page=100`);
  if (!eligibleRun(run, repo, requiredJobs, jobs.jobs)) return { adopted: false, reason: 'ineligible validation run' };
  const prs = await call(`/repos/${repo}/commits/${run.head_sha}/pulls?per_page=100`);
  const matches = prs.filter(pr => eligiblePr(pr, repo, run.head_sha));
  if (matches.length !== 1) return { adopted: false, reason: 'no unique current dependency PR' };
  let pr = await call(`/repos/${repo}/pulls/${matches[0].number}`);
  if (!eligiblePr(pr, repo, run.head_sha)) return { adopted: false, reason: 'PR authority changed' };
  let mergeSha;
  if (pr.merged) {
    // Recovery after the merge succeeded but dispatch failed. Only our own merge
    // of this exact validated bot head may be resumed.
    if (!automationMerge(pr, repo, run.head_sha)) return { adopted: false, reason: 'not an automation-owned merge' };
    mergeSha = pr.merge_commit_sha;
  } else {
    if (pr.state !== 'open') return { adopted: false, reason: 'PR changed' };
    const base = await currentRevision(repo, call);
    const comparison = await call(`/repos/${repo}/compare/${base}...${run.head_sha}`);
    if (comparison.behind_by !== 0 || comparison.files?.length !== 1 || comparison.files[0].filename !== 'docker-compose.yml' || comparison.files[0].status !== 'modified' || comparison.files[0].previous_filename) return { adopted: false, reason: 'not a current image-only change' };
    const manifest = async sha => {
      const file = await call(`/repos/${repo}/contents/docker-compose.yml?ref=${sha}`);
      assert(file.type === 'file' && file.encoding === 'base64', 'Expected a regular Compose manifest');
      return Buffer.from(file.content, 'base64').toString();
    };
    const [before, after] = await Promise.all([manifest(base), manifest(run.head_sha)]);
    if (!imageOnly(before, after)) return { adopted: false, reason: 'changes beyond the image pin' };
    await validate(imagePin(after), { current: true });
    // Ensure the immutable path has the same mode; a symlink is not a manifest.
    const mode = async sha => (await call(`/repos/${repo}/git/trees/${sha}`)).tree.find(entry => entry.path === 'docker-compose.yml');
    const [oldMode, newMode] = await Promise.all([mode(base), mode(run.head_sha)]);
    assert(oldMode?.mode === '100644' && newMode?.mode === '100644', 'Compose file mode changed');
    pr = await call(`/repos/${repo}/pulls/${pr.number}`);
    if (pr.state !== 'open' || !eligiblePr(pr, repo, run.head_sha) || await currentRevision(repo, call) !== base) return { adopted: false, reason: 'base or head moved' };
    try {
      const result = await call(`/repos/${repo}/pulls/${pr.number}/merge`, { method: 'PUT', body: { sha: run.head_sha, merge_method: 'squash' } });
      assert(result.merged && /^[a-f0-9]{40}$/.test(result.sha), 'Dependency merge was refused');
      mergeSha = result.sha;
    } catch (error) {
      const reconciled = await call(`/repos/${repo}/pulls/${pr.number}`);
      if (!automationMerge(reconciled, repo, run.head_sha)) throw error;
      mergeSha = reconciled.merge_commit_sha;
    }
  }
  if (await currentRevision(repo, call) !== mergeSha) return { adopted: true, dispatched: false, reason: 'newer main revision must pass its own CI' };
  let lastError;
  for (let attempt = 0; attempt < 3; attempt++) {
    try {
      await call(`/repos/${repo}/actions/workflows/ci.yml/dispatches`, { method: 'POST', body: { ref: 'main', inputs: { expected_sha: mergeSha } } });
      return { adopted: true, dispatched: true, sha: mergeSha };
    } catch (error) { lastError = error; if (attempt < 2) await sleep(3000); }
  }
  throw lastError;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  try {
    const config = JSON.parse(readFileSync(new URL('./config.json', import.meta.url)));
    const event = JSON.parse(readFileSync(process.env.GITHUB_EVENT_PATH));
    console.log(JSON.stringify(await adopt({ repo: process.env.GITHUB_REPOSITORY, runId: event.workflow_run.id, requiredJobs: config.requiredJobs })));
  } catch (error) { console.error(error.message); process.exitCode = 1; }
}
