#!/usr/bin/perl
# Stats4Lox VarFix - Phase 1: analyse only, nothing is written.
#
# Reads the statistics configuration of the Stats4Lox plugin, selects the
# Loxone variable blocks (type "Var"), and compares for each of them:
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
use Getopt::Long;
use FindBin qw($Bin);
use lib "$Bin/libs";
use VarFix;

my $log = LoxBerry::Log->new(
	name => 'VarFix',
	filename => "$lbplogdir/varfix.log",
	append => 1,
	loglevel => 6,   # always verbose: this plugin's whole job is its log
	addtime => 1,
);

LOGSTART "Stats4Lox VarFix - analysis run";

my $stats = VarFix::read_stats( log => $log );
if( !$stats or !@{ $stats->{loxone} || [] } ) {
	LOGERR "No usable statistics configuration found - is the Stats4Lox plugin installed and configured?";
	LOGEND;
	exit 1;
}

my @vars = VarFix::select_var_blocks( $stats );
LOGINF sprintf( "Scanned %d statistics, %d of them are active VAR blocks",
	scalar @{ $stats->{loxone} }, scalar @vars );

if( !@vars ) {
	LOGOK "No active VAR blocks configured - this plugin has nothing to do here.";
	LOGEND;
	exit 0;
}

my ($counters, $rows) = VarFix::analyse_blocks( log => $log, blocks => \@vars );

# Summary line a user can scan for: the run in one sentence.
LOGINF sprintf(
	"Summary: %d VAR blocks checked - %d healthy, %d affected by the zero bug, %d truly zero, %d unreachable, %d skipped",
	$counters->{total}, $counters->{healthy}, $counters->{affected},
	$counters->{trulyzero}, $counters->{unreachable}, $counters->{skipped} );

if( $counters->{affected} ) {
	LOGINF "Phase note: a writing phase would requeue the affected blocks with their true value. Nothing was written in this run (analysis only).";
}
else {
	LOGOK "Nothing to repair - the zero bug does not affect this installation at the moment.";
}

LOGEND;
exit 0;

END {
	LOGEND if($log);
}
