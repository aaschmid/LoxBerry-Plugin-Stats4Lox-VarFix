---
name: loxberry-plugin-dev
description: "Build, debug and release LoxBerry Perl plugins — the packaging rules (plugin.cfg sections the installer requires), the path variables and what they actually contain, the daemon + cron.reboot pattern, InfluxDB access via the s4linflux wrapper, autoupdate via release.cfg, and the GitHub Actions release pipeline. Use when working on a LoxBerry plugin, on Stats4Lox or its companions, when a LoxBerry install fails with 'Mandatory configuration parameters missing', when influx queries return 'database name required' or COLUMN-format output, or when a plugin update must reach a running daemon."
---

# LoxBerry Plugin Development — the non-obvious parts

Everything here was learned building a companion plugin for Stats4Lox
(LoxBerry-Plugin-Stats4Lox-NG) through 20+ live iterations on a real
LoxBerry (RPi 3, LoxBerry 4.0.1.5). The plugin lives at
github.com/aaschmid/LoxBerry-Plugin-Stats4Lox-VarFix — its AGENTS.md and
bin/libs/VarFix.pm are the reference implementations of everything below.

## plugin.cfg — what the installer refuses without

The installer fails with "Mandatory configuration parameters missing" unless
ALL of these exist — and it reads them from the `[SYSTEM]` section, not
`[PLUGIN]`:

```
[SYSTEM]
LB_MINIMUM=3.0
LB_MAXIMUM=false
ARCHITECTURE=""
CUSTOM_LOGLEVELS=True
INTERFACE=2.0
```

`INTERFACE=2.0` is the one nobody guesses. `RELEASECFG`/`PRERELEASECFG`
belong in `[AUTOUPDATE]` and are only needed with autoupdate.

## Path variables — two config dirs, one trap

| Variable | Contains |
|---|---|
| `$LoxBerry::System::lbpconfigdir` | THIS plugin's config dir (`…/config/plugins/<folder>`) |
| `$ENV{LBPCONFIG}` | the plugins config BASE — **already ends in `/plugins`** |
| `$LBPBIN` / `$LBPLOG` | plugin bin/log base dirs (exported to postroot/uninstall) |
| `$LBPHOMEDIR` | `/opt/loxberry` |

Sibling plugin access: `$ENV{LBPCONFIG}/stats4lox` — NOT
`$LBPCONFIG/plugins/stats4lox`. Two live failures came from assuming the
base needs `/plugins` appended. Compute defensively anyway:
`${LBPBIN:-$LBPHOMEDIR/bin/plugins}`.

## The daemon pattern (no cron.d needed)

LoxBerry cron only knows `cron.hourly` / `cron.daily` / `cron.reboot` /
`crontab` per plugin folder. For faster intervals, DON'T build a
`/etc/cron.d` drop-in (needs postroot + uninstall support); copy the
Stats4Lox pattern instead:

- `cron/cron.reboot` starts the daemon once at boot:
  `REPLACELBPBINDIR/daemon.pl >> REPLACELBPLOGDIR/cron_….log 2>&1 &`
- the daemon loops internally (`while(1) { work(); sleep N }`)
- `postroot.sh` starts it after install/update — pkill the exact installed
  path first (`$PBIN/varfix.pl`), or updates create a second instance
- the daemon should check its own inode every cycle and `exec` itself on a
  mismatch: updates replace files without stopping processes, and the old
  code would otherwise run on forever
- **every daemon entry point must `chdir '/'` at startup**: postroot
  inherits the installer's CWD — a temp upload directory the installer
  DELETES afterwards. A daemon sitting in a deleted directory makes every
  child process print `getcwd() failed` (one per influx call) and can
  break subtler library calls. `/` matches what cron.reboot effectively
  runs with, so all start paths agree

`REPLACELBPBINDIR`/`REPLACELBPLOGDIR` placeholders are replaced by the
installer in all text files.

## InfluxDB via the s4linflux wrapper

Stats4Lox ships `bin/s4linflux` (bash, reads cred.json). It passes user and
password but NO database and NO format — every caller must add:

```
s4linflux -ssl -unsafeSsl -database stats4lox -format csv -execute "SELECT ..."
```

Without `-database`: "database name required". Without `-format csv`: the
COLUMN table format (epoch-space-value rows) instead of CSV. The installed
CLI rejects `-epoch` — time arrives as RFC3339, convert with Time::Local.

**Always check the exit code** (`$? != 0` after system) and capture stderr
(`Capture::Tiny::capture_merged`) — a failed query prints its reason to
stderr and leaves stdout empty; without both checks the failure is silent.

## InfluxQL realities

- No UPDATE. DELETE cannot filter by field value — zeros are found by
  timestamp SELECT first, then deleted.
- Range DELETEs over runs of zeros are the fast path, but the grouping
  threshold is a SAFETY property when true values sit between zeros: a
  threshold of 60 s merges the grabber's exactly-60-s-apart zeros into
  one range spanning the whole minute, and the widened bounds delete the
  true value written in between. Use <= 2 s (same write batch only).
- Line protocol: same series requires tag parity INCLUDING the source's
  truthiness (Perl `if ($v)` skips `"0"`), comma/space escaping, and no
  timestamp (InfluxDB stamps at write).

## The API trap that started it all

`/jdev/sps/io/<uuid>/all` answers `0.0` for Var and HItcOut blocks even
when a real value exists; the bare query returns the truth. But a bare
query WRITES on other types (VirtualOutCmd, Memory, virtual text inputs —
Stats4Lox issue #143). Select blocks by type list, never bare-query types
you haven't measured.

## Autoupdate

`plugin.cfg` `[AUTOUPDATE]`: `AUTOMATIC_UPDATES=true` +
`RELEASECFG=https://raw.githubusercontent.com/<user>/<repo>/main/release.cfg`.
`release.cfg` (repo root, NOT in the zip) holds VERSION + ARCHIVEURL
(pinned to the tag, never `latest`) + INFOURL. VERSION must match
plugin.cfg string-for-string. Update flow: bump both files in the release
commit, push, publish tag — GitHub Actions builds the zip as release asset
and rewrites release.cfg on main.

## CI notes

GitHub Actions YAML: never put heredocs inside `run:` blocks — the
terminator must sit at column 0 for bash, but a column-0 line ends the YAML
block scalar (the build breaks with "Invalid workflow file"). Use
`printf '%s\n'` lines. The release event checks out the tag as detached
HEAD — `git push` needs an explicit refspec (`HEAD:main`).

For syntax-checking LoxBerry Perl outside a LoxBerry: stub modules are
needed, including a compile-time `import` in the System stub that installs
the `$lbp*` path variables into the caller (they must exist when the script
body compiles), and `@EXPORT` for the LOG* functions. A working set is in
LoxBerry-Plugin-Stats4Lox-VarFix/.github/workflows/build-release.yml.

## Behavioural testing with the same stubs

`perl -c` proves syntax; real logic is verified by LOADING the module against
the stub lib and calling its subs with faked externals:

```bash
# stub lib once, then:
perl -I/tmp/varfix-stubs -e '
  use lib "bin/libs";
  require VarFix;
  # faked externals: glob assignment, scoped with no warnings:
  no warnings;
  local *VarFix::influx_execute = sub { return (undef, "stub error") };
  my $n = VarFix::fix_affected_blocks( rows => \@rows, log => $log );
'
```

Rules learned the hard way:

- `local *Pkg::sub = sub {…}` inside the test script stubs the module's own
  sub for the duration — cleaner than editing the module.
- Package lexicals (`my %state`) are invisible from outside; verify their
  EFFECT via observable behaviour (log lines, return values), not by reading
  the variable.
- A fake log object only needs the methods actually called; declare the
  package BEFORE the first use, and methods fire normally.
- `use LoxBerry::IO` in the test script when the module calls LoxBerry::IO
  at runtime — `require VarFix` alone does not pull it.

## Verifying CLI wrappers with a fake binary

To prove how code drives an external CLI (exit codes, arguments, stderr),
drop a fake into the PATH instead of stubbing the Perl side:

```bash
mkdir /tmp/vfbin
printf '#!/bin/sh\nexit 3\n' > /tmp/vfbin/s4linflux   # failing CLI
chmod 0755 /tmp/vfbin/s4linflux
PATH=/tmp/vfbin:$PATH perl -I/tmp/varfix-stubs -e '…'
```

This exercises the REAL `system()` path including `$?` — a glob-stubbed sub
cannot prove exit-code handling. Caveat: a bare-name `-x $bin` check in the
code resolves against the current directory, not PATH — run the test from a
directory that does not contain a same-named file (or from the fake's
directory, where the bare name also resolves to the fake), and note that the
live daemon has cwd=/.
