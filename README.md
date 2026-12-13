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
| 0.1.x | Analyse | no | Check every minute: true value from the Miniserver (bare query) vs. last value in the database for each selected block. Everything to the log, four explicitly named cases. |
| 0.2.x | Dry run | no | Additionally logs the exact line-protocol point a writing phase WOULD put, per affected block - mirroring the grabber's point shape (same tags, `source=grabber`), so the write lands in the same series. |
| 0.3.x | Fix | yes | On an explicit configuration switch, writes the true value into the same series (identical tags incl. `source=grabber`), so graphs see the correct latest point. |
| 0.4.x | Scrub | destructive | Optional removal of historical zero windows (`DELETE` per time range, preview and `--force` required). Only shipped if wanted. |

Install version 0.1, let it run a day or two, check the log. If it says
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

## Uninstall

Trivial by design: stop nothing, purge nothing, no packages. The analysis
runs as a background daemon started once at boot from cron.reboot, so the
uninstall script kills that process - that is the one thing to do, since
removing the plugin folder does not stop a running process. Its log lives on
the ramdisk and goes away with the folder. The InfluxDB database belongs to
Stats4Lox and is not touched here - uninstall Stats4Lox to remove it (which
also removes the points VarFix wrote, if any).

## Plugin updates

A LoxBerry update replaces the plugin files but does not stop the daemon:
the old process keeps running the previous code from the deleted inode until
the next reboot. This daemon notices the replacement itself: every cycle
compares the inode it runs from with the file on disk, and on a mismatch it
logs a line and re-execs the new code - an update takes effect within five
minutes, no reboot needed. Today this is only tidiness (the analysis is
read-only); the day a writing phase ships, the same check is what prevents
two writers racing on the database.

## Log growth

The log is append-only and written every five minutes (roughly 8 MB a
month at the current verbosity). On a Raspberry Pi `/opt/loxberry/log/plugins`
is a tmpfs that is only wiped at boot, so months of uptime could fill it.
Every cycle therefore caps the file at 5 MB: beyond that, the oldest
entries are dropped and the recent ones kept, with a truncation marker line
in the log. The daemon holds no state between cycles, so nothing but
history is lost.

## Status

Version 0.1.0, phase 1 implemented. Not yet released.
