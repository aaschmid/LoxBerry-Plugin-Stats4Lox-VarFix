#!/bin/bash
# Root install steps of the Stats4Lox VarFix plugin.
#
# Runs as root after the plugin files are in place. The plugin installs no
# packages and no services - its only root task is starting the analysis
# daemon, so it runs immediately after install or update without waiting
# for a reboot (the same thing Stats4Lox's postroot does for its MQTT Live
# service).
#
# Why a small pidfile dance: the daemon may already be running - from the
# previous installation, or because it re-exec'd itself after a plugin
# update. Starting a second instance would double the writes and the log
# lines. pkill on the exact script path is the cheap check; the cron.reboot
# entry starts the daemon at the next boot in any case.

set -e
PTEMPDIR=$1
PDIR=$3   # Third argument is the plugin installation folder

# Combine with /etc/environment. LoxBerry exports LBPBIN and LBPLOG to
# postroot and uninstall scripts (Stats4Lox's own scripts use them the same
# way) - but the paths are computed defensively: if a LoxBerry version ever
# omits them, the fallbacks from $LBPHOMEDIR produce the correct locations
# instead of a garbage path that silently starts nothing.
PLOG=${LBPLOG:-$LBPHOMEDIR/log/plugins}/$PDIR
PBIN=${LBPBIN:-$LBPHOMEDIR/bin/plugins}/$PDIR

echo "This is the stats4loxvarfix postroot script."

# Only pkill OUR exact path - not any other process whose command line
# happens to contain 'varfix'.
echo "<INFO> Stopping a possibly running analysis daemon."
pkill -f "$PBIN/varfix.pl" 2>/dev/null \
	&& echo "<INFO> Old daemon stopped." \
	|| echo "<INFO> No daemon was running."
sleep 1

echo "<INFO> Starting the analysis daemon."
su loxberry -c "$PBIN/varfix.pl >> $PLOG/cron_varfix.log 2>&1 &"

echo "<INFO> Done. The daemon analyses every 5 minutes; its log is $PLOG/varfix.log"
exit 0
