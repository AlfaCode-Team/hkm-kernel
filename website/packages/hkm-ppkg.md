# hkm-ppkg — Zig-based Package Manager

The `hkm-ppkg` module is a **Composer-compatible package manager written in Zig**, embedded in the `hkm` native launcher. It is NOT a PHP package and is NOT autoloaded; it is build tooling consumed by `tools/` and the deployment pipeline.

## What it is

`hkm-ppkg` (`ppkg` for short) is a drop-in replacement for the Composer commands developers actually use:

| Composer command | ppkg support | Notes |
|---|---|---|
| `install` | ✓ Full | Restore vendor/ from lock file |
| `update` | ✓ Full | Re-resolve and update lock file |
| `require` | ✓ Full | Add a package and update lock |
| `remove` | ✓ Full | Remove a package and update lock |
| `init` | ✓ Full | Interactive project initialization |
| `config` | ✓ Full | Manage composer.json config keys |
| `audit` | ✓ Full | Check for CVEs in dependencies |
| `dump-autoload` | ✓ Full | Generate/regenerate PSR-4 autoload |
| `search` | ✓ Full | Query Packagist for packages |
| `show` | ✓ Full | List installed packages |
| `bump` | ✓ Full | Bump version in composer.json |
| `archive` | ✓ Full | Create a zip/tarball of a package |
| `create-project` | ✓ Full | Scaffold a new project from a template |
| `diagnose` | ✓ Full | Troubleshoot the environment |
| `completion` | ✓ Full | Shell completion hints |
| `validate` | ✓ Full | Check `composer.json` for mistakes that break installs later |
| `outdated` | ✓ Full | Compare installed versions against packagist |
| `status` | ✓ Full | Which installed packages differ from the lock |
| `why` / `depends` | ✓ Full | Which installed packages require a package |
| `prohibits` | ✓ Full | What stands in the way of a version |
| `licenses` | ✓ Full | Licence summary of what is installed |
| `suggests` | ✓ Full | Optional companions that are not installed |
| `fund` | ✓ Full | How to support the installed packages |
| `home` / `browse` | ✓ Full | Print a package's homepage URL |
| `check-platform-reqs` | ✓ Full | Does this machine satisfy every `php`/`ext-*` requirement |
| `run-script` | ✓ Full | Run one entry from the project's `scripts` block |
| `exec` | ✓ Full | Run a binary from the project's bin dir |
| `reinstall` | ✓ Full | Delete a package so the next install replaces it |
| `clear-cache` | ✓ Full | Empty the download and metadata cache |
| `global` | ✓ Full | Run a command against `$COMPOSER_HOME` |
| `self-update` | ✓ Full | Is a newer release out, and how to get it |

Four commands have no Composer equivalent:

| ppkg command | What it does |
|---|---|
| `resolve [--check]` | Resolve `composer.json` against packagist without writing the lock; `--check` diffs it |
| `lock --check` | Is `composer.lock` in canonical form |
| `compat` | Can ppkg handle this project, or is Composer still required |
| `repository` / `policy` | Manage declared repositories, and record a dependency-policy source (recorded, **not** enforced) |
| `test-env <dir>` | Build a plugin's test `vendor/` from what is already on disk |

`hkm ppkg list` prints the whole surface, which is the authority — this table is
a map, and the binary is the territory.

It reads and writes the same files Composer does — `composer.json`, `composer.lock`, `vendor/`, `vendor/bin/` — byte for byte. Projects built with Composer still load from an autoload built by ppkg, and vice versa.

## Why ppkg?

Speed — it is **~225x faster on cold VCS resolution** than Composer (benchmark: resolving 34 VCS repositories):

| Task | Composer | ppkg |
|---|---|---|
| Resolve 34 VCS repos | 375.6s | 1.67s |
| Plugin verify (one, cold) | 250.06s | 0.45s |
| Warm install | 6.56s | 2.18s |
| dump-autoload | 0.70s | 0.05s |

The difference is that Composer spawns PHP for each command, re-derives the dependency graph from scratch, and queries GitHub's limited unauthenticated API. ppkg uses native OS tools (git, curl) and raises no GitHub limits.

## Where ppkg differs from Composer

### Composer plugins — run, but only when the shim covers them

**Since ppkg 0.2.0 Composer plugins RUN during `install` and `update`.** They
used to be refused outright, and much of the older advice about this is written
for that version.

A plugin is a PHP class handed Composer's own object graph, so running one means
either depending on `composer/composer` — which would make a Composer
replacement require Composer — or shimming that graph. ppkg shims it, and the
shim **fails closed**:

- The host (`src/res/plugin/host.php`) activates each plugin exactly as Composer
  does: `new $class()`, `activate()`, then the subscribed events.
- Every question only ppkg can answer — a config value, an install path, the
  whole of `Composer\Semver\Intervals` and the constraint object model —
  travels back to the Zig side over a line-delimited JSON bridge. The PHP side
  holds handles, not comparison code.
- Any member the shim does not implement throws `Ppkg\UnsupportedApi` **naming
  itself**, and is deliberately not recoverable, so a run stops before a plugin
  can write half its output.
- A **preflight** pass tokenises each installed plugin and refuses it up front,
  listing the classes and methods it would have needed, rather than discovering
  the gap part-way through.

The shim's surface is generated from its own source, and a test regenerates it
and fails on any difference: 42 classes, 403 methods, 71 constants, and 37
members refused by name.

Known outcomes for plugins in this workspace:

| Plugin | Outcome |
|---|---|
| `phpstan/extension-installer` | runs |
| `dealerdirect/phpcodesniffer-composer-installer` | runs |
| `cweagans/composer-patches` | refused, missing members named |
| `php-http/discovery` | refused, missing members named |
| `composer/installers` | refused, missing members named |

`config.allow-plugins` is honoured in all five of its states, and
`--no-plugins` turns the whole mechanism off.

**Still run `hkm ppkg compat` before switching a project over.** A refusal is
loud rather than silent, but it is better met before a migration than during
one: `compat` names every plugin you have registered and what it would have
done during the last `composer install` / `composer update`.

### Incomplete settings (partial support)

Two `composer config` settings are **recorded but not enforced**:

| Setting | ppkg behavior |
|---|---|
| `config.process-timeout` | Recorded; limits network fetches (not script execution or git clone) |
| `policy add-source` | A dependency-policy **source** is recorded and never enforced. Not to be confused with `config.policy`, which is enforced — see below. |

All other config keys — `github-oauth`, `gitlab-token`, `bitbucket-account`, `http-basic`, `vendor-dir`, `bin-dir`, etc. — are fully honored.

### The security policy blocks, it does not only report

`audit` is a command, but it is not the only place advisories are consulted:
`config.policy` gates resolution itself, and it is **on by default**. A project
can be blocked from resolving by it, so it is worth knowing what each list does.

| List | Blocks | Fails an audit | Scope |
|---|---|---|---|
| `advisories` | yes | yes | `update` |
| `malware` | yes | yes | **every** scope, `install` included |
| `abandoned` | no | yes | `update` |
| `cooldown` | only once a `period` is set | no | `update` |

Read those scopes carefully: an advisory blocks a re-resolve but not an install
from an existing lock, while malware blocks both.

A list is configured per-list in `composer.json`:

```json
{ "config": { "policy": { "malware":   { "block": false },
                          "abandoned": { "block": true },
                          "cooldown":  { "period": "7 days" } } } }
```

Turning it off:

- `config.policy: false` disables every list **and** makes
  `ignore-unreachable` total — an advisory list that cannot be fetched stops
  mattering anywhere.
- `--no-blocking` (or `COMPOSER_NO_BLOCKING`) stops every list blocking while
  leaving auditing untouched, which is the flag to reach for in CI.
- `COMPOSER_POLICY_ADVISORIES_BLOCK` overrides that one list.

**`ignore-unreachable` defaults differ by command**, matching Composer's own
(`audit: false, install: true, update: true`): an advisory list that cannot be
fetched is tolerated during `install` and `update`, and is an error for `audit`.
So a green `install` is not evidence that advisories were checked — only a green
`audit` is.

## Verification

ppkg's output is tested against real Composer output, not documentation. Every claim below is checked mechanically:

- **Autoload is byte-identical**: all five generated files match `composer dump-autoload` exactly on 107 packages
- **Dependency resolution agrees**: 5881 constraint/version pairs tested against Composer's own `Semver` evaluator
- **composer.lock is byte-identical**: 76 real locks re-render unchanged; Composer installs from ppkg's lock without reporting it out of date
- **composer.json edits are minimal**: 1920 operations tested; each edit touches only the lines necessary (so a human can review it)
- **Advisories (audit)** match Composer's against CVE databases
- **Platform compatibility** matches `composer show --platform` exactly — same 31 libraries, same versions
- **VCS sources** (git, hg, svn) produce byte-identical trees
- **Repository types** (vcs, path, artifact, package) all supported and byte-identical
- **Binary installers** generate the same shell proxies and Windows launchers
- **extra.installer-paths** (composer/installers plugin substitute) places packages identically

The vendor tree is guaranteed byte-identical except for metadata that varies by tool (timestamps in zip entries, Git `.git` vs SVN `.svn` source markers). Composer installs from a tree ppkg built without reporting it out of date.

## Installation

**You do not need to install ppkg separately.** It is embedded in the `hkm` launcher:

```bash
hkm ppkg --version
```

If you want a standalone binary (to use outside an `hkm` project):

```bash
# Linux, macOS, FreeBSD
curl -fsSL https://raw.githubusercontent.com/AlfaCode-Team/hkm-ppkg/main/install.sh | sh

# Windows PowerShell
irm https://raw.githubusercontent.com/AlfaCode-Team/hkm-ppkg/main/install.ps1 | iex
```

Or build from source:

```bash
cd modules/hkm-ppkg
zig build -Doptimize=ReleaseSafe
# Binary at zig-out/bin/ppkg
```

## Usage

All commands match Composer. `hkm ppkg list` prints the full surface:

```bash
# Install dependencies
ppkg install

# Update dependencies
ppkg update

# Add a package
ppkg require symfony/console:^5.0

# Remove a package
ppkg remove symfony/console

# Generate/refresh autoload
ppkg dump-autoload

# Check for CVE advisories
ppkg audit

# Check composer.json for mistakes that break installs later
ppkg validate

# Is composer.lock in canonical form
ppkg lock --check

# Search Packagist
ppkg search slim/slim

# Show installed packages
ppkg show

# Interactive project setup
ppkg init
```

Global flags work everywhere:

```bash
ppkg install -q                    # Quiet output
ppkg update -n                      # No interaction
ppkg require vendor/pkg --dev       # Write to require-dev, not require
ppkg install -d /srv/app            # Act on that project, not the cwd
ppkg install --ansi                 # Force ANSI colors
ppkg install --no-cache             # Bypass network cache
```

## Configuration layers

ppkg reads configuration in this order (last wins):

1. `composer` defaults (built-in)
2. `$COMPOSER_HOME/config.json` (usually `~/.composer/config.json`)
3. `./composer.json` (`config` section)
4. `COMPOSER_*` environment variables (e.g. `COMPOSER_AUTH`, `COMPOSER_VENDOR_DIR`)
5. Command-line flags (e.g. `-d`, `--vendor-dir`, `--no-cache`)

Same precedence as Composer itself.

## Repository types

ppkg supports every Composer repository type:

| Type | ppkg support | Notes |
|---|---|---|
| `vcs` | ✓ | Git, Mercurial, Subversion (self-hosted or GitHub) |
| `path` | ✓ | Local directory packages |
| `composer` | ✓ | Composer repository servers (Packagist, Private Packagist) |
| `artifact` | ✓ | Zip/tarball directory |
| `package` | ✓ | Inline package definitions |

## Auth and credentials

ppkg honors every `auth.json` credential scheme:

- `github-oauth`: GitHub personal access tokens
- `gitlab-token`: GitLab tokens
- `bitbucket-account`: Bitbucket credentials
- `http-basic`: HTTP Basic Auth for private registries
- `bearer`: Bearer tokens
- `custom-headers`: Arbitrary HTTP headers
- Client certificates (mTLS)

Credentials are read from:

1. `$COMPOSER_AUTH` env var (JSON)
2. `auth.json` in `$COMPOSER_HOME`
3. Fields in `composer.json`'s `config` section

## Checking compatibility

Before switching a project to ppkg, verify that no Composer plugins would be broken:

```bash
hkm ppkg compat
```

This reads your `composer.json`, lists any plugins, and tells you what each one
did in the last `composer install` / `composer update`. Most plugins now run
(see above); `compat` is how you find out before migrating whether yours are
among the ones the shim refuses, which is the case that needs a manual step.

## Limitations and trade-offs

| Aspect | ppkg | Composer |
|---|---|---|
| Speed (VCS resolution) | 1.67s (34 repos) | 375.6s |
| Speed (cached install) | 2.18s | 6.56s |
| Dependency | None — a compiled binary (PHP only to run plugins and `run-script`) | A PHP interpreter |
| Plugin support | Runs them through a fail-closed shim; refuses by name what it cannot cover | Full |
| Config policy enforcement | Enforced — advisories and malware block, `config.policy` configures each list | Full |
| Platform check | Yes | Yes |
| CVE advisory | Yes | Yes |

The speed trade-off is worth it for deployment pipelines and package installs.
A development workflow that depends on a plugin the shim refuses — it names
the classes and methods it would have needed — has to run that step under
Composer, or do its work by hand. A plugin the shim covers needs nothing.

## Source

ppkg lives in its own repository; `modules/hkm-ppkg` in this one is a git
submodule, and GitHub serves no blob under a submodule path.

- [AlfaCode-Team/hkm-ppkg](https://github.com/AlfaCode-Team/hkm-ppkg)
- [README.md](https://github.com/AlfaCode-Team/hkm-ppkg/blob/main/README.md)
- [docs/COMPOSER-PARITY.md](https://github.com/AlfaCode-Team/hkm-ppkg/blob/main/docs/COMPOSER-PARITY.md) — every command, with what is covered and what is not
