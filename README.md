# LoxBerry-Plugin-Stats4Lox-VarFix

Companion plugin for [Stats4Lox](https://github.com/mschlenstedt/LoxBerry-Plugin-Stats4Lox-NG)
that analyses and repairs the zero values its Loxone grabber writes for Loxone
variables (`Var` blocks) - see
[issue #163](https://github.com/mschlenstedt/LoxBerry-Plugin-Stats4Lox-NG/issues/163)
of that plugin.

## The problem

The Miniserver answers `/jdev/sps/io/<uuid>/all` with `0.0` for VAR blocks even
when a real value exists, while the bare query returns the true value:

```
/jdev/sps/io/<uuid>/all  ->  {"LL": { "value": "0.0", "Code": "200"}}
/jdev/sps/io/<uuid>      ->  {"LL": { "value": "95.0", "Code": "200"}}
```

The Stats4Lox grabber queries `/all`, so it writes a 0 every cycle and graphs
show a flat zero line. The legacy workaround (re-query without `/all` on a
zero) was removed in Stats4Lox 1.0 with the reasoning "measured obsolete" -
but the measurement excluded every writable block type, and exactly those are
affected.

## Phases

| Version | Phase | Writes to InfluxDB? | What it does |
|---|---|---|---|
| 0.1.x | Analyse | no | Check every 5 minutes: true value from the Miniserver (bare query) vs. last value in the database for each selected block. Everything to the log, four explicitly named cases. |
| 0.2.x | Dry run | no | Additionally logs the exact line-protocol point a writing phase WOULD put, per affected block - mirroring the grabber's point shape (same tags, `source=grabber`), so the write lands in the same series. |
| 0.3.x | Fix | yes | **Shipped in 0.3.0.** Writes the true value into the same series (identical tags incl. `source=grabber`) for every AFFECTED block. Gated by a configuration file that must be created by hand; missing or false means dry-run. Failed writes retry next cycle; five in a row suspend that block's writes for 10 minutes. |
| 0.4.x | Scrub | destructive | Optional removal of historical zero windows (`DELETE` per time range, preview and `--force` required). Only shipped if wanted. |

Install the current version, let it run, check the log. The dry-run lines
are the executable specification of the fix phase - before Phase 3 ships,
compare ONE of them against the actual series tags in InfluxDB (Grafana →
panel → inspect → raw data, or `SHOW TAG VALUES`), because tag parity is
the whole premise of the fix: if a tag differs, the write would silently
open a second series instead of continuing the curve. If the log says
"nothing to repair", the bug does not affect you and you can uninstall. If it
shows `AFFECTED` cases, wait for the next phase or the upstream fix.

## Honest limits

- **History stays broken.** Already written zeros are not re-measured; the
  fix phase only corrects the latest point from the day it starts. The scrub
  phase can delete zero windows, but InfluxQL can only delete by time range
  and field condition means losing the whole span - preview first.
- **Depends on Stats4Lox being present.** It reads
  `config/plugins/stats4lox/stats.json` and `cred.json`, and queries InfluxDB
  through the `s4linflux` wrapper that Stats4Lox ships. If Stats4Lox is
  missing or was removed, every run logs so and exits quietly - nothing to
  break.
- **Only measured block types.** The analysis selects blocks by type from a
  shipped list: `Var` (Loxone variables, issue #163) and `HItcOut` (climate
  output block - the very first live run showed the same zero-on-`/all`
  behaviour there, so the original VAR-only gate was too narrow). Other
  block types with zero problems (`VirtualOutCmd`, see the issue comments)
  are deliberately NOT in the list: a bare query on those is possibly a
  write (#143), and that risk is not taken. If your installation shows the
  zero pattern on another type, add it - one type name per line, comments
  with `#` - to

  ```
  /opt/loxberry/config/plugins/stats4loxvarfix/types.txt
  ```

  and the next analysis cycle (no restart needed) includes it.

## Installation and updates

The post-install script starts the daemon immediately after every install
or update - no reboot needed, no manual start. On a daemon that is already
running (from the previous install, or self-updated after an update) it is
stopped first, then started fresh with the new code. At boot, the
`cron.reboot` entry takes over.

## Uninstall

Trivial by design: stop nothing, purge nothing, no packages. The analysis
runs as a background daemon started once at boot from cron.reboot, so the
uninstall script kills that process - that is the one thing to do, since
removing the plugin folder does not stop a running process. Its log lives on
the ramdisk and goes away with the folder. The InfluxDB database belongs to
Stats4Lox and is not touched here - uninstall Stats4Lox to remove it (which
also removes the points VarFix wrote, if any).

## Plugin updates

**Autoupdate is on.** The plugin manager checks release.cfg (linked from
plugin.cfg) and offers updates when a new release is published - the build
workflow rewrites release.cfg on every publish, so it can never fall behind
the actual release. Updates install like any LoxBerry plugin update.

A LoxBerry update replaces the plugin files but does not stop the daemon:
the old process keeps running the previous code from the deleted inode until
the next reboot. This daemon notices the replacement itself: every cycle
compares the inode it runs from with the file on disk, and on a mismatch it
logs a line and re-execs the new code - an update takes effect within five
minutes, no reboot needed. The fix configuration (fix.json) survives the
update untouched: it lives in the plugin's config directory, which updates
do not touch.

## Log growth

The log is append-only and written every five minutes (roughly 8 MB a
month at the current verbosity). On a Raspberry Pi
`/opt/loxberry/log/plugins` is a tmpfs that is only wiped at boot, so
months of uptime could fill it. Every cycle therefore caps the file at 5 MB:
beyond that, the oldest entries are dropped and the recent ones kept, with
a truncation marker line in the log. The daemon holds no state between
cycles, so nothing but history is lost. When the cadence returns to five
minutes after the analysis phase, growth drops back to ~8 MB a month and
the cap holds roughly three weeks of history. (The one-minute observation cadence was a temporary measure while the fix was being verified; the revert to five minutes is done.)

## The fix (Phase 3)

Always on, no switch needed: as soon as the plugin runs, every affected
block gets its true value written once per cycle as the most recent point
of the same series the grabber writes into - and the grabber's zero points
are **deleted**, within the lookback window (see below). That matters for
every aggregation: a mean over a window holding both the grabber's 0 and
the true value would be garbage, so the zeros do not just get covered, they
are removed. InfluxQL cannot delete by field value, so the zeros are found
by timestamp first, then deleted as ranges over truly contiguous runs -
never touching the true values next to them.

**Optional tuning** via `config/plugins/stats4loxvarfix/fix.json` - the
file is optional and every key has a default:

```json
{ "lookback_minutes": 20160 }
```

**Lookback:** the scrubbing reaches 30 minutes back per cycle. That covers
every zero the grabber could have written since the last correction, even
across a daemon restart - and that is all it needs in steady state. The key
`lookback_minutes` can widen the span once, to drain a zero window that
accumulated before the fix was activated - e. g. `20160` for 14 days - and
should be removed again afterwards; not needed on a fresh activation. When
the upstream grabber is fixed, the blocks turn `healthy` and the fix writes
and deletes nothing by itself - it stays installed as a tripwire.

## Status

Version 0.4.0, phases 1-3 implemented and always-on: analysis, fix with
zero scrubbing. No dry-run switch - the dry run was the development phase;
its log level (DEBUG) remains available when needed.
