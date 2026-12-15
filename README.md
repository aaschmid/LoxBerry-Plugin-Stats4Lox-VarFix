# LoxBerry-Plugin-Stats4Lox-VarFix

Companion plugin for [Stats4Lox](https://github.com/mschlenstedt/LoxBerry-Plugin-Stats4Lox-NG)
that repairs the zero values its Loxone grabber writes for Loxone variables
(`Var` blocks) - see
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

## What the plugin does

A daemon runs every five minutes and compares, for every selected block, the
true value from the Miniserver (bare query) against the last value in the
database:

- **Healthy or truly zero** - nothing happens.
- **Affected** (Miniserver answers X, database holds 0) - the fix writes X
  into the same series the grabber writes into (identical tags incl.
  `source=grabber`), so graphs continue the existing curve. The grabber's
  zero points are **deleted** within the lookback window - a mean over a
  window holding both the 0 and the true value would be garbage, so the
  zeros do not just get covered, they are removed. InfluxQL cannot delete
  by field value, so the zeros are found by timestamp first, then deleted
  as ranges over truly contiguous runs - never touching the true values
  next to them.

Everything is always on, no switch needed: the fix only touches blocks whose
database value is a stale zero, so there is nothing a user could turn off
safely that the analysis does not already leave alone. When the upstream
grabber is fixed, the blocks turn healthy and the fix writes and deletes
nothing by itself - it stays installed as a tripwire.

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
should be removed again afterwards; not needed on a fresh activation.

**Block types:** the analysis selects blocks by type from a shipped list:
`Var` (Loxone variables, issue #163) and `HItcOut` (climate output block,
same zero-on-`/all` behaviour). Other block types with zero problems
(`VirtualOutCmd`, see the issue comments) are deliberately NOT in the list:
a bare query on those is possibly a write (#143), and that risk is not
taken. If your installation shows the zero pattern on another type, add it -
one type name per line, comments with `#` - to

```
/opt/loxberry/config/plugins/stats4loxvarfix/types.txt
```

and the next analysis cycle (no restart needed) includes it.

## Honest limits

- **History stays broken.** Already written zeros are not re-measured; the
  fix only corrects the latest point from the day it starts. Zeros older
  than the lookback window can be drained once with a widened
  `lookback_minutes` in `fix.json` - a range DELETE spans a time window,
  so only widen it as far as needed.
- **Depends on Stats4Lox being present.** It reads
  `config/plugins/stats4lox/stats.json` and `cred.json`, and queries InfluxDB
  through the `s4linflux` wrapper that Stats4Lox ships. If Stats4Lox is
  missing or was removed, every run logs so and exits quietly - nothing to
  break.

## Installation and updates

The post-install script starts the daemon immediately after every install
or update - no reboot needed, no manual start. On a daemon that is already
running (from the previous install, or self-updated after an update) it is
stopped first, then started fresh with the new code. At boot, the
`cron.reboot` entry takes over.

**Autoupdate is on.** The plugin manager checks release.cfg (linked from
plugin.cfg) and offers updates when a new release is published - the build
workflow rewrites release.cfg on every publish, so it can never fall behind
the actual release.

## Uninstall

Trivial by design: purge nothing, install nothing, no packages. The
uninstall script kills the daemon - that is the one thing to do, since
removing the plugin folder does not stop a running process. Its log lives
on the ramdisk and goes away with the folder. The InfluxDB database belongs
to Stats4Lox and is not touched here - uninstall Stats4Lox to remove it
(which also removes the points VarFix wrote, if any).

## Log growth

The log is append-only and written every five minutes (roughly 8 MB a
month at the current verbosity). On a Raspberry Pi
`/opt/loxberry/log/plugins` is a tmpfs that is only wiped at boot, so
months of uptime could fill it. Every cycle therefore caps the file at 5 MB:
beyond that, the oldest entries are dropped and the recent ones kept, with
a truncation marker line in the log. The daemon holds no state between
cycles, so nothing but history is lost. At the 5-minute cadence the cap
holds roughly three weeks of history.

## Status

All planned phases are complete: analysis, fix with zero scrubbing. The
originally planned Phase 4 (scrub of historical zero windows) was not
built - the lookback drain (`lookback_minutes`) covers it. The dry run was
the development phase; its log level (DEBUG) remains available when needed.
