#!/usr/bin/perl
# (c) Necrohol & goose121, 2026
# Transpiler: Podman Quadlet (.container) -> Gentoo OpenRC Runner

use strict;
use warnings;
use Getopt::Long;
use Pod::Usage;
use File::Basename;
use File::Spec;

my %opt = (
    runtime    => "podman", # podman or docker (works with podman-docker symlink)
    privileged => 0,
);

GetOptions(
    \%opt,
    "name|n=s",
    "config|C=s",
    "daemonize|D",
    "runtime|r=s",
    "privileged|P",
    "need=s@",
    "use=s@",
    "emit-yaml=s",
    "help|?",
) || pod2usage(2);
pod2usage() if $opt{help};

my $USAGE = "Usage: $0 [options] some-app.container\n";
my $input = $ARGV[0] or die $USAGE;
die "Cannot find container file '$input': $!\n$USAGE" unless -e $input;

my ($base, $dir) = fileparse($input, qr/\.container$/);
my $svc_name = (defined $opt{name} && length $opt{name}) ? $opt{name} : $base;
my $out_script = File::Spec->catfile($dir, $svc_name);

my $desc = "";
my $image = "";
my @volumes = ();
my @ports = ();
my @caps_add = ();
my $seccomp = "";
my $sec_label_disable = 0;
my $unmask_all = 0;
my $restart_policy = "";
my $pidfile = "";
my @after = ();
my @requires = ();
my @cgroup_rules = ();
my $is_rootless = 0;

open my $fh, '<', $input or die "Could not open $input: $!\n";
while (my $line = <$fh>) {
    chomp;
    $line =~ s/\s*#.*$//;
    $line =~ s/^\s+|\s+$//g;
    next unless length $line;

    if ($line =~ /^Description\s*=\s*(.+)/i) {
        $desc = $1 if $desc eq "";
    }
    elsif ($line =~ /^Image\s*=\s*(.+)/i) {
        $image = $1;
    }
    elsif ($line =~ /^Volume\s*=\s*(.+)/i) {
        push @volumes, $1;
    }
    elsif ($line =~ /^PublishPort\s*=\s*(.+)/i) {
        push @ports, $1;
    }
    elsif ($line =~ /^AddCapability\s*=\s*(.+)/i) {
        push @caps_add, split(/\s+/, $1);
    }
    elsif ($line =~ /^SeccompProfile\s*=\s*(.+)/i) {
        $seccomp = $1;
    }
    elsif ($line =~ /^SecurityLabelDisable\s*=\s*(true|yes|1)/i) {
        $sec_label_disable = 1;
    }
    elsif ($line =~ /^Unmask\s*=\s*all/i) {
        $unmask_all = 1;
    }
    elsif ($line =~ /^Restart\s*=\s*(.+)/i) {
        $restart_policy = lc($1);
    }
    elsif ($line =~ /^PIDFile\s*=\s*(.+)/i) {
        $pidfile = $1;
    }
    elsif ($line =~ /^After\s*=\s*(.+)/i) {
        push @after, split(/\s+/, $1);
    }
    elsif ($line =~ /^(?:Requires|BindsTo)\s*=\s*(.+)/i) {
        push @requires, split(/\s+/, $1);
    }
    elsif ($line =~ /^(?:User|Group)\s*=\s*([^\s#]+)/i) {
        $is_rootless = 1 if lc($1) ne "root";
    }
    elsif ($line =~ /^CPUQuota\s*=\s*(\d+)%/i) {
        my $quota = $1 * 1000;
        push @cgroup_rules, "cpu.max $quota 100000";
    }
    elsif ($line =~ /^MemoryHigh\s*=\s*(.+)/i) {
        push @cgroup_rules, "memory.high $1";
    }
    elsif ($line =~ /^(?:MemoryMax|MemoryLimit)\s*=\s*(.+)/i) {
        push @cgroup_rules, "memory.max $1";
    }
}
close $fh;

die "No Image= found in $input\n" unless length $image;

# Optional YAML/stack reference export
if (defined $opt{"emit-yaml"} && length $opt{"emit-yaml"}) {
    my $yaml_path = $opt{"emit-yaml"};
    open my $yfh, '>', $yaml_path or die "Cannot write $yaml_path: $!\n";
    print $yfh "services:\n";
    print $yfh "  ${svc_name}:\n";
    print $yfh "    image: ${image}\n";
    print $yfh "    container_name: ${svc_name}\n";
    if ($restart_policy eq "always" || $restart_policy eq "unless-stopped") {
        print $yfh "    restart: ${restart_policy}\n";
    }
    if (@ports) {
        print $yfh "    ports:\n";
        print $yfh "      - \"$_\"\n" for @ports;
    }
    if (@volumes) {
        print $yfh "    volumes:\n";
        print $yfh "      - $_\n" for @volumes;
    }
    if (@caps_add) {
        print $yfh "    cap_add:\n";
        print $yfh "      - $_\n" for @caps_add;
    }
    close $yfh;
}

# Build runtime command & arguments
my $runtime_bin = ($opt{runtime} eq "docker") ? "/usr/bin/docker" : "/usr/bin/podman";
my @args = ("run", "--rm", "--name", $svc_name);

if ($opt{privileged}) {
    push @args, "--privileged";
}
elsif ($is_rootless) {
    push @args, "--userns=keep-id";
}

push @args, "--security-opt", "label=disable" if $sec_label_disable;
push @args, "--security-opt", "seccomp=$seccomp" if length $seccomp;
push @args, "--security-opt", "apparmor=unconfined" if $unmask_all;

for my $p (@ports) {
    push @args, "-p", $p;
}
for my $v (@volumes) {
    push @args, "-v", $v;
}
for my $cap (@caps_add) {
    push @args, "--cap-add", $cap;
}

push @args, $image;

my $cmd_args = join(" ", map { /[\s"]/ ? "\"$_\"" : $_ } @args);
my $pid_path = length($pidfile) ? $pidfile : "/run/${svc_name}.pid";
my $cfg_line = (defined $opt{config} && length $opt{config}) ? "config=\"$opt{config}\"\n" : "";

my $use_supervisor = ($restart_policy =~ /^(always|on-failure|unless-stopped)$/ || $opt{daemonize}) ? 1 : 0;
my $supervisor_line = $use_supervisor ? "supervisor=\"supervise-daemon\"\nrespawn_delay=\"5\"\nrespawn_max=\"0\"\n" : "";

my $cgroup_block = "";
if (@cgroup_rules) {
    $cgroup_block .= "# Resource Limits (Gentoo CGroup v2)\n";
    $cgroup_block .= "rc_cgroup_settings=\"\n";
    $cgroup_block .= "    $_\n" for @cgroup_rules;
    $cgroup_block .= "\"\n";
    $cgroup_block .= "rc_cgroup_cleanup=\"yes\"\n\n";
}

my @need_list = map { s/\.(service|socket)$//r } @requires;
if ($opt{need}) {
    for my $item (@{$opt{need}}) {
        push @need_list, split(/[\s,]+/, $item);
    }
}
# Deduplicate while preserving order
my %seen_need;
@need_list = grep { length($_) && !$seen_need{$_}++ } @need_list;

my @use_list;
if ($opt{use}) {
    for my $item (@{$opt{use}}) {
        push @use_list, split(/[\s,]+/, $item);
    }
}
my @after_list = map { s/\.(service|socket)$//r } @after;
if ($opt{runtime} eq "podman" && !grep { $_ eq "podman" } (@after_list, @need_list)) {
    push @after_list, "podman";
}
my %seen_use;
@use_list = grep { length($_) && !$seen_need{$_} && !$seen_use{$_}++ } @use_list;
my %seen_after;
@after_list = grep { length($_) && !$seen_need{$_} && !$seen_use{$_} && !$seen_after{$_}++ } @after_list;

my $depend_block = "";
if (@need_list || @use_list || @after_list) {
    $depend_block = "\ndepend() {\n";
    $depend_block .= "    need " . join(" ", @need_list) . "\n" if @need_list;
    $depend_block .= "    use " . join(" ", @use_list) . "\n" if @use_list;
    $depend_block .= "    after " . join(" ", @after_list) . "\n" if @after_list;
    $depend_block .= "}\n";
}

open my $out, '>', $out_script or die "Cannot create $out_script: $!\n";
print $out <<"EOF";
#!/sbin/openrc-run
# Converted from Podman Quadlet: $input
# Runtime: $opt{runtime} (supports podman or docker / podman-docker symlink)

command="$runtime_bin"
command_args="$cmd_args"
pidfile="$pid_path"
${cfg_line}${supervisor_line}name="$svc_name"
description="$desc"
${cgroup_block}${depend_block}
stop_post() {
    $runtime_bin rm -f "$svc_name" >/dev/null 2>&1 || true
}
EOF
close $out;
chmod 0755, $out_script;

print "Generated OpenRC init script: $out_script\n";

__END__

=head1 NAME

quadletify.pl - Convert Podman Quadlet .container units to Gentoo OpenRC init scripts

=head1 SYNOPSIS

    quadletify.pl [options] service.container

=head2 Options

=over 12

=item -n, --name=<name>

Set OpenRC service and container name

=item -C, --config=<file>

Reference a config or environment file path

=item -D, --daemonize

Enable OpenRC supervise-daemon background supervision and respawn

=item -r, --runtime=<podman|docker>

Select container CLI binary (default: podman)

=item -P, --privileged

Pass --privileged to container runtime

=item --need=<services>

Hard OpenRC dependencies (comma- or space-separated, repeatable)

=item --use=<services>

Soft/optional OpenRC dependencies (comma- or space-separated, repeatable)

=item --emit-yaml=<file>

Also write a Compose-style YAML reference file

=item -h, --help

Print this help message

=back

=cut
