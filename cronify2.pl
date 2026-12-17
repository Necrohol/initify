#!/usr/bin/perl
# (c) goose121, 2017
### (c) Necrose99 mods... 
# Released under the MIT license
### assumes noobs or crontab Daemon might not be running...
### ie check timer ⏲️  or adds a portable openrc-run 
### regardless of chron or not that mirrors systemd timer... 
### gives options on converting 

use warnings;
#use strict;
use v5.10.1;
use feature "switch";
use Getopt::Long;
use Pod::Usage;
use File::Basename;
use File::Spec;

my $type = "simple";
my @cmds_start = ();
my @cmds_stop = ();
my $pidfile = "";
my $desc = "";
my $on_calendar = "";
my $on_boot_sec = "";
my @timestamps = ();

# parse CLI args
my %opt;
GetOptions(\%opt,
           "name=s",
           "config|C=s",
           "daemonize|D",
           "timer-daemon|T",
           "cron",
           "interval|I=i",
           "ensure-cron",
           "help|?") || pod2usage(2);
pod2usage() if ($opt{help});

# sanity checks
my $USAGE = "Usage: cronify2.pl [options] some-systemd.{service,timer}";
unless (@ARGV > 0 && $ARGV[0] =~ /^(.*\/)?([^\/.]+)\.(service|timer)$/) {
    print "no *.service or *.timer file specified - quitting\n$USAGE\n";
    exit;
}

my $input_file = $ARGV[0];
unless (-e "$input_file") {
    print "can not find unit file: '$input_file' - quitting\n$USAGE\n";
    exit;
}

# Optional check for virtual/cron / crond presence on Gentoo
if ($opt{"ensure-cron"}) {
    my $has_cron = 0;
    for my $bin (qw(/usr/sbin/crond /usr/bin/crontab /usr/sbin/fcron)) {
        $has_cron = 1 if -x $bin;
    }
    unless ($has_cron) {
        print STDERR "Warning: No cron binary found; on Gentoo install a virtual/cron provider (e.g. sys-process/cronie or sys-process/dcron)\n";
    }
}

# Build list of unit files to parse
my ($base, $dir, $ext) = fileparse($input_file, qr/\.(service|timer)$/);
my @files_to_parse = ($input_file);

if ($ext eq ".timer") {
    my $paired_svc = File::Spec->catfile($dir, "$base.service");
    push @files_to_parse, $paired_svc if -e $paired_svc;
}
elsif ($ext eq ".service") {
    my $paired_tmr = File::Spec->catfile($dir, "$base.timer");
    push @files_to_parse, $paired_tmr if -e $paired_tmr;
}

my $svc_name = $base;
$svc_name = $opt{name} if (defined $opt{name} && length $opt{name});
my $service = File::Spec->catfile($dir, $svc_name);

sub parse_timespan_seconds {
    my ($span) = @_;
    return 0 unless defined $span && length $span;
    $span = lc $span;
    $span =~ s/^\s+|\s+$//g;

    return $1 if $span =~ /^(\d+)s?(?:ec(?:ond)?s?)?$/;
    return $1 * 60 if $span =~ /^(\d+)m(?:in(?:ute)?s?)?$/;
    return $1 * 3600 if $span =~ /^(\d+)h(?:r|our)?s?$/;
    return $1 * 86400 if $span =~ /^(\d+)d(?:ay)?s?$/;
    return $1 * 604800 if $span =~ /^(\d+)w(?:eek)?s?$/;
    return 0;
}

sub parse_on_calendar {
    my ($spec) = @_;
    my @timestamp = ("*", "*", "*", "*", "*");

    if ($spec =~ /^(hourly|daily|monthly|yearly)$/) {
        @timestamp = ('@' . $spec);
    }
    elsif ($spec =~ /minutely/) {
        @timestamp = ("*", "*", "*", "*", "*");
    }
    elsif ($spec =~ /weekly/) {
        # Systemd does weekly on Mondays; force mon for consistency
        @timestamp = ("0", "0", "*", "*", "mon");
    }
    elsif ($spec =~ /quarterly/) {
        @timestamp = ("0", "0", "1", "1,4,7,10", "*");
    }
    elsif ($spec =~ /semiannually|semianually/) {
        @timestamp = ("0", "0", "1", "1,7", "*");
    }
    else {
        my @parts = split /\s+/, lc $spec;
        my $dotw = "(?|(mon|fri|sun)(?:day)?|(tue)(?:sday)?|(wed)(?:nesday)?|(thu)(?:rsday)?|(sat)(?:urday)?)";

        if (@parts && $parts[0] =~ /^${dotw}(?:\.\.${dotw})?(?:,${dotw}(?:\.\.${dotw})?)*$/i) {
            my @ts_dotw = ();
            my $days = shift @parts;
            foreach my $day (split /,/, $days) {
                if ($day =~ m/^(${dotw})(?:\.\.(${dotw}))?$/) {
                    my ($d1, $d2) = ($1, $2);
                    if (defined $d2 && length $d2 && $d1 ne $d2) {
                        push @ts_dotw, "$d1-$d2";
                    }
                    else {
                        push @ts_dotw, $d1;
                    }
                }
            }
            $timestamp[4] = join ",", @ts_dotw if @ts_dotw;
        }

        if (@parts && $parts[0] =~ m/^([0-9]{4}|\*)-([0-9]{1,2}|\*)-([0-9]{1,2}|\*)$/) {
            shift @parts;
            if ($1 ne "*") {
                print STDERR "Warning: Ignoring non-'*' year field in timer\n";
            }
            $timestamp[2] = $3; # day of month
            $timestamp[3] = $2; # month
        }

        if (@parts && $parts[0] =~ m/^(?:\*|[0-9]{1,2}):([0-9]{1,2})(?::([0-9]{1,2}))?$/) {
            shift @parts;
            my ($hr_raw, $min, $sec) = ($1, $2, $3);
            my $hr = ($hr_raw eq "*") ? "*" : $hr_raw;
            if (defined $sec && int($sec) != 0) {
                print STDERR "Warning: Ignoring non-zero seconds field in timer\n";
            }
            $timestamp[0] = $min;
            $timestamp[1] = $hr;
        }
    }

    return \@timestamp;
}

# parse paired unit files
foreach my $file (@files_to_parse) {
    open my $in, '<', $file or die "Cannot open $file: $!\n";
    while (my $line = <$in>) {
        $line =~ s/\s+$//;
        next if $line eq "" || $line =~ /^\s*[#;]/;

        if ($line =~ m/^Type\s*=\s*(.*)/) {
            $type = $1;
        }
        elsif ($line =~ m/^ExecStart\s*=\s*(.*)/) {
            if (length $1) {
                push(@cmds_start, $1);
            }
            else {
                @cmds_start = ();
            }
        }
        elsif ($line =~ m/^ExecStop\s*=\s*(.*)/) {
            if (length $1) {
                push(@cmds_stop, $1);
            }
            else {
                @cmds_stop = ();
            }
        }
        elsif ($line =~ m/^PIDFile\s*=\s*(.*)/) {
            $pidfile = $1 if length $1;
        }
        elsif ($line =~ m/^Description\s*=\s*(.*)/) {
            $desc = $1 if $desc eq "";
        }
        elsif ($line =~ m/^OnCalendar\s*=\s*(.*)/) {
            $on_calendar = $1;
            push @timestamps, parse_on_calendar($1);
        }
        elsif ($line =~ m/^OnBootSec\s*=\s*(.*)/) {
            $on_boot_sec = $1;
        }
    }
    close $in;
}

my @cmd_path;
my @cmd_argl;

map {
    my @sep = split(/ /, $_, 2);
    push(@cmd_path, $sep[0] // "");
    push(@cmd_argl, $sep[1] // "");
} @cmds_start;

my $cmd_exec = $cmd_path[0] // "";
my $cmd_args = $cmd_argl[0] // "";
my $cfg_line = (defined $opt{config} && length $opt{config}) ? "config=\"$opt{config}\"\n" : "";
my $pid_line = length($pidfile) ? "pidfile=\"$pidfile\"\n" : "pidfile=\"/run/${svc_name}.pid\"\n";
my $cron_spec = @timestamps ? join(" ", @{$timestamps[0]}) : "";

# Determine sleep interval (seconds) for daemonized OpenRC timer mode
my $sleep_sec = 86400; # default once-a-day (24h)
if (defined $opt{interval} && $opt{interval} > 0) {
    $sleep_sec = $opt{interval};
}
elsif (length $on_boot_sec) {
    my $boot_s = parse_timespan_seconds($on_boot_sec);
    $sleep_sec = $boot_s if $boot_s > 0;
}
elsif ($on_calendar =~ /hourly|\*:.*:00/i) {
    $sleep_sec = 3600;
}
elsif ($on_calendar =~ /minutely/i) {
    $sleep_sec = 60;
}
elsif ($on_calendar =~ /weekly/i) {
    $sleep_sec = 604800;
}

if ($opt{cron}) {
    my $cron_out = "${service}.cron";
    open my $cfh, '>', $cron_out or die "Cannot create $cron_out: $!\n";
    my $sched = length($cron_spec) ? $cron_spec : (length($on_boot_sec) ? '@reboot' : '@daily');
    print $cfh "# Generated by cronify2.pl for ${svc_name}\n";
    print $cfh "# Config: $opt{config}\n" if defined $opt{config} && length $opt{config};
    print $cfh "${sched} root ${cmd_exec}" . (length($cmd_args) ? " ${cmd_args}" : "") . "\n";
    close $cfh;
    print "Wrote cron entry to $cron_out\n";
}

open(FH, '>', "$service") || die("Cannot create $service: $!\n");

if ($opt{"timer-daemon"}) {
    my $boot_delay = parse_timespan_seconds($on_boot_sec);
    my $init_sleep = ($boot_delay > 0 && $on_calendar eq "") ? "sleep ${boot_delay}" : ":";

    print FH <<"EOF";
#!/sbin/openrc-run
# OpenRC daemonized timer script generated from: @{files_to_parse}

command="/bin/sh"
command_background="yes"
${cfg_line}${pid_line}
name="${svc_name}"
description="${desc}"

start_pre() {
    ${init_sleep}
}

start() {
    ebegin "Starting ${svc_name} timer daemon"
    start-stop-daemon --start --background --make-pidfile \\
        --pidfile "\${pidfile}" \\
        --exec /bin/sh -- -c '
            while true; do
                "${cmd_exec}" ${cmd_args}
                sleep ${sleep_sec}
            done
        '
    eend \$?
}

stop() {
    ebegin "Stopping ${svc_name} timer daemon"
    start-stop-daemon --stop --pidfile "\${pidfile}"
    eend \$?
}
EOF
}
else {
    my $bg_line = $opt{daemonize} ? "command_background=\"yes\"\n" : "";

    print FH <<"EOF";
#!/sbin/openrc-run
# Merged from: @{files_to_parse}
# OnCalendar: ${on_calendar} | Cron: ${cron_spec}

command="${cmd_exec}"
command_args="${cmd_args}"
${cfg_line}${bg_line}${pid_line}
name="${svc_name}"
description="${desc}"
EOF
}

close FH;

__END__

=head1 NAME

cronify2.pl - Convert systemd units/timers to OpenRC init-files or cron entries

=head1 SYNOPSIS

    cronify2.pl [options] file

=head2 Options

=over 12

=item -C <file>, --config=<file>

Specify a configuration file (e.g. YAML, INI, TOML)

=item -D, --daemonize

Run the service in the background (sets command_background="yes")

=item -T, --timer-daemon

Emit a standalone OpenRC daemonized timer loop (for boot or periodic runs without crond)

=item --cron

Also write a <name>.cron schedule file for virtual/cron providers

=item -I <seconds>, --interval=<seconds>

Override sleep interval in seconds for --timer-daemon (default: 86400 for daily)

=item --ensure-cron

Warn if no standard cron binary is present on the system

=item -h, --help

Print this message

=item -n <name>, --name=<name>

Set the name of the unit created

=back

=cut
