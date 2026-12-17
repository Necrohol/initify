#!/usr/bin/perl
# (c) goose121, 2017
### (c) Necrose99 mods... 
# Released under the MIT license
### assumes noobs or crontab Daemon might not be running...
### ie check timer or adds a portable openrc-run 
### regardless of cron or not that mirrors systemd timer... 
### gives options on converting + portable cron.yaml I/O

use warnings;
use strict;
use v5.10.1;
use Getopt::Long;
use Pod::Usage;
use File::Basename;
use File::Spec;
use YAML::PP;
use Template;

my $type         = "simple";
my @cmds_start   = ();
my @cmds_stop    = ();
my $pidfile      = "";
my $desc         = "";
my $on_calendar  = "";
my $on_boot_sec  = "";
my @timestamps   = ();

# parse CLI args
my %opt;
GetOptions(\%opt,
           "name=s",
           "config|C=s",
           "daemonize|D",
           "timer-daemon|T",
           "cron",
           "yaml|Y",
           "interval|I=i",
           "ensure-cron",
           "help|?") || pod2usage(2);
pod2usage() if ($opt{help});

# sanity checks: now accepts .service, .timer, OR .yaml/.yml
my $USAGE = "Usage: cronify2.pl [options] <unit.{service,timer} | job.yaml>";
unless (@ARGV > 0 && $ARGV[0] =~ /^(.*\/)?([^\/.]+)\.(service|timer|ya?ml)$/) {
    print "no *.service, *.timer, or *.yaml file specified - quitting\n$USAGE\n";
    exit 1;
}

my $input_file = $ARGV[0];
unless (-e $input_file) {
    print "cannot find input file: '$input_file' - quitting\n$USAGE\n";
    exit 1;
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

my ($base, $dir, $ext) = fileparse($input_file, qr/\.(service|timer|ya?ml)$/);
my $svc_name = (defined $opt{name} && length $opt{name}) ? $opt{name} : $base;
my $service  = File::Spec->catfile($dir, $svc_name);
my $ypp      = YAML::PP->new(boolean => 'JSON::PP');

sub parse_timespan_seconds {
    my ($span) = @_;
    return 0 unless defined $span && length $span;
    $span = lc $span;
    $span =~ s/^\s+|\s+$//g;

    return $1          if $span =~ /^(\d+)s?(?:ec(?:ond)?s?)?$/;
    return $1 * 60     if $span =~ /^(\d+)m(?:in(?:ute)?s?)?$/;
    return $1 * 3600   if $span =~ /^(\d+)h(?:r|our)?s?$/;
    return $1 * 86400  if $span =~ /^(\d+)d(?:ay)?s?$/;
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
                    push @ts_dotw, (defined $d2 && length $d2 && $d1 ne $d2) ? "$d1-$d2" : $d1;
                }
            }
            $timestamp[4] = join ",", @ts_dotw if @ts_dotw;
        }

        if (@parts && $parts[0] =~ m/^([0-9]{4}|\*)-([0-9]{1,2}|\*)-([0-9]{1,2}|\*)$/) {
            shift @parts;
            print STDERR "Warning: Ignoring non-'*' year field in timer\n" if $1 ne "*";
            $timestamp[2] = $3;
            $timestamp[3] = $2;
        }

        if (@parts && $parts[0] =~ m/^(?:\*|[0-9]{1,2}):([0-9]{1,2})(?::([0-9]{1,2}))?$/) {
            shift @parts;
            my ($hr_raw, $min, $sec) = ($1, $2, $3);
            my $hr = ($hr_raw eq "*") ? "*" : $hr_raw;
            print STDERR "Warning: Ignoring non-zero seconds field in timer\n" if (defined $sec && int($sec) != 0);
            $timestamp[0] = $min;
            $timestamp[1] = $hr;
        }
    }
    return \@timestamp;
}

my @files_to_parse = ($input_file);
my $cron_spec      = "";
my $sleep_sec      = 86400;
my $cmd_exec       = "";
my $cmd_args       = "";
my $yaml_doc;

# --- INPUT BRANCH 1: Portable cron.yaml ---
if ($ext =~ /^\.ya?ml$/) {
    $yaml_doc = $ypp->load_file($input_file);
    my $job   = $yaml_doc->{jobs}[0] or die "No jobs defined in $input_file\n";

    $svc_name    = $opt{name} || $job->{name} || $base;
    $service     = File::Spec->catfile($dir, $svc_name);
    $desc        = $job->{description} // "";
    $cron_spec   = $job->{schedule}    // '@daily';
    $sleep_sec   = $opt{interval} || $job->{interval_seconds} || 86400;
    $pidfile     = $job->{pidfile}     // "/run/${svc_name}.pid";
    $on_calendar = $job->{systemd_on_calendar} // "";

    my ($exec, $args) = split(/ /, $job->{command} // "", 2);
    $cmd_exec = $exec // "";
    $cmd_args = $args // "";
}
# --- INPUT BRANCH 2: Systemd .service / .timer ---
else {
    if ($ext eq ".timer") {
        my $paired_svc = File::Spec->catfile($dir, "$base.service");
        push @files_to_parse, $paired_svc if -e $paired_svc;
    }
    elsif ($ext eq ".service") {
        my $paired_tmr = File::Spec->catfile($dir, "$base.timer");
        push @files_to_parse, $paired_tmr if -e $paired_tmr;
    }

    foreach my $file (@files_to_parse) {
        open my $in, '<', $file or die "Cannot open $file: $!\n";
        while (my $line = <$in>) {
            $line =~ s/\s+$//;
            next if $line eq "" || $line =~ /^\s*[#;]/;

            if    ($line =~ m/^Type\s*=\s*(.*)/)        { $type = $1; }
            elsif ($line =~ m/^ExecStart\s*=\s*(.*)/)   { length $1 ? push(@cmds_start, $1) : (@cmds_start = ()); }
            elsif ($line =~ m/^ExecStop\s*=\s*(.*)/)    { length $1 ? push(@cmds_stop, $1)  : (@cmds_stop = ()); }
            elsif ($line =~ m/^PIDFile\s*=\s*(.*)/)     { $pidfile = $1 if length $1; }
            elsif ($line =~ m/^Description\s*=\s*(.*)/) { $desc = $1 if $desc eq ""; }
            elsif ($line =~ m/^OnCalendar\s*=\s*(.*)/)  { $on_calendar = $1; push @timestamps, parse_on_calendar($1); }
            elsif ($line =~ m/^OnBootSec\s*=\s*(.*)/)   { $on_boot_sec = $1; }
        }
        close $in;
    }

    my ($exec, $args) = split(/ /, $cmds_start[0] // "", 2);
    $cmd_exec  = $exec // "";
    $cmd_args  = $args // "";
    $pidfile   = "/run/${svc_name}.pid" unless length $pidfile;
    $cron_spec = @timestamps ? join(" ", @{$timestamps[0]}) : (length($on_boot_sec) ? '@reboot' : '@daily');

    if (defined $opt{interval} && $opt{interval} > 0) {
        $sleep_sec = $opt{interval};
    }
    elsif (length $on_boot_sec) {
        my $boot_s = parse_timespan_seconds($on_boot_sec);
        $sleep_sec = $boot_s if $boot_s > 0;
    }
    elsif ($on_calendar =~ /hourly|\*:.*:00/i) { $sleep_sec = 3600; }
    elsif ($on_calendar =~ /minutely/i)          { $sleep_sec = 60; }
    elsif ($on_calendar =~ /weekly/i)            { $sleep_sec = 604800; }

    # Build canonical YAML structure
    my $full_cmd = length($cmd_args) ? "$cmd_exec $cmd_args" : $cmd_exec;
    $yaml_doc = {
        version  => 1,
        defaults => {
            timezone => 'UTC',
            shell    => '/bin/sh',
        },
        jobs => [
            {
                name                => $svc_name,
                description         => $desc,
                schedule            => $cron_spec,
                interval_seconds    => int($sleep_sec),
                command             => $full_cmd,
                user                => 'root',
                pidfile             => $pidfile,
                concurrency         => 'Forbid',
                ($on_calendar ? (systemd_on_calendar => $on_calendar) : ()),
                ($on_boot_sec ? (on_boot_sec         => $on_boot_sec) : ()),
            }
        ],
    };
}

# --- OUTPUT 1: Portable cron.yaml (--yaml / -Y) ---
if ($opt{yaml}) {
    my $yaml_out = "${service}.cron.yaml";
    $ypp->dump_file($yaml_out, $yaml_doc);
    print "Wrote portable cron YAML to $yaml_out\n";
}

# --- OUTPUT 2: Traditional Vixie/Cronie .cron file (--cron) ---
if ($opt{cron}) {
    my $cron_out = "${service}.cron";
    open my $cfh, '>', $cron_out or die "Cannot create $cron_out: $!\n";
    print $cfh "# Generated by cronify2.pl for ${svc_name}\n";
    print $cfh "# Config: $opt{config}\n" if defined $opt{config} && length $opt{config};
    print $cfh "${cron_spec} root ${cmd_exec}" . (length($cmd_args) ? " ${cmd_args}" : "") . "\n";
    close $cfh;
    print "Wrote cron entry to $cron_out\n";
}

# --- OUTPUT 3: OpenRC init script (rendered via Jinja2-style Template Toolkit) ---
my $tt = Template->new({
    START_TAG => quotemeta('{%'),
    END_TAG   => quotemeta('%}'),
    TRIM      => 1,
}) or die "$Template::ERROR\n";

my $boot_delay = parse_timespan_seconds($on_boot_sec);
my $vars = {
    svc_name       => $svc_name,
    desc           => $desc,
    cmd_exec       => $cmd_exec,
    cmd_args       => $cmd_args,
    pidfile        => $pidfile,
    config         => $opt{config} // "",
    daemonize      => $opt{daemonize} ? 1 : 0,
    timer_daemon   => $opt{"timer-daemon"} ? 1 : 0,
    sleep_sec      => $sleep_sec,
    init_sleep     => ($boot_delay > 0 && $on_calendar eq "") ? "sleep ${boot_delay}" : ":",
    on_calendar    => $on_calendar,
    cron_spec      => $cron_spec,
files_parsed   => join(" ", @files_to_parse),
};
my $template_str = do { local $/;  };
open my $ofh, '>', $service or die "Cannot create $service: $!\n";
$tt->process($template_str, $vars, $ofh) or die $tt->error(), "\n";
close $ofh;
print "Wrote OpenRC script to $service\n";
DATA
#!/sbin/openrc-run

Generated by cronify2.pl from: {% files_parsed %}


OnCalendar: {% on_calendar %} | Cron: {% cron_spec %}

{% IF timer_daemon %}
command="/bin/sh"
command_background="yes"
{% ELSE %}
command="{% cmd_exec %}"
command_args="{% cmd_args %}"
{% IF daemonize %}command_background="yes"{% END %}
{% END %}
{% IF config %}config="{% config %}"{% END %}
pidfile="{% pidfile %}"
name="{% svc_name %}"
description="{% desc %}"
{% IF timer_daemon %}
start_pre() {
{% init_sleep %}
}
start() {
ebegin "Starting {% svc_name %} timer daemon"
start-stop-daemon --start --background --make-pidfile 
--pidfile "${pidfile}" 
--exec /bin/sh -- -c '
while true; do
"{% cmd_exec %}" {% cmd_args %}
sleep {% sleep_sec %}
done
'
eend $?
}
stop() {
ebegin "Stopping {% svc_name %} timer daemon"
start-stop-daemon --stop --pidfile "${pidfile}"
eend $?
}
{% END %}
