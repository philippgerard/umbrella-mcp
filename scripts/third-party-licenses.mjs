#!/usr/bin/env node
// Regenerate THIRD_PARTY_LICENSES.md from mix.lock and the fetched dependencies.
//
//   mix deps.get
//   node scripts/third-party-licenses.mjs           # rewrite the file
//   node scripts/third-party-licenses.mjs --check   # exit 1 when the file is stale
//   node scripts/third-party-licenses.mjs --check --notices=warn
//                                                   # as above, but a changed
//                                                   # copyright notice only warns
//
// Package names and licences come from mix.lock and each package's Hex metadata
// under deps/. Copyright lines are read from the licence files the packages
// ship, or from the README where the licence file states none. Versions are
// left out on purpose, so the file changes when a package is added, removed, or
// relicensed, and when a package changes the wording of its copyright notice
// (a new year, for example). CI uses --notices=warn so that a notice changed by
// a routine version update does not fail an automated update; the strict check
// belongs to the publication procedure in docs/wiki/README.md.
// Uses only Node built-ins.

import { existsSync, readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const target = join(root, 'THIRD_PARTY_LICENSES.md');
const read = path => readFileSync(join(root, path), 'utf8');

// Licences reviewed for this project. A package under any other licence stops
// the generator so the new terms are read before the file is regenerated.
const REVIEWED = new Set(['Apache-2.0', 'MIT', 'BSD-2-Clause', 'BSD-3-Clause', 'ISC', 'LGPL-3.0', 'OFL-1.1']);

// Git dependencies carry no Hex metadata.
const GIT_LICENSES = { heroicons: { licenses: ['MIT'], copyright: ['Copyright (c) Tailwind Labs, Inc.'] } };

function lockedPackages() {
  const packages = new Map();
  for (const line of read('mix.lock').split('\n')) {
    const entry = line.match(/^\s*"([^"]+)": \{:(hex|git),/);
    if (!entry) continue;
    const requires = [...line.matchAll(/\{:(\w+), "[^"]*", \[hex: :\w+, repo: "[^"]*", optional: false\]\}/g)].map(m => m[1]);
    packages.set(entry[1], { name: entry[1], source: entry[2], requires });
  }
  return packages;
}

// Direct dependencies declared by the umbrella and its apps, with the scope the
// declaration gives them.
function declaredScopes() {
  const scopes = new Map();
  for (const file of ['mix.exs', 'apps/mcp/mix.exs', 'apps/mcp_web/mix.exs']) {
    const body = read(file).split('\n').filter(line => !line.trim().startsWith('#')).join('\n');
    for (const match of body.matchAll(/\{:(\w+),([^{}]*(?:\{[^{}]*\}[^{}]*)*)\}/g)) {
      const [, name, options] = match;
      if (/in_umbrella:/.test(options)) continue;
      const scope = /only:/.test(options) ? 'dev' : /runtime:|compile: false/.test(options) ? 'build' : 'production';
      const previous = scopes.get(name);
      if (previous !== 'production') scopes.set(name, previous === 'build' && scope === 'dev' ? 'build' : scope);
    }
  }
  return scopes;
}

function closure(packages, roots) {
  const seen = new Set();
  const visit = name => {
    if (seen.has(name) || !packages.has(name)) return;
    seen.add(name);
    packages.get(name).requires.forEach(visit);
  };
  roots.forEach(visit);
  return seen;
}

function licenses(name, source) {
  if (source === 'git') return GIT_LICENSES[name]?.licenses ?? fail(`no licence recorded for git dependency ${name}`);
  const metadata = join(root, 'deps', name, 'hex_metadata.config');
  if (!existsSync(metadata)) fail(`deps/${name} is missing; run mix deps.get first`);
  const field = readFileSync(metadata, 'utf8').match(/\{<<"licenses">>,\s*\[([^\]]*)\]\}/);
  const found = field ? [...field[1].matchAll(/<<"([^"]+)"(?:\/utf8)?>>/g)].map(m => m[1]) : [];
  return found.length ? found : fail(`${name} declares no licence in its Hex metadata`);
}

// Copyright lines come from the licence files a package ships. Some packages
// state their copyright only in the README, so that is read when the licence
// files give nothing.
function copyrightLines(name, source) {
  if (source === 'git') return GIT_LICENSES[name].copyright;
  const dir = join(root, 'deps', name);
  const files = readdirSync(dir, { withFileTypes: true })
    .filter(entry => entry.isFile())
    .map(entry => entry.name)
    .sort();
  for (const pattern of [/^(licen[sc]e|copying|notice)/i, /^readme/i]) {
    const lines = new Set();
    for (const file of files.filter(f => pattern.test(f))) {
      for (const raw of readFileSync(join(dir, file), 'utf8').split(/\r?\n/)) {
        const notice = copyrightNotice(raw);
        if (notice) lines.add(notice);
      }
    }
    if (lines.size) {
      const found = [...lines];
      return found.length > 4 ? [...found.slice(0, 4), `and ${found.length - 4} more in the package`] : found;
    }
  }
  return [];
}

function copyrightNotice(raw) {
  let line = raw
    .replace(/<[^<>\s]*@[^<>\s]*>/g, '') // contact addresses are not part of the notice
    .replace(/\[([^\]]*)\]\([^)]*\)/g, '$1') // keep the text of a Markdown link
    .replace(/[*#>`]/g, '')
    .replace(/\s+/g, ' ')
    .replace(/ ([.,;])/g, '$1')
    .replace(/\\+\s*$/, '') // Markdown hard line break
    .trim();
  // "Project is copyright (c) 2019 Holder." states the notice mid-sentence.
  const start = line.search(/\bcopyright (?:\(c\) |© )?\d{4}/i);
  if (!/^Copyright\b/i.test(line)) {
    if (start < 0) return null;
    line = `C${line.slice(start + 1)}`;
  }
  if (!/\d{4}/.test(line)) return null;
  if (/\[yyyy\]|\{yyyy\}|\[name of copyright owner\]|Free Software Foundation/i.test(line)) return null;
  // A removed address can leave "2025 aka name" behind.
  line = line.replace(/(\d{4}) aka /, '$1 ');
  // Drop sentence punctuation, but keep the period of "Inc." and the like.
  return /\b(Inc|Ltd|Co|Corp|LLC)\.$/.test(line) ? line : line.replace(/[.,]$/, '');
}

function fail(message) {
  console.error(`third-party-licenses: ${message}`);
  process.exit(1);
}

function render() {
  const packages = lockedPackages();
  const scopes = declaredScopes();
  const rootsFor = scope => [...scopes].filter(([, s]) => s === scope).map(([name]) => name);
  const production = closure(packages, rootsFor('production'));
  const build = closure(packages, rootsFor('build'));

  const rows = [...packages.values()]
    .sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0)) // code point order, not locale order
    .map(pkg => {
      const found = licenses(pkg.name, pkg.source);
      const unknown = found.filter(l => !REVIEWED.has(l));
      if (unknown.length) fail(`${pkg.name} uses a licence that has not been reviewed: ${unknown.join(', ')}`);
      const scope = production.has(pkg.name) ? 'production' : build.has(pkg.name) ? 'build' : 'development and test';
      const notice = copyrightLines(pkg.name, pkg.source).join('; ') || 'none stated in the licence file or README';
      const link = pkg.source === 'git' ? 'https://github.com/tailwindlabs/heroicons' : `https://hex.pm/packages/${pkg.name}`;
      return `| [${pkg.name}](${link}) | ${found.join(' and ')} | ${scope} | ${notice.replace(/\|/g, '\\|')} |`;
    });

  return `${HEADER}
## Hex and git dependencies

Scope says where a package is used: \`production\` packages are compiled into the
release, \`build\` packages are used only while assets are built, and
\`development and test\` packages never reach a release. One build package still
reaches a release: the heroicons icons the Console uses are embedded in the
built stylesheet, so the heroicons notice belongs with a distributed release.

The copyright notice is taken from the licence file each package ships, or from
its README where the licence file states none.

| Package | Licence | Scope | Copyright notice |
|---|---|---|---|
${rows.join('\n')}

${FOOTER}`;
}

const HEADER = `# Third-party licences

mcp_umbrella is licensed under the Apache License, Version 2.0 (see \`LICENSE\`
and \`NOTICE\`). It depends on, and in a few places includes, software and data
from other projects. This file lists them with their licences.

The dependency table is generated: run \`node scripts/third-party-licenses.mjs\`
after \`mix deps.get\` whenever a dependency is added, removed, or relicensed, or
changes its copyright notice. The sections after the table are maintained by
hand in that script.
`;

const FOOTER = `## Components that need attention

- **anubis_mcp (LGPL-3.0-or-later).** The MCP server is built on this library and
  uses it unmodified as a Hex dependency. No Anubis source file is copied into
  this repository. Anyone who distributes a built release or container image
  must pass on the LGPL-3.0 licence text and the GPL-3.0 text it builds on,
  state that the library is used, and let recipients run the application with a
  modified version of the library; publishing the complete source and build
  files, as this repository does, provides for the last point.
- **libvips bundle.** The \`vix\` package downloads a prebuilt libvips at compile
  time (from the \`sharp-libvips\` builds of the vix author) and places it in the
  release. That bundle contains libraries under LGPL-3.0 and other licences
  (libvips, glib, pango, librsvg, libheif, libexif, cairo and more); its
  \`THIRD-PARTY-NOTICES.md\` lists them. Nothing from it is stored in this
  repository.
- **Fonts.** \`image\` ships Anton and \`oban_web\` ships Inter, both under the SIL
  Open Font License 1.1. They reach a release through those packages. The
  Anton notice is in the \`image\` row above. \`oban_web\` ships the Inter font
  file without a licence file; its notice is "Copyright (c) 2016 The Inter
  Project Authors (https://github.com/rsms/inter)".
- **SQLite** (inside \`exqlite\`) and the **IANA time zone database** (inside
  \`tz\`) are in the public domain.

## Files included in this repository

| Path | Origin | Licence | Copyright notice |
|---|---|---|---|
| \`apps/mcp_web/assets/vendor/daisyui.js\`, \`daisyui-theme.js\` | daisyUI | MIT | Copyright (c) 2020 Pouya Saadeghi |
| \`apps/mcp_web/assets/vendor/topbar.js\` | topbar | MIT | Copyright (c) 2026 Buu Nguyen |
| \`apps/mcp_web/assets/vendor/heroicons.js\` and generated application scaffolding | Phoenix Framework project generator | MIT | Copyright (c) 2014 Chris McCord |
| \`transfer_if_open/3\` in \`apps/mcp/lib/mcp/finch/private_http.ex\` | Finch | MIT | Copyright (c) 2020 Christopher Jon Keathley & Nico Daniel Piderman |
| \`apps/mcp/priv/data/iata_airports.tsv\` | OurAirports data | The Unlicense (public domain) | none |

## Tools and services used but not included

- Asset builds download the **esbuild** and **Tailwind CSS** command-line
  programs (both MIT). Neither is part of a release.
- The container build starts from Debian and Erlang/OTP and Elixir (both
  Apache-2.0) base images. A built image therefore also contains Debian
  packages under their own licences, including GPL and LGPL packages; Debian's
  copyright files stay in the image under \`/usr/share/doc\`.
- Data fetched at run time stays under its provider's terms. Weather and
  geocoding data come from Open-Meteo (CC BY 4.0; the free service is for
  non-commercial use) and food data from Open Food Facts (Open Database
  License). Every other integration needs the operator's own account with that
  provider and is subject to that provider's terms. The integrations are
  unofficial and not endorsed by the providers.

## Distributing a built release or image

This repository distributes source only. A built release contains the compiled
packages above without their licence files, because a Mix release copies only
compiled code and \`priv\` directories. Anyone who distributes a built release or
container image should include this file, \`LICENSE\`, \`NOTICE\`, the licence and
\`NOTICE\` files of the packages in \`deps/\` (telemetry and telemetry_poller ship a
\`NOTICE\`), the LGPL-3.0 and GPL-3.0 texts, the SIL Open Font License text, and
the libvips bundle's notices. Where the texts are found is described under
"Licence texts" below.

## Licence texts

The Apache License 2.0 is in \`LICENSE\`. The LGPL-3.0 and SIL Open Font License
texts ship inside the packages that use them (\`deps/anubis_mcp/LICENSE\` and
\`deps/image/LICENSE.md\` after \`mix deps.get\`). The GPL-3.0 text, which the
LGPL-3.0 incorporates, is in none of the fetched packages; take it from
<https://www.gnu.org/licenses/gpl-3.0.txt>. The permissive licences that
require their text to accompany copies follow; each applies with the copyright
notice given for the package or file above.

### MIT License

Permission is hereby granted, free of charge, to any person obtaining a copy of
this software and associated documentation files (the "Software"), to deal in
the Software without restriction, including without limitation the rights to
use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of
the Software, and to permit persons to whom the Software is furnished to do so,
subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS
FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER
IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN
CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

### BSD 2-Clause License

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright notice, this
   list of conditions and the following disclaimer.
2. Redistributions in binary form must reproduce the above copyright notice,
   this list of conditions and the following disclaimer in the documentation
   and/or other materials provided with the distribution.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND
ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE FOR
ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES
(INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES;
LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON
ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
(INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

### BSD 3-Clause License

The BSD 2-Clause text above applies with this additional condition:

3. Neither the name of the copyright holder nor the names of its contributors
   may be used to endorse or promote products derived from this software
   without specific prior written permission.

### ISC License

Permission to use, copy, modify, and/or distribute this software for any
purpose with or without fee is hereby granted, provided that the above
copyright notice and this permission notice appear in all copies.

THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES WITH
REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF MERCHANTABILITY AND
FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR ANY SPECIAL, DIRECT,
INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES WHATSOEVER RESULTING FROM LOSS
OF USE, DATA OR PROFITS, WHETHER IN AN ACTION OF CONTRACT, NEGLIGENCE OR OTHER
TORTIOUS ACTION, ARISING OUT OF OR IN CONNECTION WITH THE USE OR PERFORMANCE OF
THIS SOFTWARE.
`;

const output = render();

// A dependency row with its copyright notice cell blanked, so two documents can
// be compared apart from the notices.
const withoutNotice = line => line.replace(/^(\| \[[^\]]+\]\([^)]*\) \| [^|]* \| [^|]* \|) .* \|$/, '$1');

function differingLines(current, expected) {
  const have = new Set(current);
  const want = new Set(expected);
  const clip = line => (line.length > 220 ? `${line.slice(0, 220)}...` : line);
  return [
    ...current.filter(line => !want.has(line)).map(line => `  - ${clip(line)}`),
    ...expected.filter(line => !have.has(line)).map(line => `  + ${clip(line)}`),
  ].slice(0, 40);
}

if (process.argv.includes('--check')) {
  const fix = 'Run mix deps.get, then node scripts/third-party-licenses.mjs, and commit the result.';
  const current = (existsSync(target) ? readFileSync(target, 'utf8') : '').replace(/\r\n/g, '\n').split('\n');
  const expected = output.split('\n');
  const structural = differingLines(current.map(withoutNotice), expected.map(withoutNotice));
  if (structural.length) {
    fail(`THIRD_PARTY_LICENSES.md is stale (- in the file, + expected):\n${structural.join('\n')}\n${fix}`);
  }
  const notices = differingLines(current, expected);
  if (notices.length) {
    const message = `copyright notices in THIRD_PARTY_LICENSES.md are stale (- in the file, + expected):\n${notices.join('\n')}\n${fix}`;
    if (!process.argv.includes('--notices=warn')) fail(message);
    if (process.env.GITHUB_ACTIONS) {
      console.log(`::warning file=THIRD_PARTY_LICENSES.md::Copyright notices are stale. ${fix}`);
    }
    console.error(`third-party-licenses: warning: ${message}`);
  }
} else {
  writeFileSync(target, output);
}
