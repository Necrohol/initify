#!/usr/bin/perl
# (c) Necrohol & goose121, 2026
### uses items of goose121 ie intify.. 
# Transpiler: Podman Quadlet (.container) -> Gentoo OpenRC Runner
### systemd Quadlet thier useful on systemd 
### easy etc in .container file 
### and run like systemd units... quite convenient 
### until you you want them on openrc boxes... 
### this uses initfy and bit boilerplating... an openrc-run 
### file with nearly the same but a few cavets 
# A:  you still may need the docker-compse.yml
## B Dockerfile 
### C registry url ie dockerhub, quay.io etc... 
### D you openrc-run file *** IMPORTANTLY
### needs docker running,  podman-docker podman [symlinks] on Gentoo 
### firecracker,  helmD , kubctl k3d err something running.. 
### docker/ocio  compatible runner 
### you quadlet 2 openrc-run script/s depends on..
### E this is a best Effort to automate the conversation process 
### you can Write ✍️ by hand  ✋️ openrc-run scripts 
## but for newer users this can be a pain... 
### and openrc dose not have nspawn 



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
    "override=s",   # .yml/.yaml, Dockerfile, or http(s) URL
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
my $input = $ARGV[0] or die$USAGE;
die "Cannot find container file '$input':$!\n$USAGE" unless -e $input;

my ($base,$dir) = fileparse($input, qr/\.container$/);
my $svc_name = (defined $opt{name} && length$opt{name}) ? $opt{name} :$base;
my $out_script = File::Spec->catfile($dir,$svc_name);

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

open my $fh, '<',$input or die "Could not open $input:$!\n";
while (my $line = <$fh>) {
    chomp;
    $line =~ s/\s*#.*$//;
    $line =~ s/^\s+\vert{}\s+$//g;
    next unless length $line;

    if ($line =~ /^Description\s*=\s*(.+)/i) {$desc = $1 if$desc eq "";
    }
    elsif ($line =~ /^Image\s*=\s*(.+)/i) {$image = $1;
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
    elsif ($line =~ /^SeccompProfile\s*=\s*(.+)/i) {$seccomp = $1;
    }
    elsif ($line =~ /^SecurityLabelDisable\s*=\s*(true\vert{}yes\vert{}1)/i) {$sec_label_disable = 1;
    }
    elsif ($line =~ /^Unmask\s*=\s*all/i) {$unmask_all = 1;
    }
    elsif ($line =~ /^Restart\s*=\s*(.+)/i) {$restart_policy = lc($1);
    }
    elsif ($line =~ /^PIDFile\s*=\s*(.+)/i) {$pidfile = $1;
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

my $runtime_bin = ($opt{runtime} eq "docker") ? "/usr/bin/docker" : "/usr/bin/podman";
my $override_url = "";
my $build_pre_block = "";

# Handle --override (YAML/Compose file, Dockerfile, or URL)
if (defined $opt{override} && length$opt{override}) {
    my $ov =$opt{override};

    if ($ov =~ /^https?:\/\//i) {
        $override_url =$ov;
        # Extract Docker Hub repository path if applicable
        if ($ov =~ m{hub\.docker\.com/(?:r|hardened-images/catalog)/([^/?#]+(?:/[^/?#]+)?)(?::([^/?#]+))?}i) {
            my ($repo,$tag) = ($1, $2);
            $tag //= ($ov =~ m{/r/}) ? "latest" : "";
            $image = length($tag) ? "${repo}:${tag}" : $repo;
        }
    }
    elsif ($ov =~ /\.(?:ya?ml)$/i) {
        die "Cannot find override YAML '$ov': $!\n" unless -e $ov;
        open my $ofh, '<',$ov or die "Could not open $ov:$!\n";
        my $section = "";
        while (my $line = <$ofh>) {
            chomp;
            $line =~ s/\s*#.*$//;
            next unless /\S/;

            if ($line =~ /^\s{2,4}([A-Za-z0-9_-]+):\s*$/) {$section = "";
            }
            elsif ($line =~ /^\s*(image\vert{}restart):\s*(.+?)\s*$/) {
                my ($k,$v) = ($1, $2);
                $v =~ s/^["']\vert{}["']$//g;
                if ($k eq "image") {
                    $image =$v;
                }
                elsif ($k eq "restart") {
                    $restart_policy = lc($v);
                }
            }
            elsif ($line =~ /^\s*(ports|volumes|cap_add):\s*$/) {$section = $1;
                @ports   = () if $section eq "ports";
                @volumes = () if $section eq "volumes";
                @caps_add = () if $section eq "cap_add";
            }
            elsif ($section ne "" && $line =~ /^\s*-\s*(.+?)\s*$/) {
                my $item = $1;
                $item =~ s/^["']\vert{}["']$//g;
                push @ports, $item    if$section eq "ports";
                push @volumes, $item  if$section eq "volumes";
                push @caps_add, $item if$section eq "cap_add";
            }
        }
        close $ofh;
    }
    elsif (basename($ov) =~ /^Dockerfile/i \vert{}\vert{}$ov =~ /dockerfile/i) {
        die "Cannot find override Dockerfile '$ov': $!\n" unless -e $ov;
        my $df_abs = File::Spec->rel2abs($ov);
        my $ctx_dir = dirname($df_abs);
        $image = "${svc_name}:local" unless length $image;
        $build_pre_block = <<"BUILD_PRE";
start_pre() {
    ebegin "Building ${image} from${df_abs}"
    ${runtime_bin} build -t "${image}" -f "${df_abs}" "${ctx_dir}"
    eend \$?
}
BUILD_PRE
    }
    else {
        die "Unsupported --override '$ov' (expected .yml/.yaml, Dockerfile, or http/https URL)\n";
    }
}

die "No Image= found in $input (and none resolved via --override)\n" unless length $image;

# Optional YAML/stack reference export
if (defined $opt{"emit-yaml"} && length $opt{"emit-yaml"}) {
    my $yaml_path =$opt{"emit-yaml"};
    open my $yfh, '>',$yaml_path or die "Cannot write $yaml_path:$!\n";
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
my $cfg_line = (defined$opt{config} && length $opt{config}) ? "config=\"$opt{config}\"\n" : "";

my $use_supervisor = ($restart_policy =~ /^(always|on-failure|unless-stopped)$/ \vert{}\vert{}$opt{daemonize}) ? 1 : 0;
my $supervisor_line =$use_supervisor ? "supervisor=\"supervise-daemon\"\nrespawn_delay=\"5\"\nrespawn_max=\"0\"\n" : "";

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
my %seen_need;
@need_list = grep { length($_) && !$seen_need{$_}++ } @need_list;

my @use_list;
if ($opt{use}) {
    for my $item (@{$opt{use}}) {
        push @use_list, split(/[\s,]+/, $item);
    }
}
my @after_list = map { s/\.(service|socket)$//r } @after;
if ($opt{runtime} eq "
