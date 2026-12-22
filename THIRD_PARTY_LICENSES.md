# Third-party licences

umbrella-mcp is licensed under the Apache License, Version 2.0 (see `LICENSE`
and `NOTICE`). It depends on, and in a few places includes, software and data
from other projects. This file lists them with their licences.

The dependency table is generated: run `node scripts/third-party-licenses.mjs`
after `mix deps.get` whenever a dependency is added, removed, or relicensed, or
changes its copyright notice. The sections after the table are maintained by
hand in that script.

## Hex and git dependencies

Scope says where a package is used: `production` packages are compiled into the
release, `build` packages are used only while assets are built, and
`development and test` packages never reach a release. One build package still
reaches a release: the heroicons icons the Console uses are embedded in the
built stylesheet, so the heroicons notice belongs with a distributed release.

The copyright notice is taken from the licence file each package ships, or from
its README where the licence file states none.

| Package | Licence | Scope | Copyright notice |
|---|---|---|---|
| [anubis_mcp](https://hex.pm/packages/anubis_mcp) | LGPL-3.0 | production | Copyright (C) 2025 zoedsoupe |
| [asn1_compiler](https://hex.pm/packages/asn1_compiler) | MIT | production | Copyright (c) 2017 Orther Mulelid-Tynes Technologies Inc. |
| [bandit](https://hex.pm/packages/bandit) | MIT | production | Copyright (c) 2020 Mat Trudel |
| [cbor](https://hex.pm/packages/cbor) | MIT | production | Copyright (c) 2019 Thomas Cioppettini |
| [cc_precompiler](https://hex.pm/packages/cc_precompiler) | Apache-2.0 | production | none stated in the licence file or README |
| [cloak](https://hex.pm/packages/cloak) | MIT | production | Copyright (c) 2015 Daniel Berkompas |
| [cloak_ecto](https://hex.pm/packages/cloak_ecto) | MIT | production | Copyright (c) 2018 Daniel Berkompas |
| [color](https://hex.pm/packages/color) | Apache-2.0 | production | Copyright 2026 Kip Cole |
| [db_connection](https://hex.pm/packages/db_connection) | Apache-2.0 | production | Copyright 2015 James Fish |
| [decimal](https://hex.pm/packages/decimal) | Apache-2.0 | production | Copyright 2013 Eric Meadows-Jönsson |
| [dns_cluster](https://hex.pm/packages/dns_cluster) | MIT | production | Copyright (c) 2023 Chris McCord |
| [ecto](https://hex.pm/packages/ecto) | Apache-2.0 | production | Copyright (c) 2020 Dashbit; Copyright (c) 2013 Plataformatec |
| [ecto_sql](https://hex.pm/packages/ecto_sql) | Apache-2.0 | production | Copyright (c) 2012 Plataformatec; Copyright (c) 2020 Dashbit |
| [ecto_sqlite3](https://hex.pm/packages/ecto_sqlite3) | MIT | production | Copyright (c) 2021 Matthew A. Johnston |
| [elixir_make](https://hex.pm/packages/elixir_make) | Apache-2.0 | production | none stated in the licence file or README |
| [esbuild](https://hex.pm/packages/esbuild) | MIT | build | Copyright (c) 2021 Wojtek Mach, José Valim |
| [ex_aws](https://hex.pm/packages/ex_aws) | MIT | production | Copyright (c) 2014 CargoSense, Inc. |
| [ex_aws_s3](https://hex.pm/packages/ex_aws_s3) | MIT | production | Copyright (c) 2014 CargoSense, Inc. |
| [excoveralls](https://hex.pm/packages/excoveralls) | MIT | development and test | Copyright (c) 2013-present, parroty |
| [exqlite](https://hex.pm/packages/exqlite) | MIT | production | Copyright (c) 2021 Matthew A. Johnston |
| [file_system](https://hex.pm/packages/file_system) | Apache-2.0 | development and test | none stated in the licence file or README |
| [finch](https://hex.pm/packages/finch) | MIT | production | Copyright (c) 2020 Christopher Jon Keathley & Nico Daniel Piderman |
| [fine](https://hex.pm/packages/fine) | Apache-2.0 | development and test | Copyright (c) 2025 Dashbit |
| [gen_smtp](https://hex.pm/packages/gen_smtp) | BSD-2-Clause | production | Copyright 2009-2011 Andrew Thompson. All rights reserved |
| [heroicons](https://github.com/tailwindlabs/heroicons) | MIT | build | Copyright (c) Tailwind Labs, Inc. |
| [hpax](https://hex.pm/packages/hpax) | Apache-2.0 | production | Copyright 2021 Eric Meadows-Jönsson and Andrea Leopardi |
| [image](https://hex.pm/packages/image) | Apache-2.0 and OFL-1.1 | production | Copyright 2022-2024 Kip Cole; Copyright 2020 The Anton Project Authors (https://github.com/googlefonts/AntonFont.git) |
| [jason](https://hex.pm/packages/jason) | Apache-2.0 | production | Copyright (c) 2017-present Michał Muskała |
| [lazy_html](https://hex.pm/packages/lazy_html) | Apache-2.0 | development and test | Copyright (c) 2025 Dashbit |
| [mime](https://hex.pm/packages/mime) | Apache-2.0 | production | Copyright (c) 2016 Plataformatec |
| [mint](https://hex.pm/packages/mint) | Apache-2.0 | production | Copyright 2018 Eric Meadows-Jönsson and Andrea Leopardi |
| [nimble_options](https://hex.pm/packages/nimble_options) | Apache-2.0 | production | Copyright 2020 Dashbit |
| [nimble_pool](https://hex.pm/packages/nimble_pool) | Apache-2.0 | production | Copyright 2019 Plataformatec; Copyright 2020 Dashbit |
| [oban](https://hex.pm/packages/oban) | Apache-2.0 | production | Copyright 2019 Parker Selbert |
| [oban_met](https://hex.pm/packages/oban_met) | Apache-2.0 | production | Copyright 2025 The Oban Team |
| [oban_web](https://hex.pm/packages/oban_web) | Apache-2.0 | production | Copyright 2025 The Oban Team |
| [peri](https://hex.pm/packages/peri) | MIT | production | Copyright 2024 zoedsoupe |
| [phoenix](https://hex.pm/packages/phoenix) | MIT | production | Copyright (c) 2014 Chris McCord |
| [phoenix_ecto](https://hex.pm/packages/phoenix_ecto) | MIT | production | Copyright (c) 2015 Chris McCord |
| [phoenix_html](https://hex.pm/packages/phoenix_html) | MIT | production | Copyright (c) 2014 Chris McCord |
| [phoenix_live_dashboard](https://hex.pm/packages/phoenix_live_dashboard) | MIT | production | Copyright (c) 2019 Michael Crumm, Chris McCord, José Valim |
| [phoenix_live_reload](https://hex.pm/packages/phoenix_live_reload) | MIT | development and test | none stated in the licence file or README |
| [phoenix_live_view](https://hex.pm/packages/phoenix_live_view) | MIT | production | Copyright (c) 2018 Chris McCord |
| [phoenix_pubsub](https://hex.pm/packages/phoenix_pubsub) | MIT | production | Copyright (c) 2014 Chris McCord |
| [phoenix_template](https://hex.pm/packages/phoenix_template) | MIT | production | Copyright (c) 2014 Chris McCord |
| [plug](https://hex.pm/packages/plug) | Apache-2.0 | production | Copyright (c) 2013 Plataformatec |
| [plug_crypto](https://hex.pm/packages/plug_crypto) | Apache-2.0 | production | Copyright (c) 2018 Plataformatec |
| [ranch](https://hex.pm/packages/ranch) | ISC | production | Copyright (c) 2011-2026, Loïc Hoguin |
| [sobelow](https://hex.pm/packages/sobelow) | Apache-2.0 | development and test | none stated in the licence file or README |
| [sweet_xml](https://hex.pm/packages/sweet_xml) | MIT | production | Copyright (c) 2014 Frank Liu |
| [tailwind](https://hex.pm/packages/tailwind) | MIT | build | Copyright (c) 2021 Wojtek Mach, José Valim |
| [telemetry](https://hex.pm/packages/telemetry) | Apache-2.0 | production | Copyright (c) 2018, Chris McCord and Erlang Solutions |
| [telemetry_metrics](https://hex.pm/packages/telemetry_metrics) | Apache-2.0 | production | Copyright (c) 2019 Erlang Ecosystem Foundation and Erlang Solutions |
| [telemetry_poller](https://hex.pm/packages/telemetry_poller) | Apache-2.0 | production | Copyright (c) 2018, Chris McCord and Erlang Solutions |
| [thousand_island](https://hex.pm/packages/thousand_island) | MIT | production | Copyright (c) 2018 Mat Trudel |
| [tz](https://hex.pm/packages/tz) | Apache-2.0 | production | Copyright 2020 Mathieu Decaffmeyer |
| [vix](https://hex.pm/packages/vix) | MIT | production | Copyright (c) 2020 Akash Hiremath |
| [wax_](https://hex.pm/packages/wax_) | Apache-2.0 | production | none stated in the licence file or README |
| [websock](https://hex.pm/packages/websock) | MIT | production | Copyright (c) 2022 Mat Trudel |
| [websock_adapter](https://hex.pm/packages/websock_adapter) | MIT | production | Copyright (c) 2022 Mat Trudel |
| [x509](https://hex.pm/packages/x509) | BSD-3-Clause | production | Copyright (c) 2016, Bram Verburg |

## Components that need attention

- **anubis_mcp (LGPL-3.0-or-later).** The MCP server is built on this library and
  uses it unmodified as a Hex dependency. No Anubis source file is copied into
  this repository. Anyone who distributes a built release or container image
  must pass on the LGPL-3.0 licence text and the GPL-3.0 text it builds on,
  state that the library is used, and let recipients run the application with a
  modified version of the library; publishing the complete source and build
  files, as this repository does, provides for the last point.
- **libvips bundle.** The `vix` package downloads a prebuilt libvips at compile
  time (from the `sharp-libvips` builds of the vix author) and places it in the
  release. That bundle contains libraries under LGPL-3.0 and other licences
  (libvips, glib, pango, librsvg, libheif, libexif, cairo and more); its
  `THIRD-PARTY-NOTICES.md` lists them. Nothing from it is stored in this
  repository.
- **Fonts.** `image` ships Anton and `oban_web` ships Inter, both under the SIL
  Open Font License 1.1. They reach a release through those packages. The
  Anton notice is in the `image` row above. `oban_web` ships the Inter font
  file without a licence file; its notice is "Copyright (c) 2016 The Inter
  Project Authors (https://github.com/rsms/inter)".
- **SQLite** (inside `exqlite`) and the **IANA time zone database** (inside
  `tz`) are in the public domain.

## Files included in this repository

| Path | Origin | Licence | Copyright notice |
|---|---|---|---|
| `apps/mcp_web/assets/vendor/daisyui.js`, `daisyui-theme.js` | daisyUI | MIT | Copyright (c) 2020 Pouya Saadeghi |
| `apps/mcp_web/assets/vendor/topbar.js` | topbar | MIT | Copyright (c) 2026 Buu Nguyen |
| `apps/mcp_web/assets/vendor/heroicons.js` and generated application scaffolding | Phoenix Framework project generator | MIT | Copyright (c) 2014 Chris McCord |
| `transfer_if_open/3` in `apps/mcp/lib/mcp/finch/private_http.ex` | Finch | MIT | Copyright (c) 2020 Christopher Jon Keathley & Nico Daniel Piderman |
| `apps/mcp/priv/data/iata_airports.tsv` | OurAirports data | The Unlicense (public domain) | none |

## Tools and services used but not included

- Asset builds download the **esbuild** and **Tailwind CSS** command-line
  programs (both MIT). Neither is part of a release.
- The container build starts from Debian and Erlang/OTP and Elixir (both
  Apache-2.0) base images. A built image therefore also contains Debian
  packages under their own licences, including GPL and LGPL packages; Debian's
  copyright files stay in the image under `/usr/share/doc`.
- Data fetched at run time stays under its provider's terms. Weather and
  geocoding data come from Open-Meteo (CC BY 4.0; the free service is for
  non-commercial use) and food data from Open Food Facts (Open Database
  License). Every other integration needs the operator's own account with that
  provider and is subject to that provider's terms. The integrations are
  unofficial and not endorsed by the providers.

## Distributing a built release or image

This repository distributes source only. A built release contains the compiled
packages above without their licence files, because a Mix release copies only
compiled code and `priv` directories. Anyone who distributes a built release or
container image should include this file, `LICENSE`, `NOTICE`, the licence and
`NOTICE` files of the packages in `deps/` (telemetry and telemetry_poller ship a
`NOTICE`), the LGPL-3.0 and GPL-3.0 texts, the SIL Open Font License text, and
the libvips bundle's notices. Where the texts are found is described under
"Licence texts" below.

## Licence texts

The Apache License 2.0 is in `LICENSE`. The LGPL-3.0 and SIL Open Font License
texts ship inside the packages that use them (`deps/anubis_mcp/LICENSE` and
`deps/image/LICENSE.md` after `mix deps.get`). The GPL-3.0 text, which the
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
