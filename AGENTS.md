# AGENTS.md — LoxBerry-Plugin-Stats4Lox-VarFix

Guidance for coding agents working in this repository. Read this before
changing anything; every rule below was learned the hard way in live
sessions on a real LoxBerry.

## What this plugin is

A companion plugin for the Stats4Lox plugin (github.com/mschlenstedt/LoxBerry-Plugin-Stats4Lox-NG).
It repairs the zero values Stats4Lox's Loxone grabber writes for Loxone
variable-type blocks — see issue #163 there. The Miniserver answers
`/jdev/sps/io/<uuid>/all` with 0.0 for these blocks even when a real value
exists; the bare query (without `/all`) returns the truth. The plugin
compares both, writes the true value into the same InfluxDB series the
grabber uses, and deletes the grabber's zero points.

It is ALWAYS ON. There is no dry-run switch anymore — the plugin's sole
purpose is the correction, and it only touches blocks whose database value
is a stale zero. `fix.json` in the plugin's config directory is OPTIONAL
tuning (`lookback_minutes`, default 30).

## Architecture in one paragraph

`bin/varfix.pl` is a daemon (loop with `sleep 300`), started by
`cron/cron.reboot` at boot and by `postroot.sh` after install/update. Each
cycle: read the Stats4Lox plugin's `stats.json` → select active blocks of
the affected types → for each, read the true value from the Miniserver
(bare query) and the last value from InfluxDB → classify (affected /
healthy / trulyzero / nodata / unreachable) → write + scrub zeros for
affected blocks. `bin/libs/VarFix.pm` holds all logic; the daemon only
orchestrates and logs.

## Hard-won facts — do not regress these

### LoxBerry paths

- `$LoxBerry::System::lbpconfigdir` is THIS plugin's own config dir
  (`…/config/plugins/stats4loxvarfix`), NOT the plugins config base.
- `$ENV{LBPCONFIG}` is the plugins config BASE and already ends in
  `/plugins` — sibling plugin dirs are `$LBPCONFIG/stats4lox`, NOT
  `$LBPCONFIG/plugins/stats4lox`. Two live failures taught this.
- Sibling paths are therefore:
  `my $base = $ENV{LBPCONFIG} // "$LBPHOMEDIR/config/plugins" // '/opt/loxberry/config/plugins'`.
- `$LBPBIN`, `$LBPLOG`, `$LBPCONFIG`, `$LBPHOMEDIR` are exported by LoxBerry
  to postroot/uninstall scripts — but compute defensively
  (`${LBPBIN:-$LBPHOMEDIR/bin/plugins}`), the cost is one line.

### The Miniserver API

- `/jdev/sps/io/<uuid>/all` answers `0.0` for Var and HItcOut blocks even
  when a real value exists. The bare query (no `/all`) returns the truth.
- A bare query WRITES on some block types (VirtualOutCmd, Memory, virtual
  text inputs — issue #143 there). Never bare-query them. The affected
  types live in `affected_types()` (shipped: Var, HItcOut); users can add
  via `types.txt`, each addition logs a WARN because of this risk.

### InfluxDB / influx CLI

- The `s4linflux` wrapper (Stats4Lox ships it) passes user+password but NO
  database and NO format. Callers must pass `-database <name>` (read from
  Stats4Lox's `stats4lox.json`, key `influx.influxdatabase`, default
  `stats4lox`) and `-format csv` — otherwise: "database name required" and
  the COLUMN table format instead of CSV.
- The installed CLI rejects `-epoch` outright ("flag provided but not
  defined"). Time arrives as RFC3339; convert with `_rfc3339_to_ns`.
- The CLI's exit code IS the result: non-zero means failure even when
  stdout looks like output. Always check `$?`; capture stderr
  (`Capture::Tiny::capture_merged`) so errors carry their reason.
- InfluxQL has NO UPDATE and DELETE cannot filter by field value. Zeros
  are found by timestamp (SELECT), then deleted as RANGES over runs of
  zeros. **The run-grouping threshold is 2 SECONDS and is a safety
  property, not a tunable**: consecutive grabber zeros sit exactly 60 s
  apart; a 60 s threshold merges them into one range spanning the whole
  minute, and the widened bounds (±1 ns) then DELETE the true value the
  fix wrote between them. This data-loss bug existed and was found in
  review. With a 2 s threshold a range can never reach beyond one
  grabber point.

### Line protocol / series parity

The fix's point must be in the SAME series as the grabber's points, or
Grafana opens a second curve. Parity rules:
- tags: `source=grabber`, then name/description/uuid/type/category/room/msno
  — with the grabber's Perl TRUTHINESS (`if ($v)`), so a value of `"0"`
  is skipped exactly like the grabber skips it.
- escaping: comma and space in measurement and tag values
  (`s/([ ,])/\\$1/g`).
- no timestamp in the line: InfluxDB stamps at write time, which is what
  the fix wants (the corrected point becomes the most recent one).

### Logging levels (they were deliberately chosen)

- AFFECTED-state observations: `INFO` — they are the plugin's normal
  condition while the upstream bug exists; ERR would devalue real errors.
- Line protocol dumps: `DEBUG` (visible at loglevel 6+, hidden at default 3).
- `WROTE …` confirmations: `OK`. Failing writes, DELETE failures: `WARN`/
  `ERR` with the influx reason text (stderr is in the error).

### LoxBerry plugin packaging

- `plugin.cfg`: the installer REFUSES archives missing `INTERFACE=2.0`,
  `LB_MINIMUM`, `CUSTOM_LOGLEVELS` — and it reads these from the
  `[SYSTEM]` section, NOT `[PLUGIN]`. Two failed installs taught this.
- LoxBerry installs `bin/*` FLAT into `/opt/loxberry/bin/plugins/<folder>/`
  (no `bin/` subfolder), and replaces `REPLACELBPBINDIR`/`REPLACELBPLOGDIR`
  placeholders in all text files.
- `cron/cron.reboot` starts the daemon at boot; `postroot.sh` starts it
  after install/update (stop existing instance first — pkill on the exact
  installed path — or updates create a second daemon).
  **All daemon entry points must `chdir '/'` on startup**: postroot starts
  the daemon with whatever CWD the installer had — the installer DELETES
  that temp directory afterwards, and a daemon sitting in a deleted
  directory makes every child process print `getcwd() failed` (one per
  influx call) and can break subtler library calls. `/` is also what
  cron.reboot effectively runs with, so all three start paths agree.
- Icons: `icons/` with `icon.svg` + `icon_64/128/256/512.png`, else the
  installer warns and uses defaults.

### Releases / autoupdate

- Release flow: bump `VERSION` in `plugin.cfg` AND `release.cfg` (they must
  match exactly — LoxBerry compares strings), commit as "Release vX.Y.Z",
  push, publish the tag. The workflow builds the zip, uploads it as asset,
  and rewrites release.cfg on main (bot commit follows the release —
  known, accepted; if its push fails due to the detached HEAD, the push
  refspec is `HEAD:main`).
- `release.cfg` ARCHIVEURL is pinned to the tag (never `latest`), so an
  update installs exactly the version named above.
- The daemon survives updates by itself: inode check every cycle, re-exec
  on mismatch. `fix.json` survives updates (config dir is untouched).
- GitHub Actions yaml: never use heredocs in `run:` blocks — the terminator
  must sit at column 0 for bash but a column-0 line ends the YAML block
  scalar (broken the build once). Use `printf '%s\n'` lines.

### Working in this repo

- Perl, tabs for indentation (house style). The global git config may flag
  `tab-in-indent` — the pre-commit hook then needs
  `git -c core.whitespace=-tab-in-indent commit` (or set repo-local
  `git config core.whitespace -tab-in-indent`).
- LoxBerry modules don't exist outside a LoxBerry. For syntax checks, write
  stub modules (see the CI workflow's syntax-check step — it contains
  working stubs including the compile-time `import` trick for the path
  variables and the `@EXPORT` for the LOG* functions).
- Version bumps happen in `plugin.cfg` AND `release.cfg` together.
- Everything in the log is the product: the analysis runs read-only, so
  the log is the only observable. Name the case per block, keep the
  summary counters summing to the total, and never log an all-clear that
  the data doesn't back.
