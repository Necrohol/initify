#!/usr/bin/perl
# socketify.pl
# (c) goose121, 2017
### (c) Necrose99 2026
### uses some of goose121's intify code
# Released under the MIT license

use warnings;
#use strict;
use v5.10.1;
use Getopt::Long;
use Pod::Usage;
use File::Basename;
use File::Spec;

my $type = "simple";
my @cmds_start = ();
my @cmds_stop = ();
my $pidfile = "";
my $desc = "";

my $listen_stream = "";
my $listen_datagram = "";
my $socket_user = "root";
my $socket_group = "root";
my $socket_mode = "0660";
my $remove_on_stop = "no";
my $accept_mode = "no";
my $dynamic_user = "no";
my @requires = ();
my @binds_to = ();
my @after = ();
my @warnings = ();

# parse CLI args
my %opt;
GetOptions(\%opt,
           "name=s",
           "config|C=s",
           "emit-config=s", # yaml or toml
           "daemonize|D",
           "socket-proxy",
           "help|?") || pod2usage(2);
pod2usage() if ($opt{help});

# sanity checks
my $USAGE = "Usage: socketify.pl [options] some-systemd.{socket,service}";
unless (@ARGV > 0 && $ARGV[0] =~ /^(.*\/)?([^\/.]+)\.(socket|service)$/) {
    print "no *.socket or *.service file specified - quitting\n$USAGE\n";
    exit;
}

my $input_file = $ARGV[0];
unless (-e "$input_file") {
    print "can not find unit file: '$input_file' - quitting\n$USAGE\n";
    exit;
}

my ($base, $dir, $ext) = fileparse($input_file, qr/\.(socket|service)$/);
my @files_to_parse = ($input_file);

if ($ext eq ".socket") {
    my $paired_svc = File::Spec->catfile($dir, "$base.service");
    push @files_to_parse, $paired_svc if -e $paired_svc;
}
elsif ($ext eq ".service") {
    my $paired_sock = File::Spec->catfile($dir, "$base.socket");
    push @files_to_parse, $paired_sock if -e $paired_sock;
}

my $svc_name = $base;
$svc_name = $opt{name} if (defined $opt{name} && length $opt{name});
my $out_script = File::Spec->catfile($dir, $svc_name);

# parse unit files
foreach my $file (@files_to_parse) {
    open my $in, '<', $file or die "Cannot open $file: $!\n";
    while (my $line = <$in>) {
        $line =~ s/\s+$//;
        next if $line eq "" || $line =~ /^\s*[#;]/;

        if ($line =~ m/^Description\s*=\s*(.*)/) {
            $desc = $1 if $desc eq "";
        }
        elsif ($line =~ m/^Type\s*=\s*(.*)/) {
            $type = $1;
        }
        elsif ($line =~ m/^ExecStart\s*=\s*(.*)/) {
            if (length $1) {
                push @cmds_start, $1;
            }
            else {
                @cmds_start = ();
            }
        }
        elsif ($line =~ m/^ExecStop\s*=\s*(.*)/) {
            if (length $1) {
                push @cmds_stop, $1;
            }
            else {
                @cmds_stop = ();
            }
        }
        elsif ($line =~ m/^PIDFile\s*=\s*(.*)/) {
            $pidfile = $1 if length $1;
        }
        elsif ($line =~ m/^ListenStream\s*=\s*(.*)/) {
            $listen_stream = $1;
        }
        elsif ($line =~ m/^ListenDatagram\s*=\s*(.*)/) {
            $listen_datagram = $1;
        }
        elsif ($line =~ m/^SocketUser\s*=\s*(.*)/) {
            $socket_user = $1;
        }
        elsif ($line =~ m/^SocketGroup\s*=\s*(.*)/) {
            $socket_group = $1;
        }
        elsif ($line =~ m/^SocketMode\s*=\s*(.*)/) {
            $socket_mode = $1;
        }
        elsif ($line =~ m/^RemoveOnStop\s*=\s*(.*)/) {
            $remove_on_stop = lc($1);
        }
        elsif ($line =~ m/^Accept\s*=\s*(.*)/) {
            $accept_mode = lc($1);
        }
        elsif ($line =~ m/^DynamicUser\s*=\s*(.*)/) {
            $dynamic_user = lc($1);
        }
        elsif ($line =~ m/^BindsTo\s*=\s*(.*)/) {
            push @binds_to, split(/\s+/, $1);
        }
        elsif ($line =~ m/^Requires\s*=\s*(.*)/) {
            push @requires, split(/\s+/, $1);
        }
        elsif ($line =~ m/^After\s*=\s*(.*)/) {
            push @after, split(/\s+/, $1);
        }
    }
    close $in;
}

push @warnings, "DynamicUser=$dynamic_user is not automatic in OpenRC; create a static user/group if needed"
    if $dynamic_user eq "yes" || $dynamic_user eq "true";
push @warnings, "BindsTo (@binds_to) is approximated with OpenRC 'need' (not strict systemd unit coupling)"
    if @binds_to;
push @warnings, "Accept=$accept_mode / systemd fd socket activation is not native to OpenRC"
    if $accept_mode eq "yes" || $accept_mode eq "true";

my $sock_path = $listen_stream || $listen_datagram;
my ($sock_dir) = length($sock_path) ? (fileparse($sock_path))[1] : ("");
$sock_dir =~ s/\/$// if length($sock_dir) > 1;

# Optional YAML/TOML config file generation
if (defined $opt{"emit-config"} && length $opt{"emit-config"}) {
    my $fmt = lc $opt{"emit-config"};
    my $cfg_path = (defined $opt{config} && length $opt{config})
        ? $opt{config}
        : File::Spec->catfile($dir, "${svc_name}.${fmt}");

    open my $cfh, '>', $cfg_path or die "Cannot create $cfg_path: $!\n";
    if ($fmt eq "yaml") {
        print $cfh <<"YAML";
service_name: "${svc_name}"
description: "${desc}"
socket:
  path: "${sock_path}"
  user: "${socket_user}"
  group: "${socket_group}"
  mode: "${socket_mode}"
  remove_on_stop: ${\($remove_on_stop eq "yes" ? "true" : "false")}
YAML
    }
    elsif ($fmt eq "toml") {
        print $cfh <<"TOML";
service_name = "${svc_name}"
description = "${desc}"

[socket]
path = "${sock_path}"
user = "${socket_user}"
group = "${socket_group}"
mode = "${socket_mode}"
remove_on_stop = ${\($remove_on_stop eq "yes" ? "true" : "false")}
TOML
    }
    else {
        die "Unsupported --emit-config format '$fmt' (use yaml or toml)\n";
    }
    close $cfh;
    print "Wrote ${fmt} socket config to $cfg_path\n";
}

my @cmd_path;
my @cmd_argl;
map {
    my @sep = split(/ /, $_, 2);
    push @cmd_path, $sep[0] // "";
    push @cmd_argl, $sep[1] // "";
} @cmds_start;

my $cmd_exec = $cmd_path[0] // "";
my $cmd_args = $cmd_argl[0] // "";
my $cfg_line = (defined $opt{config} && length $opt{config}) ? "config=\"$opt{config}\"\n" : "";
my $bg_line  = $opt{daemonize} ? "command_background=\"yes\"\n" : "";
my $pid_line = length($pidfile) ? "pidfile=\"$pidfile\"\n" : "pidfile=\"/run/${svc_name}.pid\"\n";

my $prep_block = "";
if (length $sock_path) {
    $prep_block .= "    checkpath -d -m 0755 -o ${socket_user}:${socket_group} \"${sock_dir}\"\n" if length $sock_dir;
    $prep_block .= "    if [ -e \"${sock_path}\" ]; then\n";
    $prep_block .= "        chown ${socket_user}:${socket_group} \"${sock_path}\" 2>/dev/null || true\n";
    $prep_block .= "        chmod ${socket_mode} \"${sock_path}\" 2>/dev/null || true\n";
    $prep_block .= "    fi\n";
}

my $stop_cleanup = "";
if ($remove_on_stop eq "yes" && length $sock_path) {
    $stop_cleanup = <<"STOP_CLEANUP";

stop_post() {
    if [ -S "${sock_path}" ] || [ -e "${sock_path}" ]; then
        rm -f "${sock_path}"
    fi
}
STOP_CLEANUP
}

my @all_needs = (@requires, @binds_to);
my $need_deps = join(" ", map { s/\.service$//r } @all_needs);
my $after_deps = join(" ", map { s/\.service$//r } @after);
my $depend_block = "";
if (length($need_deps) || length($after_deps)) {
    $depend_block = "\ndepend() {\n";
    $depend_block .= "    need ${need_deps}\n" if length $need_deps;
    $depend_block .= "    after ${after_deps}\n" if length $after_deps;
    $depend_block .= "}\n";
}

my $warn_comments = join("", map { "# WARNING: $_\n" } @warnings);
for my $w (@warnings) {
    print STDERR "Warning ($svc_name): $w\n";
}

open my $fh, '>', $out_script or die "Cannot create $out_script: $!\n";
if ($opt{"socket-proxy"} && length($listen_stream) && length($cmd_exec)) {
    print $fh <<"EOF";
#!/sbin/openrc-run
# Converted from systemd socket/unit: @{files_to_parse}
${warn_comments}command="/usr/bin/socat"
command_args="UNIX-LISTEN:${listen_stream},fork,user=${socket_user},group=${socket_group},mode=${socket_mode} EXEC:\\\"${cmd_exec} ${cmd_args}\\\""
command_background="yes"
${cfg_line}${pid_line}
name="${svc_name}"
description="${desc}"
${depend_block}
start_pre() {
${prep_block}}
${stop_cleanup}
EOF
}
else {
    print $fh <<"EOF";
#!/sbin/openrc-run
# Converted from systemd socket/unit: @{files_to_parse}
${warn_comments}command="${cmd_exec}"
command_args="${cmd_args}"
${cfg_line}${bg_line}${pid_line}
name="${svc_name}"
description="${desc}"
${depend_block}
start_pre() {
${prep_block}}

start_post() {
${prep_block}}
${stop_cleanup}
EOF
}
close $fh;

__END__

=head1 NAME

socketify.pl - Convert systemd .socket units (and optional paired .service) to OpenRC init scripts

=head1 SYNOPSIS

    socketify.pl [options] some-systemd.{socket,service}

=head2 Options

=over 12

=item -C <file>, --config=<file>

Specify a configuration file path (YAML, INI, TOML, etc.)

=item --emit-config=<yaml|toml>

Write a structured YAML or TOML socket definition file

=item -D, --daemonize

Run the service in the background (sets command_background="yes")

=item --socket-proxy

Wrap ListenStream with socat for daemons expecting per-connection stdio/socket forwarding

=item -h, --help

Print this message

=item -n <name>, --name=<name>

Set the name of the OpenRC service created

=back

=cut
