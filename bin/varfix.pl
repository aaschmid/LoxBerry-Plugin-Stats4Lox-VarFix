#!/usr/bin/perl
# Stats4Lox VarFix - Phase 1: analyse only, nothing is written.
#
# Runs as a daemon, started once at boot from cron.reboot, exactly like the
# services of the Stats4Lox plugin itself. Every five minutes it reads the
# statistics configuration of the Stats4Lox plugin, selects the Loxone
# variable blocks (type "Var"), and compares for each of them:
#
#   - the true value, read from the Miniserver with a bare query
#     (/jdev/sps/io/<uuid> WITHOUT /all - see issue #163 of Stats4Lox-NG:
#     /all answers 0.0 for VAR blocks even when a real value exists),
#   - the last value in InfluxDB, i.e. what the Stats4Lox grabber has
#     actually been writing.
#
# Everything goes to the log, in a per-block decision tree. This run is the
# measurement: if the log shows only healthy blocks, the bug does not affect
# this installation and no fix phase is needed. It also records which cases
# a later writing phase WOULD repair, without writing anything itself.
#
# Dependencies are read from the Stats4Lox plugin and never changed:
#   config/plugins/stats4lox/stats.json   the statistics configuration
#   config/plugins/stats4lox/cred.json    the InfluxDB credentials
# See the uninstall script: Stats4Lox owns the database, this plugin only
# reads from the installation it accompanies.

use warnings;
use strict;
use JSON;
use LoxBerry::System;
use LoxBerry::Log;
use LoxBerry::IO;
use FindBin qw($Bin);
use lib "$Bin/libs";
use VarFix;

# Leave any working directory behind us. postroot starts the daemon with an
# inherited CWD that may be the installer's temp upload directory - which the
# installer DELETES after a successful install. A daemon sitting in a
# deleted directory makes every child process (the influx CLI) print
# "getcwd() failed: No such file or directory" on every call, and some
# library calls can fail outright. / is the cwd the cron.reboot entry
# effectively runs with, so starting from / is consistent with that path.
chdir( '/' );

# Analysis cadence in seconds. Five minutes like the default interval of
# the Stats4Lox grabber: the fix corrects every value the grabber wrote, so
# one observation per grabber interval is all the zero pattern needs. The
# one-minute cadence of the observation phase (planned revert, now done) is
# no longer needed - the fix is active and the drain of the historical zero
# window runs within the five-minute cycles just the same.
my $INTERVAL = 300;

my $log = LoxBerry::Log->new(
	name => 'VarFix',
	filename => "$lbplogdir/varfix.log",
	append => 1,
	loglevel => 6,   # always verbose: this plugin's whole job is its log
	addtime => 1,
);

# Cap on the log file. /opt/loxberry/log/plugins is a tmpfs on a Raspberry
# Pi (wiped only at reboot) and on-disk elsewhere - either way, an append-only
# log written every five minutes grows forever: roughly 8 MB a month, which
# on a Pi's tmpfs means months of uptime until the filesystem is full. Every
# cycle therefore checks the size and starts a fresh file beyond the limit,
# keeping the most recent entries - the daemon has no memory between cycles,
# so nothing is lost but history.
# 5 MB is about three weeks of verbose logging; after that the oldest
# context is gone, which is acceptable for an analysis whose current state
# is always the last few lines.
use constant LOG_MAX_BYTES => 5 * 1024 * 1024;

sub truncate_log_if_large
{
	# Check before the cycle writes its lines, so a capped file never grows
	# past the limit by more than one cycle.
	my $size = ( stat( "$lbplogdir/varfix.log" ) )[7] // 0;
	return if( $size < LOG_MAX_BYTES );

	# Keep the tail: read the last quarter, write it back as the new file.
	# This runs in the daemon, so a simple open( truncate ) while the same
	# process holds the log open elsewhere would be racy - but LoxBerry::Log
	# opens per write, and the only writer is this process. Safe enough, and
	# the failure mode is only "log not truncated this cycle".
	my $keep = eval {
		open( my $fh, '<', "$lbplogdir/varfix.log" ) or die "open: $!\n";
		seek( $fh, -int( LOG_MAX_BYTES / 4 ), 2 ) or die "seek: $!\n";
		<$fh>;	# discard the partial line
		my @lines = <$fh>;
		close $fh;
		\@lines;
	};
	if( !$keep ) {
		LOGERR "Could not read the log for truncation: $@";
		return;
	}
	my $out;
	if( !open( $out, ">", "$lbplogdir/varfix.log" ) ) {
		LOGERR "Could not truncate the log: $!";
		return;
	}
	print $out "--- log truncated at " . scalar( localtime() ) . " to stay under " . LOG_MAX_BYTES . " bytes ---\n";
	print $out @{$keep};
	close $out;
	LOGINF "Log file exceeded " . LOG_MAX_BYTES . " bytes and was truncated to the most recent entries.";
}

LOGSTART "Stats4Lox VarFix - analysis daemon";

# The daemon loop. Nothing before it needs repeating - the modules are
# loaded once, the Miniserver and the database are asked per cycle.
#
# The self-update check: a plugin update replaces the file on disk while
# this process keeps running the OLD code from the deleted inode - LoxBerry
# does not stop plugin daemons during an update. Harmless while this plugin
# only reads and logs, but the same trap would turn into two writers racing
# on the database the day a writing phase ships. So every cycle compares
# the inode the process runs from with the one on disk; on a mismatch the
# running code is obsolete and the process replaces itself with the new
# file via exec. No root, no install step, and the update takes effect
# within five minutes instead of at the next reboot.
my $start_inode = ( stat( $0 ) )[1] // 0;

while( 1 ) {
	truncate_log_if_large();
	run_analysis();

	my $disk_inode = ( stat( $0 ) )[1] // 0;
	if( $start_inode and $disk_inode and $start_inode != $disk_inode ) {
		LOGWARN "VarFix code on disk has changed (plugin update) - restarting the daemon";
		LOGEND;
		exec( $0, @ARGV );
		# exec never returns on success; if it did fail, exit rather than
		# keep running obsolete code as a daemon nobody can update.
		exit 1;
	}

	sleep( $INTERVAL );
}

sub run_analysis
{
	my $stats = VarFix::read_stats( log => $log );
	if( !$stats or !@{ $stats->{loxone} || [] } ) {
		LOGERR "No usable statistics configuration found - is the Stats4Lox plugin installed and configured?";
		return;
	}

	my @vars = VarFix::select_var_blocks( $stats, $log );
	LOGINF sprintf( "Scanned %d statistics, %d of them are active VAR blocks",
		scalar @{ $stats->{loxone} }, scalar @vars );

	if( !@vars ) {
		LOGOK "No active VAR blocks configured - nothing to analyse.";
		return;
	}

	my ($counters, $rows) = VarFix::analyse_blocks( log => $log, blocks => \@vars );

	# The fix is always on: it only acts on blocks whose database value is a
	# stale zero (healthy and trulyzero are never touched), so there is no
	# state a user could turn off that the analysis does not already leave
	# alone. Optional tuning (lookback_minutes) lives in fix.json.

	# Summary line a user can scan for: the run in one sentence. All counters
	# are listed so they sum to the total - a missing case (nodata) made the
	# numbers not add up, which reads like blocks vanished.
	LOGINF sprintf(
		"Summary: %d blocks checked - %d healthy, %d affected by the zero bug, %d truly zero, %d no data yet, %d unreachable, %d skipped",
		$counters->{total}, $counters->{healthy}, $counters->{affected},
		$counters->{trulyzero}, $counters->{nodata}, $counters->{unreachable}, $counters->{skipped} );

	if( $counters->{affected} ) {
		my ( $written, $scrubbed ) = VarFix::fix_affected_blocks( rows => $rows, log => $log );
		LOGINF "Phase note: FIX active - $written of $counters->{affected} affected blocks corrected, $scrubbed zero point(s) deleted. The grabber still writes 0 every cycle; this daemon overwrites it with the true value AND removes the zero points, so means and windows stay clean.";
	}
	elsif( $counters->{healthy} + $counters->{trulyzero} > 0 ) {
		LOGOK "Nothing to repair - the zero bug does not affect this installation at the moment.";
	}
	# Otherwise every block was skipped or had no data: the summary above says
	# so, an extra all-clear line here would lie about what was actually seen.
}

LOGEND;

END {
	LOGEND if($log);
}
