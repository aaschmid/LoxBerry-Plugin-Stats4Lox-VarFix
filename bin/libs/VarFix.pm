package VarFix;
# The analysis shared by all phases of the Stats4Lox VarFix plugin.
#
# Reading functions only - Phase 1 (analysis) and Phase 2 (dry run) do not
# write anything. The write function for Phase 3 lives in its own module so
# that the analysis plugin cannot write by accident (not implemented in this
# version, see the plan in the README).
#
# Everything here is deliberately self-contained: no Globals.pm of the
# Stats4Lox plugin is loaded, because that module resolves paths against the
# OTHER plugin's installation and dies if it is missing. Paths are built
# from LoxBerry::System's per-plugin directories instead.

use warnings;
use strict;
use JSON;
use LoxBerry::System;

# LoxBerry::System does not export is_enabled for module use: call it fully
# qualified.
sub _enabled { return LoxBerry::System::is_enabled( $_[0] ) }

# The Stats4Lox plugin's folder name. Hard coded on purpose: this plugin's
# whole job is defined relative to that installation.
our $STATS4LOX_FOLDER = 'stats4lox';

#####################################################
# Paths of the Stats4Lox installation, resolved at runtime
#####################################################
sub stats4lox_configdir
{
	# Careful - two different "config dirs" exist on a LoxBerry:
	#
	#   $LoxBerry::System::lbpconfigdir  THIS plugin's own dir:
	#   …/config/plugins/stats4loxvarfix (the first live run proved it)
	#   $ENV{LBPCONFIG}                  the plugins config BASE:
	#   …/config/plugins                 (the second live run proved it:
	#                                    the path came out as
	#                                    …/config/plugins/plugins/stats4lox,
	#                                    so LBPCONFIG already ends in /plugins)
	#
	# The Stats4Lox plugin is a SIBLING: its dir is $LBPCONFIG/stats4lox,
	# the same pattern the s4linflux wrapper and the uninstall script use
	# ($LBPCONFIG/$PDIR). Fallback when run by hand without the LoxBerry
	# environment: $lbhomedir/config/plugins.
	my $base = $ENV{LBPCONFIG}
	        // ($LoxBerry::System::lbhomedir ? "$LoxBerry::System::lbhomedir/config/plugins" : undef)
	        // '/opt/loxberry/config/plugins';
	return "$base/$STATS4LOX_FOLDER";
}

sub stats4lox_statsfile
{
	return stats4lox_configdir() . "/stats.json";
}

sub stats4lox_credfile
{
	return stats4lox_configdir() . "/cred.json";
}

sub stats4lox_config_json
{
	return stats4lox_configdir() . "/stats4lox.json";
}

#####################################################
# The InfluxDB database Stats4Lox writes into.
# Its configuration file stats4lox.json holds influx.influxdatabase;
# the default matches Globals.pm of the Stats4Lox plugin.
#####################################################
sub influx_database_name
{
	my $file = stats4lox_config_json();
	if( -f $file ) {
		my $raw = eval {
			open( my $fh, '<', $file ) or die "$!\n";
			local $/;
			my $s = <$fh>;
			close $fh;
			$s;
		};
		if( defined $raw and !$@ ) {
			my $cfg = eval { JSON::decode_json( $raw ) };
			if( ref($cfg) eq 'HASH' and defined $cfg->{influx}->{influxdatabase}
				and $cfg->{influx}->{influxdatabase} ne '' ) {
				return $cfg->{influx}->{influxdatabase};
			}
		}
	}
	return 'stats4lox';
}

#####################################################
# Read stats.json of the Stats4Lox plugin
# Returns a hashref like the file itself: { loxone => [...] }
#####################################################
sub read_stats
{
	my %p = @_;
	my $file = stats4lox_statsfile();
	if( ! -f $file ) {
		$p{log}->ERR( "VarFix " . "stats.json not found at $file" ) if( $p{log} );
		return undef;
	}
	my $raw = eval {
		open( my $fh, '<', $file ) or die "$!\n";
		local $/;
		my $s = <$fh>;
		close $fh;
		$s;
	};
	if( $@ or !defined $raw ) {
		$p{log}->ERR("VarFix Could not read $file: $@") if( $p{log} );
		return undef;
	}
	my $data = eval { JSON::decode_json( $raw ) };
	if( $@ or ref($data) ne 'HASH' ) {
		$p{log}->ERR("VarFix $file could not be parsed as JSON: $@") if( $p{log} );
		return undef;
	}
	return $data;
}

#####################################################
# Select the blocks this plugin cares about
#
# By TYPE, from a configurable list. The first draft matched exactly 'Var',
# the type measured in issue #163 - and the very first live run disproved
# that narrow gate: the reporting installation's affected block is a
# 'HItcOut' (a Loxone climate output block, newer than the language files)
# with the same zero-on-/all behaviour. The affected set is a property of
# the Miniserver firmware, not of one type name, so the list is
# configurable and ships with the two measured types. A user extends it by
# putting one type name per line into
#
#   config/plugins/stats4loxvarfix/types.txt
#
# (case-insensitive, comments with #, the file is optional). The list is
# read once per analysis cycle - cheap, and a changed file takes effect
# without restarting the daemon.
#
# Returns a list of hashrefs.
#####################################################
sub select_var_blocks
{
	my ($stats, $log) = @_;
	return () if( ref($stats) ne 'HASH' or ref($stats->{loxone}) ne 'ARRAY' );

	my %wanted = map { uc($_) => 1 } affected_types( $log );

	my @out;
	foreach my $e ( @{ $stats->{loxone} } ) {
		next if( !defined $e->{msno} or !defined $e->{uuid} );
		# measurementname is the measurement the fix would write into - an empty
		# one passes defined() but makes dryrun_line return undef later: the
		# block would count as affected yet log no line. Treated as missing.
		next if( !defined $e->{measurementname} or $e->{measurementname} eq '' );
		next if( !_enabled( $e->{active} ) );
		next if( !$wanted{ uc( $e->{type} // '' ) } );
		push @out, $e;
	}
	return @out;
}

#####################################################
# The affected types: the shipped default plus the optional user file
#####################################################
sub affected_types
{
	my ($log) = @_;
	# Both are measured against the same Miniserver:
	#   Var      Loxone variables, issue #163, /all answers 0.0 while the
	#            bare query returns 95.0
	#   HItcOut  climate output block, same installation, /all answers
	#            0.0° while the bare query returns 21.4°
	my @types = ( 'Var', 'HItcOut' );

	my $file = own_types_file();
	if( defined $file and -f $file ) {
		if( open( my $fh, '<', $file ) ) {
			while( my $line = <$fh> ) {
				$line =~ s/#.*//;              # comments
				$line =~ s/^\s+|\s+$//g;       # trim
				next if( $line eq '' );
				# Purely informational, but the user should see it: a type on
				# this list gets BARE-queried every cycle, and on some types
				# (VirtualOutCmd, see issue #143) that can WRITE to the
				# Miniserver. Shipped defaults are measured safe; an added
				# one is the user's own responsibility, so it says so.
				$log->WARN("VarFix types.txt adds '$line' - its blocks are queried WITHOUT /all every cycle, and on some block types that can WRITE to the Miniserver (issue #143 of Stats4Lox-NG). Only add types you know are safe to read bare.") if( $log );
				push @types, $line;
			}
			close $fh;
		}
	}
	return @types;
}

# This plugin's own config dir - where an optional types.txt lives.
sub own_types_file
{
	# $LoxBerry::System::lbpconfigdir is THIS plugin's config dir
	# (…/config/plugins/stats4loxvarfix), which is exactly right here.
	return "$LoxBerry::System::lbpconfigdir/types.txt";
}

#####################################################
# InfluxDB query through the shipped s4linflux wrapper
#####################################################
# Uses the Stats4Lox plugin's s4linflux, which resolves the credentials from
# its own cred.json. Expects the plugin's bin dir on the PATH built by the
# LoxBerry cron environment. Falls back to the absolute path so the script
# also works when run by hand.
sub influx_execute
{
	my ($sql, $extra_args) = @_;
	my $bin = "s4linflux";
	unless( `which $bin 2>/dev/null` ) {
		$bin = "/opt/loxberry/bin/plugins/$STATS4LOX_FOLDER/s4linflux";
	}
	if( !-x $bin ) {
		return ( undef, "influx client not found ($bin) - is the Stats4Lox plugin installed?" );
	}
	# The wrapper passes user and password but NO database - its callers pass
	# one themselves (s4l_backup.pl: "-database ..." before -execute). Without
	# it the CLI answers every query with "database name required". The name
	# comes from stats4lox's own configuration, default "stats4lox".
	my $database = influx_database_name();
	# -format csv: without it the influx CLI prints its default COLUMN format
	# (an aligned table like "1797197596000000000 0"), which the parser below
	# cannot read as CSV. The raw output in the error of the previous live run
	# identified exactly that.
	my @cmd = ( $bin, '-ssl', '-unsafeSsl', '-database', $database,
	            '-format', 'csv', @{ $extra_args || [] }, '-execute', $sql );
	# s4linflux is a bash script reading credentials from its plugin's config:
	# it needs $LBPCONFIG, which the LoxBerry environment provides. Make sure
	# it is set also when run by hand outside the LoxBerry env. LBPCONFIG is
	# the plugins config base (…/config/plugins) - see stats4lox_configdir.
	local $ENV{LBPCONFIG} = $ENV{LBPCONFIG} // '/opt/loxberry/config/plugins';
	# stderr is captured TOO: a failed query prints its reason there and exits
	# non-zero. Without the stderr the log could only say 'exited with code 2'
	# - the live DELETE failures did exactly that, and the reason (InfluxQL
	# rejects the query shape) was invisible. capture_merged keeps stdout and
	# stderr in one string; for SELECT parsing the stderr lines of a
	# successful run are empty, so nothing pollutes the output.
	my $out = eval {
		require Capture::Tiny;
		Capture::Tiny::capture_merged( sub { system(@cmd) } );
	};
	if( $@ ) {
		return ( undef, "influx client failed: $@" );
	}
	# The exit code IS the result. A failed query or DELETE exits non-zero,
	# prints its error to stderr and may leave stdout empty - treating that
	# as output would count failed DELETEs as deleted zeros and empty SELECT
	# results as "no zeros exist". This was the silent-failure path of the
	# scrubbing until this check existed.
	if( $? != 0 ) {
		my $reason = $out // '';
		$reason =~ s/\s+/ /g;
		return ( undef, "influx exited with code $? for: " . substr( $sql, 0, 80 )
		             . " | reason: " . substr( $reason, 0, 200 ) );
	}
	return ( $out, undef );
}

#####################################################
# Read the last value of the Default field of a measurement
# Returns (value, error). value is undef when nothing was found.
#####################################################
sub influx_last_default
{
	my %p = @_;
	my $m = $p{measurement} or return ( undef, 'no measurement given' );
	my $uuid = $p{uuid} or return ( undef, 'no uuid given' );
	my $sql = sprintf(
		q{SELECT "Default" FROM "%s" WHERE "uuid"='%s' ORDER BY "time" DESC LIMIT 1},
		influxql_quote_identifier( $m ), influxql_quote_string( $uuid ) );
	my ($out, $err) = influx_execute( $sql );
	return ( undef, $err ) if( $err );
	if( !$out or $out =~ /no results/i ) {
		return ( undef, undef );   # series exists but empty, or absent
	}

	# Parse the CSV the influx CLI prints for -execute:
	#
	#   name,time,Default
	#   Außenluftfeuchtigkeit,2026-12-13T22:29:00Z,0
	#
	# Split into lines, drop the header, take the LAST data line (LIMIT 1
	# means there is exactly one) and read the value from its last column.
	# Deliberately tolerant about the timestamp shape and about how many
	# columns the header names: what matters is that the line has a value in
	# the last position. Everything unparseable is reported WITH the raw
	# output - the first live run skipped all seven blocks with an opaque
	# "unexpected influx row", and only the raw output could have said why.
	my @lines = grep { /\S/ } split( /\r?\n/, $out );
	my @data = grep { !/^name,/ } @lines;      # drop the CSV header
	if( !@data ) {
		return ( undef, "unexpected influx output for $m: " . join( ' | ', map { substr( $_, 0, 80 ) } @lines ) );
	}
	my $row = $data[-1];
	my @cols = split( /,/, $row, -1 );
	my $val;
	if( @cols >= 2 ) {
		# CSV: name,time,value or time,value
		$val = $cols[-1];
	}
	elsif( $row =~ /^\d+\s+(-?[0-9.eE+-]+)$/ ) {
		# Table format that slips through despite -format csv (e.g. an older
		# CLI ignoring the flag): "epoch value", space-separated. The raw
		# output of the v0.1.8 live run identified exactly that shape.
		$val = $1;
	}
	else {
		return ( undef, "unexpected influx row for $m: " . substr( $row, 0, 80 ) );
	}
	return ( undef, undef ) if( !defined $val or $val eq '' );
	return ( $val, undef );
}

#####################################################
# The bare Miniserver query. Returns (value, error)
# Deliberately WITHOUT /all: that is where the Miniserver answers 0
# for VAR blocks. See issue #163.
#####################################################
sub miniserver_bare_value
{
	my ($msno, $uuid) = @_;
	# LoxBerry::IO::mshttp_call2 returns ($body, $status)
	my ($body, $status) = LoxBerry::IO::mshttp_call2(
		$msno, "/jdev/sps/io/" . $uuid );
	if( !$body or !ref($status) or ($status->{code} // '') ne '200' ) {
		return ( undef, "HTTP " . (ref($status) ? ($status->{code} // '?') : '?') );
	}
	my $json = eval { JSON::decode_json( $body ) };
	if( $@ or !defined $json->{LL}->{value} ) {
		return ( undef, "unparsable Miniserver response" );
	}
	return ( $json->{LL}->{value}, undef );
}

#####################################################
# Analyse a list of blocks and count the cases.
# Returns ( \%counters, \@results ) - the counters are what the summary
# line of the daemon reports, the results are the per-block snapshots.
#####################################################
sub analyse_blocks
{
	my %p = @_;
	my ($blocks, $log) = ( $p{blocks}, $p{log} );

	my %counters = ( total => scalar @{$blocks}, healthy => 0, affected => 0,
	                 trulyzero => 0, unreachable => 0, skipped => 0, nodata => 0 );
	my @rows;

	foreach my $b ( @{$blocks} ) {
		my $r = analyse_block( block => $b, log => $log );
		push @rows, $r;
		my $case = $r->{case} // 'skipped';
		$counters{$case}++ if( exists $counters{$case} );
	}
	return ( \%counters, \@rows );
}

#####################################################
# Phase 3: the fix. Writes the true value of every AFFECTED block into
# the SAME series the grabber writes into - the dry-run lines of Phase 2
# are the executable specification, and this executes them.
#
# Gated by fix_enabled(): config/plugins/stats4loxvarfix/fix.json with
# "enabled": true. The file missing or false means DRY-RUN, nothing is
# written - the fail-safe default of the whole phase concept.
#
# Failure handling: a failed write does not end the world - the next cycle
# tries again. But a block that fails repeatedly would hammer the database
# every minute, so each block's consecutive failures are counted and after
# five the block sits out for ten minutes (in-memory, daemon lifetime; a
# restart forgets it, which is acceptable for a correctness fix).
#####################################################

my %write_failures;      # uuid => consecutive failed writes
my %write_suspended;     # uuid => epoch until which the block sits out
use constant MAX_WRITE_FAILURES => 5;
use constant WRITE_SUSPEND_SECS  => 600;

sub fix_enabled
{
	my $file = "$LoxBerry::System::lbpconfigdir/fix.json";
	return 0 if( !-f $file );
	my $raw = eval {
		open( my $fh, '<', $file ) or die "$!\n";
		local $/;
		my $s = <$fh>;
		close $fh;
		$s;
	};
	return 0 if( $@ or !defined $raw );
	my $cfg = eval { JSON::decode_json( $raw ) };
	return 0 if( ref($cfg) ne 'HASH' );
	my $e = $cfg->{enabled};
	# Accept the JSON boolean (decode_json gives a JSON::PP::Boolean for
	# true/false) and the string forms - both "true" and true mean on.
	return 0 if( !defined $e );
	return 1 if( ref($e) and ref($e) eq 'JSON::PP::Boolean' and $e );
	return ( $e =~ /^true$/i ) ? 1 : 0;
}

# How far back the zero scrubbing reaches, from fix.json ("lookback_minutes",
# optional, default 30). The cycle's own zero is always covered; a larger
# span also cleans older history. 30 minutes is the sweet spot for this
# installation: it covers every zero the grabber could have written since
# the last correction even across a daemon restart, without running a
# growing number of DELETEs over days.
sub fix_lookback_minutes
{
	my $file = "$LoxBerry::System::lbpconfigdir/fix.json";
	return 30 if( !-f $file );
	my $raw = eval {
		open( my $fh, '<', $file ) or die "$!\n";
		local $/;
		my $s = <$fh>;
		close $fh;
		$s;
	};
	return 30 if( $@ or !defined $raw );
	my $cfg = eval { JSON::decode_json( $raw ) };
	return 30 if( ref($cfg) ne 'HASH' );
	my $m = $cfg->{lookback_minutes};
	return 30 if( !defined $m or $m !~ /^[0-9]+$/ or $m < 1 );
	return $m + 0;
}

# Executes the dry-run lines. Returns the number of points written.
sub fix_affected_blocks
{
	my %p = @_;
	my ($rows, $log) = ( $p{rows}, $p{log} );

	my $written = 0;
	my $scrubbed = 0;
	my $now = time();

	foreach my $r ( @{$rows} ) {
		next if( ($r->{case} // '') ne 'affected' );
		my $uuid = $r->{uuid} // '';

		my $until = $write_suspended{$uuid} // 0;
		if( $until > $now ) {
			$log->INF("VarFix '$r->{name}': write suspended after repeated failures until " . scalar( localtime( $until ) ) ) if( $log );
			next;
		}

		my $line = $r->{dryrun_line};
		if( !defined $line ) {
			# Should not happen - the affected case builds the line. But a
			# non-numeric value would end here (dryrun_line returns undef),
			# and that is exactly the visible failure the dry run wanted.
			$log->ERR("VarFix '$r->{name}': no valid line protocol for this block - not written") if( $log );
			next;
		}

		# INSERT of the exact point. No timestamp in the line: InfluxDB
		# stamps at write time, which is the definition of the fix.
		my ($out, $err) = influx_execute( "INSERT " . $line );
		if( defined $err ) {
			$write_failures{$uuid} = ( $write_failures{$uuid} // 0 ) + 1;
			if( $write_failures{$uuid} >= MAX_WRITE_FAILURES ) {
				$write_suspended{$uuid} = $now + WRITE_SUSPEND_SECS;
				delete $write_failures{$uuid};
				$log->ERR("VarFix '$r->{name}': write failed " . MAX_WRITE_FAILURES . " times in a row - suspending writes for " . WRITE_SUSPEND_SECS . " s ($err)") if( $log );
			}
			else {
				$log->WARN("VarFix '$r->{name}': write failed (" . $write_failures{$uuid} . ". attempt): $err") if( $log );
			}
			next;
		}

		delete $write_failures{$uuid};
		$written++;
		$log->OK("VarFix '$r->{name}': WROTE $r->{would_write} into '$r->{measurement}' (was $r->{db_value})") if( $log );

		# Scrub the zeros this cycle produced - and, with a larger lookback,
		# the historical zero window gradually. Without this the series would
		# hold both the grabber's 0 and the true value per minute, and every
		# mean() over a window would be garbage: (0 + 94) / 2 = 47. InfluxQL
		# cannot DELETE by field value, so the zeros are found by timestamp
		# first, then deleted one by one. Deletion and correction run in the
		# same cycle, back to back: what the next analysis reads as the last
		# value is the true one, not a stale 0.
		my $deleted = scrub_zeros( measurement => $r->{measurement}, uuid => $uuid, log => $log );
		$scrubbed += $deleted if( $deleted );
	}
	return wantarray ? ( $written, $scrubbed ) : $written;
}

#####################################################
# RFC3339 timestamp -> nanosecond epoch. The primary path for the
# zero-scrub listing: the installed influx CLI rejects -epoch outright and
# renders time as
# 2026-12-13T22:29:00Z. Assumes UTC (the Z suffix); a timestamp with an
# explicit offset is not produced by influx, so it is not handled.
#####################################################
sub _rfc3339_to_ns
{
	my ($s) = @_;
	return undef if( !defined $s or $s !~ /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})Z$/ );
	my ($y, $mo, $d, $h, $mi, $sec) = ( $1, $2, $3, $4, $5, $6 );
	my $epoch = eval { require Time::Local; Time::Local::timegm( $sec, $mi, $h, $d, $mo - 1, $y ) };
	return undef if( $@ or !defined $epoch );
	return $epoch . '000000000';
}

#####################################################
# Delete the zero points of one series within the lookback window.
#
# InfluxQL's DELETE cannot filter by field value, so the zero timestamps
# are queried first and deleted one by one. Exact-timestamp DELETEs only:
# the true value written by this same cycle sits NEXT to the zero in time,
# never AT the same instant, so a point-exact DELETE cannot touch it. The
# failure mode of a failed DELETE is a stale zero that the next cycle will
# try again - never data loss of a true value.
#####################################################
sub scrub_zeros
{
	my %p = @_;
	my ($measurement, $uuid, $log) = ( $p{measurement}, $p{uuid}, $p{log} );
	my $minutes = fix_lookback_minutes();

	# The zero points within the lookback window. The time column arrives as
	# RFC3339 - the installed influx CLI rejects "-epoch" outright (live
	# finding: "flag provided but not defined"), so the extraction below
	# converts via the RFC3339 fallback instead of requesting epochs. The
	# _rfc3339_to_ns helper and the rows-without-timestamps WARN keep the
	# scrub from ever being a silent no-op.
	my $sql = sprintf(
		q{SELECT time, "Default" FROM "%s" WHERE "uuid"='%s' AND "Default" = 0 AND time > now() - %dm},
		influxql_quote_identifier( $measurement ), influxql_quote_string( $uuid ), $minutes );
	my ($out, $err) = influx_execute( $sql );
	if( defined $err ) {
		$log->WARN("VarFix '$measurement': could not list the zero points - nothing deleted this cycle ($err)") if( $log );
		return 0;
	}

	# Extract the epochs. The time column arrives as RFC3339; the conversion
	# below turns each into a nanosecond epoch for the DELETE. A WARN when
	# rows exist but no epoch could be extracted: without
	# it, "scrub did nothing" and "no zeros exist" would be indistinguishable
	# - the exact silent no-op this function must never be.
	my @epochs;
	my @rows_data;
	foreach my $row ( grep { /\S/ } split( /\r?\n/, $out // '' ) ) {
		next if( $row =~ /^name[,\s]/ );   # CSV or table header
		push @rows_data, $row;
		foreach my $tok ( split( /[\s,]+/, $row ) ) {
			push @epochs, $tok if( $tok =~ /^\d{16,19}$/ );   # ns epoch
			push @epochs, _rfc3339_to_ns( $tok ) if( $tok =~ /^\d{4}-\d{2}-\d{2}T/ );
		}
	}
	if( @rows_data and !@epochs ) {
		$log->WARN("VarFix '$measurement': found " . scalar(@rows_data) . " data row(s) but no parsable timestamp - nothing deleted this cycle. Raw first row: " . substr( $rows_data[0], 0, 80 )) if( $log );
		return 0;
	}
	return 0 if( !@epochs );

	# Range DELETEs over contiguous zero RUNS, not one DELETE per point.
	# Two reasons, both measured in the live run: the point-exact DELETE
	# form (time = <ns>ns) failed with exit code 2 on every single point,
	# and even a working per-point form would have meant ~12000 sequential
	# calls for the historical window. A range over a run of consecutive
	# zeros is one call regardless of how many points the run holds.
	#
	# The ranges are deliberately WIDENED by one nanosecond on each side:
	# time >= start AND time <= end would include a neighbour point at
	# exactly the boundary - the true values this function must never
	# touch sit right next to the zeros (the grabber writes every minute,
	# the zeros are every minute), so the bounds must exclude them. The
	# widening turns the bounds into an open interval around each run:
	# from just after the last true value before the run to just before
	# the first true value after it. The run boundaries are the zero
	# timestamps themselves, and a point exactly at the boundary is one
	# of the zeros - so widening by one ns and using >= / <= keeps every
	# zero and excludes every true value, whose timestamps differ by at
	# least a second from the zeros (they are written at different
	# seconds by different processes).
	my @runs;   # each: [ start_ns, end_ns, point_count ]
	my ($run_start, $run_prev, $run_count);
	foreach my $ns ( sort { $a <=> $b } @epochs ) {
		if( defined $run_prev and $ns - $run_prev <= 60_000_000_000 ) {
			$run_prev = $ns;        # same run (<= 60 s gap between zeros)
			$run_count++;
		}
		else {
			push @runs, [ $run_start, $run_prev, $run_count ] if( defined $run_start );
			( $run_start, $run_prev, $run_count ) = ( $ns, $ns, 1 );
		}
	}
	push @runs, [ $run_start, $run_prev, $run_count ] if( defined $run_start );

	my $deleted = 0;
	foreach my $run ( @runs ) {
		my ($start, $end) = @{$run};
		my $sql = sprintf(
			q{DELETE FROM "%s" WHERE "uuid"='%s' AND time >= %dns AND time <= %dns},
			influxql_quote_identifier( $measurement ), influxql_quote_string( $uuid ),
			$start - 1, $end + 1 );
		my (undef, $err) = influx_execute( $sql );
		if( defined $err ) {
			$log->WARN("VarFix '$measurement': could not delete the zeros from $start to $end ($err)") if( $log );
			next;
		}
		$deleted += $run->[2];
	}
	if( $log ) {
		if( $deleted ) {
			$log->INF("VarFix '$measurement': deleted $deleted zero point(s) in " . scalar(@runs) . " range(s) from the last $minutes minute(s)");
		}
		elsif( @runs ) {
			$log->WARN("VarFix '$measurement': " . scalar(@runs) . " zero range(s) found but none deleted");
		}
	}
	return $deleted;
}

#####################################################
# The analysis for one block. Nothing is written.
# Returns a hashref with the case in plain text and a value snapshot.
#####################################################
sub analyse_block
{
	my %p = @_;
	my ($e, $log) = ( $p{block}, $p{log} );
	my $name = $e->{name} // $e->{measurementname} // $e->{uuid};

	my $result = {
		name          => $name,
		measurement   => $e->{measurementname},
		uuid          => $e->{uuid},
		msno          => $e->{msno},
		type_stored   => $e->{type},
		case          => 'skipped',
		ms_value      => undef,
		db_value      => undef,
		would_write   => undef,
		dryrun_line   => undef,   # Phase 2: the exact line protocol a write WOULD put
	};

	# --- true value from the Miniserver -------------------------------
	my ($msv, $mserr) = miniserver_bare_value( $e->{msno}, $e->{uuid} );
	if( defined $mserr ) {
		$result->{case} = 'unreachable';
		$result->{error} = $mserr;
		$log->WARN("VarFix '$name': Miniserver not readable ($mserr) - skipped");
		return $result;
	}
	$result->{ms_value} = $msv;

	# --- the value the grabber has written ------------------------------
	my ($dbv, $dberr) = influx_last_default(
		measurement => $e->{measurementname}, uuid => $e->{uuid} );
	if( defined $dberr ) {
		$result->{case} = 'skipped';
		$result->{error} = $dberr;
		$log->WARN("VarFix '$name': InfluxDB query failed ($dberr) - skipped");
		return $result;
	}
	$result->{db_value} = $dbv;

	if( !defined $dbv ) {
		# No data at all yet - not necessarily a bug, e.g. block added today
		# while everything works.
		$result->{case} = 'nodata';
		$log->INF("VarFix '$name': no data in InfluxDB yet (measurement '$e->{measurementname}' with uuid '$e->{uuid}') - nothing to analyse");
		return $result;
	}

	# --- the four cases --------------------------------------------------
	my $ms_zero = looks_zero( $msv );
	my $db_zero = looks_zero( $dbv );

	if( $ms_zero && $db_zero ) {
		$result->{case} = 'trulyzero';
		$log->INF("VarFix '$name': Miniserver answers 0 AND database holds 0 - if this is wrong, check the Miniserver answer of /jdev/sps/io/$e->{uuid}/all directly; a fix would write nothing.");
	}
	elsif( $ms_zero && !$db_zero ) {
		$result->{case} = 'healthy';
		$log->OK("VarFix '$name': Miniserver is 0, database holds $dbv - consistent, nothing to repair.");
	}
	elsif( !$ms_zero && $db_zero ) {
		$result->{case} = 'affected';
		$result->{would_write} = $msv;
		# The exact line protocol the writing phase would put, built here so
		# the dry-run log shows what a write does BEFORE anything writes.
		# Mirrors the grabber's point shape exactly (same tags, same field,
		# source=grabber) so both land in the same series - see dryrun_line().
		my $line = dryrun_line( $e, $msv );
		$result->{dryrun_line} = $line;
		# INF, not ERR: the affected state is the normal condition of this
		# plugin while the upstream grabber is unfixed - it is what the plugin
		# EXISTS for, and painting it red every cycle devalued the log's real
		# errors (the review put it as 'ERROR is a bit over the top'). An
		# actually failing write is an ERR; this state is an observation.
		$log->INF("VarFix '$name': AFFECTED by issue #163 - Miniserver answers $msv, database holds $dbv.");
		# The line protocol is DEBUG material: it is the executable
		# specification of the write, useful while verifying the fix, noise
		# once it runs. LoxBerry loglevel 6 shows it, the default level 3
		# hides it.
		$log->DEB("VarFix '$name': would write line protocol: $line") if( defined $line );
	}
	else {
		$result->{case} = 'healthy';
		$log->OK("VarFix '$name': Miniserver answers $msv, database holds $dbv - consistent, nothing to repair.");
	}
	return $result;
}

#####################################################
# Quoting for the two spots of the InfluxQL query that carry values from
# stats.json: the measurement name (double-quoted identifier) and the uuid
# (single-quoted string literal).
#
# The file is written by the Stats4Lox web interface, so everyone with
# access to it is already an admin of this machine - the practical exposure
# is small. But the query is built from that file, and both quoting helpers
# make the safe form explicit instead of relying on the parser being
# forgiving. InfluxQL also runs only ONE statement per -execute, so a
# breakout could never append a second query anyway; this is defence in
# depth, not a closed gate.
#
# Identifiers: double quotes inside a double-quoted identifier are escaped
# by doubling them (InfluxQL follows SQL here).
# Strings: InfluxQL string literals know no escape sequences, so a single
# quote simply ends the literal - the only safe form is to drop the quote
# characters from the value. A uuid is a hex-with-dashes string and a
# measurement name is user text; neither legitimately contains a quote.
#####################################################
sub influxql_quote_identifier
{
	my ($s) = @_;
	$s //= '';
	$s =~ s/"/""/g;
	return $s;
}

sub influxql_quote_string
{
	my ($s) = @_;
	$s //= '';
	$s =~ s/'//g;
	return $s;
}

#####################################################
# The truth-test for "0" that works on both strings and numbers.
# strict: numeric-looking only, exactly zero.
#####################################################
# The line protocol point the writing phase WOULD put (Phase 2 dry run).
#
# Mirrors the grabber's point shape exactly - same measurement, same tags
# (incl. source=grabber), same field "Default" - so the corrected point
# lands in the SAME series the grabber writes into and Grafana continues
# the existing curve without a second one. The escaping follows
# Stats4Lox::influx_lineprot: measurement and tag values escape comma and
# space, the field value stays numeric.
#
# No timestamp on purpose: without one, InfluxDB stamps the point at
# write time, which is what a fix phase wants ("the most recent point is
# correct as of now").
#####################################################
sub dryrun_line
{
	my ($e, $value) = @_;
	return undef if( !defined $value );
	# Only numbers go into a field. The analysis gates the affected case on a
	# numeric value already, but that coupling is implicit - if looks_zero or
	# the Miniserver answer ever changes, this here is the last line of
	# defence before an invalid line protocol would be built. A non-number
	# makes the dry run fail VISIBLY (no line logged) instead of Phase 3
	# failing at write time.
	return undef unless( _is_number( $value ) );

	my $m = $e->{measurementname} // '';
	return undef if( $m eq '' );
	$m =~ s/([ ,])/\\$1/g;

	my @tags;
	push @tags, "source=grabber";
	for my $k (qw(name description uuid type category room msno)) {
		my $v = $e->{$k};
		# Truthiness, not defined-and-nonempty: the grabber composes its tags
		# with "if ($results->{$k})" - a value of "0" would be SKIPPED by the
		# grabber. Parity means parity: the same value must be skipped here,
		# or the series would differ by one tag. (In practice msno is never 0
		# and no type is "0" - but the check mirrors the grabber, not what
		# should be.)
		next if( !$v );
		$v =~ s/([ ,])/\\$1/g;
		push @tags, "$k=$v";
	}

	return $m . ',' . join( ',', @tags ) . ' Default=' . $value;
}

#####################################################
#####################################################
# Is this a plain or scientific-notation number?
# One definition of "number" for the whole module: the dry run's field
# validation and the analysis's zero test must never disagree about what a
# value is, so both use this. InfluxDB's CSV output prints large and small
# floats in scientific notation (1e+06, 2.5e-07) - such a value is never
# zero, so the extended pattern cannot create an "affected" case that a
# plain pattern would have missed; it only keeps the definition honest.
#####################################################
sub _is_number
{
	my ($v) = @_;
	return 0 if( !defined $v );
	return $v =~ /^-?(?:[0-9]+(?:\.[0-9]+)?|\.[0-9]+)(?:[eE][-+]?[0-9]+)?$/ ? 1 : 0;
}

sub looks_zero
{
	my ($v) = @_;
	return 0 if( !defined $v );
	return 0 unless( _is_number( $v ) );
	return ($v == 0) ? 1 : 0;
}

1;
