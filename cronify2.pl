#!/usr/bin/perl
# (c) goose121, 2017
## (c) Necrose99 2025,26
### this combines some of initify and chronify 
### openrc background aka daemonize 
### clean portable openrc timers 
## systemd time in  portable run this job every 24 hours etc... 
### ie chronie ntp sync ... 
# Released under the MIT license

use warnings;
#use strict;
use v5.10.1;
use feature "switch";
use Getopt::Long;
use Pod::Usage;

my $type = "simple";
my @cmds_start = ();
my @cmds_stop = ();
my $pidfile = "";
my $desc = "";
my $on_calendar = "";
my @timestamps = ();

# parse CLI args
my %opt;
GetOptions(\%opt,
           "name=s",
           "config|C=s",
           "daemonize|D",
           "help|?") || pod2usage(2);
pod2usage() if ($opt{help});

# sanity checks
my $USAGE = "Usage: cronify2.pl [options] some-systemd.{service,timer}";
unless (@ARGV > 0 && $ARGV[0] =~ /(.*\/)?([^\/.]*)\.(service|timer)/) {
    print "no *.service or *.timer file specified - quitting\n$USAGE\n";
    exit;
}
unless (-e "$ARGV[0]") {
    print "can not find unit file: '$ARGV[0]' - quitting\n$USAGE\n";
    exit;
}

# get source file and target service name
(my $service = $ARGV[0]) =~ s/\.(service|timer)$//;
(my $svc_name = $ARGV[0]) =~ s|(.*/)?([^/.]*)\.(service|timer)$|$2|;
$svc_name = $opt{name} if (defined $opt{name} && length $opt{name});

# parse unit file
while (<>) {
    s/\s+$//;
    if (m/^Type\s*=\s*(.*)/) {
        $type = $1;
    }
    if (m/^ExecStart\s*=\s*(.*)/) {
        if (length $1) {
            push(@cmds_start, $1);
        }
        else {
            @cmds_start = ();
        }
    }
    if (m/^ExecStop\s*=\s*(.*)/) {
        if (length $1) {
            push(@cmds_stop, $1);
        }
        else {
            @cmds_stop = ();
        }
    }
    if (m/^PIDFile\s*=\s*(.*)/) {
        if (length $1) {
            $pidfile = $1;
        }
    }
    if (m/^Description\s*=\s*(.*)/) {
        $desc = $1;
    }
    if (m/^OnCalendar\s*=\s*(.*)/) {
        $on_calendar = $1;
        my @timestamp = ("*", "*", "*", "*", "*");

        if ($1 =~ /^(hourly|daily|monthly|yearly)$/) {
            @timestamp = ('@' . $1);
        }
        elsif ($1 =~ /minutely/) {
            @timestamp = ("*", "*", "*", "*", "*");
        }
        elsif ($1 =~ /weekly/) {
            # Systemd does weekly on Mondays; force Mon for consistency
            @timestamp = ("0", "0", "*", "*", "mon");
        }
        elsif ($1 =~ /quarterly/) {
            @timestamp = ("0", "0", "1", "1,4,7,10", "*");
        }
        elsif ($1 =~ /semiannually|semianually/) {
            @timestamp = ("0", "0", "1", "1,7", "*");
        }
        else {
            my @sysd_date = split /\s+/, lc $1;
            my $dotw = "(?|(mon|fri|sun)(?:day)?|(tue)(?:sday)?|(wed)(?:nesday)?|(thu)(?:rsday)?|(sat)(?:urday)?)";
            my @ts_dotw = ("*");

            if (@sysd_date && $sysd_date[0] =~ /^${dotw}(?:\.\.${dotw})?(?:,${dotw}(?:\.\.${dotw})?)*$/i) {
                @ts_dotw = ();
                my $days = shift @sysd_date;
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
                $timestamp[4] = join ",", @ts_dotw;
            }

            if (@sysd_date && $sysd_date[0] =~ m/^([0-9]{4}|\*)-([0-9]{1,2}|\*)-([0-9]{1,2}|\*)$/) {
                shift @sysd_date;
                if ($1 ne "*") {
                    print STDERR "Warning: Ignoring non-'*' year field in timer\n";
                }
                $timestamp[2] = $3; # day of month
                $timestamp[3] = $2; # month
            }

            if (@sysd_date && $sysd_date[0] =~ m/^([0-9]{1,2}):([0-9]{1,2})(?::([0-9]{1,2}))?$/) {
                shift @sysd_date;
                my ($hr, $min, $sec) = ($1, $2, $3);
                if (defined $sec && int($sec) != 0) {
                    print STDERR "Warning: Ignoring non-zero seconds field in timer\n";
                }
                $timestamp[0] = $min;
                $timestamp[1] = $hr;
            }
        }

        push @timestamps, \@timestamp;
    }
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
my $bg_line  = $opt{daemonize} ? "command_background=\"yes\"\n" : "";
my $pid_line = length($pidfile) ? "pidfile=\"$pidfile\"\n" : "pidfile=\"/run/${svc_name}.pid\"\n";
my $cron_spec = @timestamps ? join(" ", @{$timestamps[0]}) : "";

open(FH, '>', "$service") || die("Cannot create $service: $!\n");

print FH <<"EOF";
#!/sbin/openrc-run
# Converted from systemd unit (OnCalendar: ${on_calendar}; cron schedule: ${cron_spec})

command="${cmd_exec}"
command_args="${cmd_args}"
${cfg_line}${bg_line}${pid_line}
name="${svc_name}"
description="${desc}"
EOF

close FH;

__END__

=head1 NAME

cronify2.pl - Convert systemd units/timers to OpenRC init-files

=head1 SYNOPSIS

    cronify2.pl [options] file

=head2 Options

=over 12

=item -C <file>, --config=<file>

Specify a configuration file (e.g. YAML, INI, TOML)

=item -D, --daemonize

Run the service in the background (sets command_background="yes")

=item -h, --help

Print this message

=item -n <name>, --name=<name>

Set the name of the unit created

=back

=cut
