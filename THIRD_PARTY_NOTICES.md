# AirTTY Proprietary Notice & Third-Party Software Notices

## 1. Proprietary Software Notice (AirTTY)

**AirTTY** (including all client applications for macOS, iOS, iPadOS, and Windows,
the `airtty-server` control plane, the `airtty-netd` mesh daemon, and the `airtty` CLI)
is **closed-source proprietary software**.

All rights reserved. Unless expressly authorized by a valid AirTTY license agreement:

- No source code distribution, modification, reverse engineering, or redistribution of
  AirTTY binaries or container images is permitted beyond the scope granted by your tier.
- Self-hosted deployments without a signed commercial license key run under the
  **Free Personal** tier, capped at **5 active registered nodes**.
- **Team** and **Enterprise** self-hosted deployments require a valid Ed25519-signed
  offline license key (`AIRTTY_LICENSE_KEY`). Expired commercial licenses enter a
  **14-day grace warning window**, after which new node registrations are capped at
  5 active nodes while existing user data and registered nodes remain intact.

Nothing in this proprietary notice restricts the rights granted to you under the
respective open-source licenses of the third-party components listed below.

---

## 2. Apple / Swift Third-Party Components

| Component | Repository Path | License (SPDX) | Copyright Holder(s) |
| --- | --- | --- | --- |
| **SwiftTerm** (customized fork) | `Packages/SwiftTerm` | `MIT` | Miguel de Icaza (2019–2022); xterm.js authors (2017–2019); SourceLair Private Company (2014–2016); Christopher Jeffrey (2012–2013) |

Full upstream license file bundled in this repository at `Packages/SwiftTerm/LICENSE`.

---

## 3. Go Module Dependencies (`mesh/go.mod`)

### 3.1 Direct Dependencies

| Module | Version | License (SPDX) | Upstream Copyright / Attribution |
| --- | --- | --- | --- |
| `github.com/creack/pty` | `v1.1.24` | `MIT` | Keith Rarick (2011) and contributors |
| `github.com/golang-jwt/jwt/v5` | `v5.2.1` | `MIT` | Dave Grijalva (2012); golang-jwt maintainers (2021) |
| `github.com/google/uuid` | `v1.6.0` | `BSD-3-Clause` | Google Inc. (2009, 2014) |
| `github.com/gorilla/websocket` | `v1.5.3` | `BSD-2-Clause` | The Gorilla WebSocket Authors (2013) |
| `github.com/ncruces/go-sqlite3` | `v0.21.3` | `MIT` | Nuno Cruces (2023); embeds SQLite (Public Domain) |
| `github.com/ncruces/go-sqlite3/gormlite` | `v0.21.0` | `MIT` | Nuno Cruces (2023); Jinzhu (2023) |
| `github.com/quic-go/quic-go` | `v0.50.0` | `MIT` | The quic-go authors & Google, Inc. (2016) |
| `golang.org/x/crypto` | `v0.33.0` | `BSD-3-Clause` | The Go Authors (2009) |
| `golang.org/x/net` | `v0.28.0` | `BSD-3-Clause` | The Go Authors (2009) |
| `golang.org/x/time` | `v0.10.0` | `BSD-3-Clause` | The Go Authors (2009) |
| `gorm.io/driver/mysql` | `v1.5.7` | `MIT` | Jinzhu (2013–present) |
| `gorm.io/gorm` | `v1.25.12` | `MIT` | Jinzhu (2013–present) |

### 3.2 Notable Indirect Runtime Dependencies

| Module | Version | License (SPDX) | Upstream Attribution / Compliance Note |
| --- | --- | --- | --- |
| `github.com/go-sql-driver/mysql` | `v1.7.0` | `MPL-2.0` | Go-MySQL-Driver authors. Used unmodified; MPL-2.0 file-level source is available at `https://github.com/go-sql-driver/mysql/tree/v1.7.0`. |
| `github.com/tetratelabs/wazero` | `v1.8.2` | `Apache-2.0` | Tetrate Labs / wazero contributors. |
| `github.com/pkg/sftp` | `v1.13.9` | `BSD-2-Clause` | Dave Cheney (2013) and contributors. |
| `github.com/jinzhu/inflection` | `v1.0.0` | `MIT` | Jinzhu. |
| `github.com/jinzhu/now` | `v1.1.5` | `MIT` | Jinzhu. |
| `github.com/kr/fs` | `v0.1.0` | `BSD-3-Clause` | Keith Rarick / kr authors. |
| `github.com/ncruces/julianday` | `v1.0.0` | `MIT` | Nuno Cruces. |
| `golang.org/x/exp` | `v0.0.0-20240506185415-9bf2ced13842` | `BSD-3-Clause` | The Go Authors. |
| `golang.org/x/mod` | `v0.18.0` | `BSD-3-Clause` | The Go Authors. |
| `golang.org/x/sync` | `v0.11.0` | `BSD-3-Clause` | The Go Authors. |
| `golang.org/x/sys` | `v0.30.0` | `BSD-3-Clause` | The Go Authors. |
| `golang.org/x/text` | `v0.22.0` | `BSD-3-Clause` | The Go Authors. |
| `golang.org/x/tools` | `v0.22.0` | `BSD-3-Clause` | The Go Authors. |

### 3.3 Indirect Test / Tooling Dependencies (Not Linked in Release Binaries)

- `github.com/go-task/slim-sprig` `v0.0.0-20230315185526-52ccab3ef572` (`MIT`)
- `github.com/google/pprof` `v0.0.0-20210407192527-94a9f03dee38` (`Apache-2.0`)
- `github.com/onsi/ginkgo/v2` `v2.9.5` (`MIT`)
- `go.uber.org/mock` `v0.5.0` (`Apache-2.0`)

---

## 4. Web Admin Console Dependencies (`mesh/web/package.json`)

When the optional self-hosted web admin SPA is bundled, it includes the following
direct runtime packages (each licensed under `MIT`, `ISC`, or `Apache-2.0` as declared in its npm package metadata):

- `@lucide/vue` (`^1.76.0`) — `ISC`
- `@vueuse/core` (`^15.0.0`) — `MIT`
- `class-variance-authority` (`^0.7.1`) — `Apache-2.0`
- `clsx` (`^2.1.1`) — `MIT`
- `cn` (`^0.5.2`) — `MIT`
- `lucide-vue-next` (`^0.475.0`) — `ISC`
- `pinia` (`^3.0.1`) — `MIT`
- `reka-ui` (`^2.11.0`) — `MIT`
- `tailwind-merge` (`^3.0.1`) — `MIT`
- `vue` (`^3.5.13`) — `MIT`
- `vue-router` (`^4.5.0`) — `MIT`

---

## 5. Internal Design / Development Tooling (Not Bundled in App)

| Component | Repository Path | License (SPDX) | Copyright Holder(s) |
| --- | --- | --- | --- |
| **apple-design-skill** (`https://github.com/dickwu/apple-design-skill`, commit `f3379aca87f2c25ce934a121aefc7c1d2e8b0cdb`) | `.claude/skills/apple-design` | `MIT` | Peilin Wu (2026) |

Full MIT license text is bundled at `.claude/skills/apple-design/LICENSE`.

> 注：`.claude/skills/apple-design/references/hig/` 为 Apple 文本，不在 MIT 范围内，仅供内部设计参考，不随 App 分发。

---

## 6. License Text References

Canonical full texts for the SPDX license identifiers cited above are published by the
SPDX project and distributed alongside each upstream module archive:

- `MIT`: `https://spdx.org/licenses/MIT.html` (and `Packages/SwiftTerm/LICENSE` in this repo)
- `BSD-2-Clause`: `https://spdx.org/licenses/BSD-2-Clause.html`
- `BSD-3-Clause`: `https://spdx.org/licenses/BSD-3-Clause.html`
- `Apache-2.0`: `https://spdx.org/licenses/Apache-2.0.html`
- `ISC`: `https://spdx.org/licenses/ISC.html`
- `MPL-2.0`: `https://spdx.org/licenses/MPL-2.0.html`

SQLite (compiled to WebAssembly inside `github.com/ncruces/go-sqlite3`) is dedicated to
the public domain by its authors (`https://www.sqlite.org/copyright.html`).
