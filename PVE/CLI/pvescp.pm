package PVE::CLI::pvescp;

use strict;
use warnings;

use Cwd qw(realpath);
use File::Path qw(make_path);

use PVE::CLIFormatter;
use PVE::CLIHandler;
use PVE::ClusterFanout;
use PVE::JSONSchema qw(get_standard_option);
use PVE::RESTHandler;
use PVE::RPCEnvironment;
use PVE::Tools qw(run_command);

use base qw(PVE::CLIHandler);

my $nodename = PVE::ClusterFanout::local_node_name();

sub setup_environment {
    PVE::RPCEnvironment->setup_default_cli_env();
}

# ----------------------------------------------------------------------------
# constants
# ----------------------------------------------------------------------------

# Writing into a system directory like /etc or /usr/bin is ordinary work, so
# only refuse the paths which are never a copy target: the root directory
# itself, where a recursive copy would overwrite the whole system, and the
# kernel's virtual file systems.
my $protected_targets = {
    map { $_ => 1 } ('/', '/dev', '/proc', '/sys'),
};

# rsync exit codes which are a warning only, not a failed transfer
# 24: some files vanished before they could be transferred (e.g. log rotation)
my $rsync_warning_codes = { 24 => 1 };

my $space_safety_margin = 1.05;

# ----------------------------------------------------------------------------
# paths and safety checks
# ----------------------------------------------------------------------------

sub normalize_path {
    my ($path) = @_;

    $path =~ s|/+|/|g;
    $path =~ s|/\.(?=/)||g;
    $path =~ s|/\.$|/|;
    $path =~ s|/+$|| if $path ne '/';
    $path = '/' if $path eq '';

    return $path;
}

sub is_below {
    my ($path, $prefix) = @_;

    $path = normalize_path($path);
    $prefix = normalize_path($prefix);

    return 1 if $path eq $prefix;
    return 1 if substr($path, 0, length($prefix) + 1) eq "$prefix/";
    return 0;
}

sub check_target_path {
    my ($path, $param, $where) = @_;

    die "target path must be absolute - got '$path'\n" if $path !~ m|^/|;

    # what '..' refers to depends on the symlinks on the target, so the checks
    # below could not be relied on
    die "target path must not contain '..' - got '$path'\n" if $path =~ m{(?:^|/)\.\.(?:/|$)};

    my $norm = normalize_path($path);

    if (is_below($norm, '/etc/pve')) {
        die "refusing to write to '$path' ($where) - /etc/pve is the cluster"
            . " file system (pmxcfs) and is already replicated to every node,"
            . " writing it on all nodes in parallel causes conflicts."
            . " Use '--force' if you really know what you are doing.\n"
            if !$param->{force};

        warn "WARNING: writing to /etc/pve ($where) - pmxcfs is already"
            . " replicated, this is almost certainly wrong\n";
    }

    if ($protected_targets->{$norm}) {
        die "refusing to use '$norm' as target ($where) - copying into it"
            . " would overwrite the system or write to a virtual file system."
            . " Pass a real directory, or use '--force' to override.\n"
            if !$param->{force};

        warn "WARNING: using '$norm' as target ($where)\n";
    }

    return $norm;
}

# /etc is a valid target, but the sources can still reach into /etc/pve from
# there: by being named 'pve', by containing a 'pve', or because '--delete'
# removes everything which is missing in the source.
sub check_push_sources {
    my ($sources, $target, $param) = @_;

    return if $param->{force};
    return if normalize_path($target) ne '/etc';

    for my $source (@$sources) {
        my $reason;

        # rsync copies the content of a directory instead of the directory
        # itself for 'dir/', 'dir/.' and 'dir/..'
        if ($source =~ m{/$} || $source =~ m{(?:^|/)\.\.?$}) {
            if (-e "$source/pve" || -l "$source/pve") {
                $reason = "'$source' contains 'pve'";
            } elsif ($param->{delete}) {
                $reason = "'--delete' would remove its content";
            }
        } elsif ($source =~ m{(?:^|/)pve$}) {
            $reason = "'$source' would be copied to it";
        }

        die "refusing to write to '/etc/pve' (remote) - $reason, and /etc/pve is"
            . " the cluster file system (pmxcfs), which is already replicated to"
            . " every node. Use '--force' if you really know what you are doing.\n"
            if $reason;
    }

    return;
}

my $warn_shared_storage = sub {
    my ($path, $param) = @_;

    return if $param->{force};

    my $hits = [];
    eval {
        require PVE::Storage;

        my $cfg = PVE::Storage::config();
        my $ids = $cfg->{ids} || {};

        for my $storeid (sort keys %$ids) {
            my $scfg = $ids->{$storeid};
            next if !$scfg->{shared};
            next if !$scfg->{path};
            next if !is_below($path, $scfg->{path});

            push @$hits, "$storeid ($scfg->{path})";
        }
    };
    # the storage config may be unavailable, this check is best effort only
    return if $@;
    return if !scalar(@$hits);

    warn "WARNING: target '$path' is inside shared storage "
        . join(', ', @$hits)
        . " - every node would write to the same backing store\n";

    return;
};

my $confirm = sub {
    my ($question) = @_;

    if (!-t STDIN) {
        die "refusing to continue without confirmation - pass '--yes' to"
            . " confirm non-interactively\n";
    }

    print STDERR "$question [y/N] ";
    my $answer = <STDIN>;
    $answer = '' if !defined($answer);
    chomp $answer;

    die "aborted by user\n" if $answer !~ m/^(y|yes)$/i;

    return 1;
};

my $confirm_delete = sub {
    my ($param, $node_count) = @_;

    return if !$param->{delete};
    return if $param->{'dry-run'};
    return if $param->{yes};

    $confirm->(
        "'--delete' will remove files on $node_count node(s) which do not"
            . " exist in the source. Continue?",
    );

    return;
};

# ----------------------------------------------------------------------------
# rsync
# ----------------------------------------------------------------------------

sub rsync_base_options {
    my ($param) = @_;

    # --archive:       recurse and preserve everything (-rlptgoD)
    # --protect-args:  send file names to the remote side unmangled, so paths
    #                  with spaces or glob characters work
    # --stats:         needed to report the transferred byte count
    my $opts = ['--archive', '--protect-args', '--stats'];

    my $overwrite = $param->{overwrite} // 'auto';
    if ($overwrite eq 'never') {
        push @$opts, '--ignore-existing';
    } elsif ($overwrite eq 'newer') {
        push @$opts, '--update';
    } elsif ($overwrite eq 'checksum') {
        push @$opts, '--checksum';
    } elsif ($overwrite eq 'always') {
        push @$opts, '--ignore-times';
    }

    if ($param->{backup}) {
        push @$opts, '--backup';
        push @$opts, '--suffix=' . ($param->{'backup-suffix'} // '.bak~');
    }

    push @$opts, '--delete' if $param->{delete};
    push @$opts, '--compress' if $param->{compress};
    push @$opts, '--mkpath' if $param->{mkdir};
    push @$opts, '--dry-run' if $param->{'dry-run'};
    push @$opts, "--bwlimit=$param->{bwlimit}" if $param->{bwlimit};

    push @$opts, "--exclude=$_" for @{ $param->{exclude} // [] };
    push @$opts, "--exclude-from=$param->{'exclude-from'}"
        if defined($param->{'exclude-from'});

    push @$opts, @{ $param->{'rsync-opt'} // [] };

    return $opts;
}

sub parse_transferred_bytes {
    my ($text, $direction, $dry_run) = @_;

    if ($dry_run) {
        # 'sent/received' would only report the protocol overhead here
        return undef if $text !~ m/^Total transferred file size: ([\d,]+) bytes/m;

        my $size = $1;
        $size =~ s/,//g;

        return $size + 0;
    }

    return undef if $text !~ m/^sent ([\d,]+) bytes\s+received ([\d,]+) bytes/m;

    my ($sent, $received) = ($1, $2);
    $sent =~ s/,//g;
    $received =~ s/,//g;

    return $direction eq 'pull' ? $received + 0 : $sent + 0;
}

# ----------------------------------------------------------------------------
# free space pre-check
# ----------------------------------------------------------------------------

sub local_source_size {
    my ($sources) = @_;

    my $bytes;
    eval {
        run_command(
            ['du', '-scb', '--', @$sources],
            outfunc => sub {
                my ($line) = @_;
                $bytes = $1 if $line =~ m/^(\d+)\s+total$/;
            },
            errfunc => sub { },
        );
    };
    warn "could not determine the source size - $@" if $@;

    return $bytes;
}

sub local_free_space {
    my ($dir) = @_;

    my $avail;
    eval {
        run_command(
            ['df', '-B1', '--output=avail', '--', $dir],
            outfunc => sub {
                my ($line) = @_;
                $avail = $1 if $line =~ m/^\s*(\d+)\s*$/;
            },
            errfunc => sub { },
        );
    };
    warn "could not determine the free space of '$dir' - $@" if $@;

    return $avail;
}

# shell snippet reporting the free space of the closest existing parent of $path
sub avail_snippet {
    my ($path) = @_;

    my $quoted = PVE::Tools::shellquote($path);

    return "d=$quoted;"
        . ' while [ ! -d "$d" ] && [ "$d" != "/" ]; do d=$(dirname "$d"); done;'
        . ' echo "PVESCP_AVAIL=$(df -B1 --output=avail "$d" | tail -n 1 | tr -d \' \')"';
}

# shell snippet reporting the total size of $sources, or that they are missing
sub size_snippet {
    my ($sources) = @_;

    my $quoted = join(' ', map { PVE::Tools::shellquote($_) } @$sources);

    return "for p in $quoted; do [ -e \"\$p\" ] || { echo PVESCP_MISSING=1; exit 0; }; done;"
        . " echo \"PVESCP_SIZE=\$(du -scb -- $quoted | tail -n 1 | cut -f1)\"";
}

# ----------------------------------------------------------------------------
# output
# ----------------------------------------------------------------------------

my $status_order = { ok => 0, partial => 1, skipped => 2, failed => 3 };

my $dry_run_active = 0;

my $print_summary_table = sub {
    my ($result, $out) = @_;

    my $palette = $out->{palette};
    my $width = $out->{name_len} > 4 ? $out->{name_len} : 4;

    printf(
        "$palette->{strong}%-*s  %-8s  %12s  %7s  %s$palette->{reset}\n",
        $width, 'NODE', 'STATUS', 'TRANSFERRED', 'TIME', 'INFO',
    );

    my $counts = {};
    my $total_bytes = 0;

    for my $entry (@$result) {
        $counts->{ $entry->{status} }++;
        $total_bytes += $entry->{bytes} if defined($entry->{bytes});

        my $color = PVE::ClusterFanout::next_color($out);
        printf(
            "$color%-*s  %-8s  %12s  %7s  %s$palette->{reset}\n",
            $width,
            $entry->{node},
            $entry->{status},
            defined($entry->{bytes}) ? PVE::ClusterFanout::human_bytes($entry->{bytes}) : '-',
            defined($entry->{seconds}) ? sprintf("%.1fs", $entry->{seconds}) : '-',
            $entry->{message} // '',
        );
    }

    my @parts;
    for my $status (sort { $status_order->{$a} <=> $status_order->{$b} } keys %$counts) {
        push @parts, "$counts->{$status} $status";
    }

    printf(
        "$palette->{strong}%d node(s): %s, %s %s$palette->{reset}\n",
        scalar(@$result),
        scalar(@parts) ? join(', ', @parts) : 'nothing to do',
        PVE::ClusterFanout::human_bytes($total_bytes),
        $dry_run_active ? 'would be transferred' : 'transferred',
    );

    return;
};

my $print_result = sub {
    my ($result, $schema, $options) = @_;

    if ($options->{quiet}) {
        # nothing to print, but the exit code below still applies
    } elsif (!$options->{'output-format'} || $options->{'output-format'} eq 'text') {
        $print_summary_table->($result, PVE::ClusterFanout::init_output({}, [map { $_->{node} } @$result]));
    } else {
        PVE::CLIFormatter::print_api_result($result, $schema, undef, $options);
    }

    my $failed = scalar(grep { $_->{status} eq 'failed' } @$result);

    exit(1) if $failed;

    return;
};

# ----------------------------------------------------------------------------
# schema
# ----------------------------------------------------------------------------

my $transfer_properties = {
    %{ PVE::ClusterFanout::node_selection_properties(
        "Defaults to 0 for 'push', where the source is already here, and to 1"
            . " for 'pull'.",
    ) },
    %{ PVE::ClusterFanout::execution_properties() },
    %{ PVE::ClusterFanout::output_style_properties() },
    overwrite => {
        description => "How to handle files which already exist on the target."
            . " 'auto' uses rsync's incremental check (transfer when size or"
            . " modification time differ), 'never' keeps existing files,"
            . " 'newer' only overwrites older files, 'checksum' compares file"
            . " contents, 'always' transfers unconditionally.",
        type => 'string',
        enum => [qw(auto never newer checksum always)],
        default => 'auto',
        optional => 1,
    },
    backup => {
        description => "Rename existing files on the target before overwriting"
            . " them.",
        type => 'boolean',
        default => 0,
        optional => 1,
    },
    'backup-suffix' => {
        description => "Suffix used by '--backup'.",
        type => 'string',
        default => '.bak~',
        optional => 1,
    },
    delete => {
        description => "Delete files on the target which do not exist in the"
            . " source. Needs confirmation or '--yes'.",
        type => 'boolean',
        default => 0,
        optional => 1,
    },
    exclude => {
        description => "Exclude files matching this pattern. Can be specified"
            . " multiple times.",
        type => 'array',
        items => { type => 'string' },
        optional => 1,
    },
    'exclude-from' => {
        description => "Read exclude patterns from this local file.",
        type => 'string',
        optional => 1,
    },
    compress => {
        description => "Compress file data during the transfer.",
        type => 'boolean',
        default => 0,
        optional => 1,
    },
    bwlimit => {
        description => "Limit the transfer rate per node in KiB/s.",
        type => 'integer',
        minimum => 1,
        optional => 1,
    },
    'rsync-opt' => {
        description => "Pass an additional option to rsync verbatim. Can be"
            . " specified multiple times.",
        type => 'array',
        items => { type => 'string' },
        optional => 1,
    },
    'dry-run' => {
        description => "Do not copy anything, but still connect to every node"
            . " and report what would be transferred.",
        type => 'boolean',
        default => 0,
        optional => 1,
    },
    'skip-space-check' => {
        description => "Do not check the available space on the target before"
            . " transferring.",
        type => 'boolean',
        default => 0,
        optional => 1,
    },
    yes => {
        description => "Assume 'yes' for all confirmations.",
        type => 'boolean',
        default => 0,
        optional => 1,
    },
};

my $push_properties = {
    %$transfer_properties,
    mkdir => {
        description => "Create missing parent directories on the target.",
        type => 'boolean',
        default => 0,
        optional => 1,
    },
};

# every option of every command, to tell options with a value from booleans
sub cli_properties {
    return $push_properties;
}

my $result_schema = {
    type => 'array',
    items => {
        type => 'object',
        properties => {
            node => {
                description => "The cluster node.",
                type => 'string',
            },
            status => {
                description => "Result of the transfer.",
                type => 'string',
                enum => [qw(ok partial skipped failed)],
            },
            'exit-code' => {
                description => "Exit code of rsync.",
                type => 'integer',
                optional => 1,
            },
            bytes => {
                description => "Number of bytes transferred.",
                type => 'integer',
                optional => 1,
            },
            seconds => {
                description => "Duration of the transfer in seconds.",
                type => 'number',
                optional => 1,
            },
            message => {
                description => "Additional information, e.g. why a node was"
                    . " skipped or how it failed.",
                type => 'string',
                optional => 1,
            },
        },
    },
};

# ----------------------------------------------------------------------------
# transfer
# ----------------------------------------------------------------------------

# runs one probe command per node, returning { node => { key => value } }
my $probe_nodes = sub {
    my ($param, $logdir, $nodes, $snippet_for) = @_;

    my $jobs = [];
    for my $node (@$nodes) {
        my $snippet = $snippet_for->($node);

        my $cmd;
        if ($node eq $nodename) {
            $cmd = ['sh', '-c', $snippet];
        } else {
            my ($info, $ssh_base) = PVE::ClusterFanout::ssh_command_for($node, $param);
            $cmd = [
                @$ssh_base,
                PVE::ClusterFanout::ssh_target($info, $param),
                PVE::ClusterFanout::remote_shell_command($snippet),
            ];
        }

        push @$jobs, {
            node => $node,
            cmd => $cmd,
            logfile => PVE::ClusterFanout::logfile_for($param, $logdir, $node, 'probe'),
        };
    }

    my $probed = {};

    PVE::ClusterFanout::run_jobs(
        $jobs,
        $param,
        sub {
            my ($job) = @_;

            my $node = $job->{node};
            my $text = PVE::ClusterFanout::read_logfile($job->{logfile});

            if (($job->{status} // '') eq 'skipped') {
                $probed->{$node} = { skipped => $job->{message} };
                return;
            }

            if ($job->{'timed-out'}) {
                $job->{status} = 'failed';
                $probed->{$node} = { error => 'timeout while checking the node' };
                return;
            }

            if ($job->{'exit-code'} != 0) {
                $job->{status} = 'failed';
                my $err = PVE::ClusterFanout::first_error_line($text)
                    // "check failed with exit code $job->{'exit-code'}";
                $probed->{$node} = { error => $err };
                return;
            }

            my $data = {};
            $data->{avail} = $1 + 0 if $text =~ m/PVESCP_AVAIL=(\d+)/;
            $data->{size} = $1 + 0 if $text =~ m/PVESCP_SIZE=(\d+)/;
            $data->{missing} = 1 if $text =~ m/PVESCP_MISSING=1/;

            $probed->{$node} = $data;
        },
    );

    return $probed;
};

my $transfer = sub {
    my ($param, $direction, $sources, $target) = @_;

    $dry_run_active = $param->{'dry-run'} ? 1 : 0;

    my ($nodes, $skipped) = PVE::ClusterFanout::select_nodes(
        $param, $direction eq 'pull' ? 1 : 0,
    );

    if ($direction eq 'pull') {
        # a node may be called 'pve', which makes '/etc' an invalid target
        my $real = realpath($target) // $target;
        check_target_path("$real/$_", $param, 'local') for @$nodes;
    }

    my $show_progress = PVE::ClusterFanout::progress_enabled($param);
    my $out = PVE::ClusterFanout::init_output($param, [@$nodes, map { $_->[0] } @$skipped]);

    my $result = [];

    my $report = sub {
        my ($entry) = @_;

        push @$result, $entry;

        return if !$show_progress;

        my @columns = ($entry->{status});
        push @columns, PVE::ClusterFanout::human_bytes($entry->{bytes})
            if defined($entry->{bytes});
        push @columns, "- $entry->{message}" if defined($entry->{message});

        print PVE::ClusterFanout::format_status_line($out, $entry, \@columns);

        return;
    };

    if ($show_progress && ($param->{header} // 1)) {
        print PVE::ClusterFanout::header_lines($out, [
            ['Nodes', join(' ', @$nodes)],
            ['Source', join(' ', @$sources)],
            ['Target', $direction eq 'push' ? $target : "$target/<node>/"],
            ['User', $param->{user}],
            ['Timestamp', $param->{times} ? scalar(localtime) : undef],
            ['Dry run', $param->{'dry-run'} ? 'yes' : undef],
        ]);
        print "\n";
    }

    for my $skip (@$skipped) {
        my ($node, $reason) = @$skip;
        $report->({ node => $node, status => 'skipped', message => $reason });
    }

    die "no target nodes left - "
        . (scalar(@$skipped) ? "all candidates were skipped" : "the cluster node list is empty")
        . "\n"
        if !scalar(@$nodes);

    $confirm_delete->($param, scalar(@$nodes));

    my $logdir = PVE::ClusterFanout::new_logdir();

    # ---- pre-checks -------------------------------------------------------
    my $probed = {};
    my $needed_bytes;

    if (!$param->{'dry-run'} && !$param->{'skip-space-check'} && !$param->{force}) {
        if ($direction eq 'push') {
            $needed_bytes = local_source_size($sources);
            if (defined($needed_bytes)) {
                $probed = $probe_nodes->(
                    $param, $logdir, $nodes, sub { return avail_snippet($target); },
                );
            }
        } else {
            $probed = $probe_nodes->(
                $param, $logdir, $nodes, sub { return size_snippet($sources); },
            );
        }
    }

    my $still = [];
    for my $node (@$nodes) {
        my $data = $probed->{$node};

        if ($data && $data->{error}) {
            $report->({ node => $node, status => 'failed', message => $data->{error} });
            next;
        }

        if ($data && $data->{skipped}) {
            $report->({ node => $node, status => 'skipped', message => $data->{skipped} });
            next;
        }

        if ($data && $data->{missing}) {
            $report->({
                node => $node,
                status => 'skipped',
                message => 'the source does not exist on this node',
            });
            next;
        }

        if ($direction eq 'push' && $data && defined($data->{avail}) && defined($needed_bytes)) {
            if ($data->{avail} < $needed_bytes * $space_safety_margin) {
                $report->({
                    node => $node,
                    status => 'failed',
                    message => sprintf(
                        "not enough free space below '%s' - need %s, have %s"
                            . " (use '--skip-space-check' for incremental syncs)",
                        $target,
                        PVE::ClusterFanout::human_bytes($needed_bytes),
                        PVE::ClusterFanout::human_bytes($data->{avail}),
                    ),
                });
                next;
            }
        }

        push @$still, $node;
    }

    $nodes = $still;

    if ($param->{'fail-fast'} && grep { $_->{status} eq 'failed' } @$result) {
        $report->({
            node => $_,
            status => 'skipped',
            message => 'aborted after earlier failure',
        }) for @$nodes;
        $nodes = [];
    }

    if ($direction eq 'pull' && scalar(keys %$probed) && !$param->{'dry-run'}) {
        my $total = 0;
        my $have_size = 0;
        for my $node (@$nodes) {
            my $size = $probed->{$node} ? $probed->{$node}->{size} : undef;
            next if !defined($size);
            $total += $size;
            $have_size = 1;
        }

        if ($have_size) {
            make_path($target);
            my $avail = local_free_space($target);
            if (defined($avail) && $avail < $total * $space_safety_margin) {
                die sprintf(
                    "not enough free space below '%s' - need %s for %d node(s),"
                        . " have %s. Use '--skip-space-check' to override.\n",
                    $target,
                    PVE::ClusterFanout::human_bytes($total),
                    scalar(@$nodes),
                    PVE::ClusterFanout::human_bytes($avail),
                );
            }
        }
    }

    # ---- transfer ---------------------------------------------------------
    my $base_options = rsync_base_options($param);

    my $jobs = [];
    for my $node (@$nodes) {
        my $cmd = ['rsync', @$base_options];

        if ($node eq $nodename) {
            if ($direction eq 'push') {
                push @$cmd, @$sources, $target;
            } else {
                my $dest = "$target/$node/";
                make_path($dest) if !$param->{'dry-run'};
                push @$cmd, @$sources, $dest;
            }
        } else {
            my ($info, $ssh_base) = PVE::ClusterFanout::ssh_command_for($node, $param);
            my $remote = PVE::ClusterFanout::ssh_target($info, $param);
            push @$cmd, '-e', join(' ', map { PVE::Tools::shellquote($_) } @$ssh_base);

            if ($direction eq 'push') {
                push @$cmd, @$sources, "$remote:$target";
            } else {
                my $dest = "$target/$node/";
                make_path($dest) if !$param->{'dry-run'};
                push @$cmd, (map { "$remote:$_" } @$sources), $dest;
            }
        }

        push @$jobs, {
            node => $node,
            cmd => $cmd,
            logfile => PVE::ClusterFanout::logfile_for($param, $logdir, $node, 'log'),
        };
    }

    PVE::ClusterFanout::run_jobs(
        $jobs,
        $param,
        sub {
            my ($job) = @_;

            my $text = PVE::ClusterFanout::read_logfile($job->{logfile});

            my $entry = {
                node => $job->{node},
                seconds => $job->{seconds},
            };
            $entry->{'exit-code'} = $job->{'exit-code'} if defined($job->{'exit-code'});

            if (($job->{status} // '') eq 'skipped') {
                $entry->{status} = 'skipped';
                $entry->{message} = $job->{message};
            } elsif ($job->{'timed-out'}) {
                $entry->{status} = 'failed';
                $entry->{message} = "timeout after $param->{timeout} seconds";
            } elsif ($job->{signal}) {
                $entry->{status} = 'failed';
                $entry->{message} = "killed by signal $job->{signal}";
            } elsif ($job->{'exit-code'} == 0) {
                $entry->{status} = 'ok';
                $entry->{bytes} = parse_transferred_bytes($text, $direction, $param->{'dry-run'});
            } elsif ($rsync_warning_codes->{ $job->{'exit-code'} }) {
                $entry->{status} = 'partial';
                $entry->{bytes} = parse_transferred_bytes($text, $direction, $param->{'dry-run'});
                $entry->{message} = PVE::ClusterFanout::first_error_line($text)
                    // "rsync exited with code $job->{'exit-code'}";
            } else {
                $entry->{status} = 'failed';
                $entry->{message} = PVE::ClusterFanout::first_error_line($text)
                    // "rsync exited with code $job->{'exit-code'}";
            }

            $entry->{message} .= " (see $job->{logfile})"
                if defined($param->{output}) && $entry->{status} eq 'failed';

            # run_jobs() needs this for '--fail-fast'
            $job->{status} = $entry->{status};

            PVE::ClusterFanout::note_job($out, $job);
            $report->($entry);
        },
    );

    # separate the per node progress from the summary which follows
    print "\n" if $show_progress;

    my $order = {};
    my $idx = 0;
    $order->{$_} = $idx++ for PVE::ClusterFanout::sort_node_names(map { $_->{node} } @$result);

    return [sort { $order->{ $a->{node} } <=> $order->{ $b->{node} } } @$result];
};

# ----------------------------------------------------------------------------
# API methods
# ----------------------------------------------------------------------------

__PACKAGE__->register_method({
    name => 'push_files',
    path => 'push',
    method => 'POST',
    description => "Copy local files or directories to the other cluster nodes"
        . " in parallel. The last argument is the target path, all preceding"
        . " arguments are local sources. rsync path semantics apply, i.e. a"
        . " trailing slash on a source directory copies its content instead of"
        . " the directory itself.",
    parameters => {
        additionalProperties => 0,
        properties => {
            %$push_properties,
            'extra-args' => get_standard_option(
                'extra-args',
                { description => "The local sources followed by the remote target path." },
            ),
        },
    },
    returns => $result_schema,
    code => sub {
        my ($param) = @_;

        my $args = [@{ $param->{'extra-args'} // [] }];
        die "need at least one source and a target path\n" if scalar(@$args) < 2;

        my $raw_target = pop @$args;
        my $sources = $args;

        for my $source (@$sources) {
            die "no such file or directory '$source'\n" if !-e $source;
        }

        my $target = check_target_path($raw_target, $param, 'remote');
        check_push_sources($sources, $target, $param);
        $warn_shared_storage->($target, $param);

        # a trailing slash on the target decides whether a single file is
        # copied to that name or into that directory, so keep it
        $target .= '/' if $raw_target =~ m|/$|;

        return $transfer->($param, 'push', $sources, $target);
    },
});

__PACKAGE__->register_method({
    name => 'pull_files',
    path => 'pull',
    method => 'POST',
    description => "Collect files or directories from all cluster nodes in"
        . " parallel. The last argument is a local target directory, all"
        . " preceding arguments are remote paths. Every node gets its own"
        . " subdirectory below the target, i.e. <target>/<node>/.",
    parameters => {
        additionalProperties => 0,
        properties => {
            %$transfer_properties,
            'extra-args' => get_standard_option(
                'extra-args',
                { description => "The remote sources followed by the local target directory." },
            ),
        },
    },
    returns => $result_schema,
    code => sub {
        my ($param) = @_;

        my $args = [@{ $param->{'extra-args'} // [] }];
        die "need at least one source and a target directory\n" if scalar(@$args) < 2;

        my $target = pop @$args;
        my $sources = $args;

        for my $source (@$sources) {
            die "remote source path must be absolute - got '$source'\n"
                if $source !~ m|^/|;
        }

        $target = check_target_path($target, $param, 'local');
        $warn_shared_storage->($target, $param);

        die "the local target '$target' exists but is not a directory\n"
            if -e $target && !-d $target;

        return $transfer->($param, 'pull', $sources, $target);
    },
});

__PACKAGE__->register_method({
    name => 'nodes',
    path => 'nodes',
    method => 'GET',
    description => "List the cluster nodes pvescp would use, including the"
        . " reason why a node is skipped.",
    parameters => {
        additionalProperties => 0,
        properties => {
            %{ PVE::ClusterFanout::node_selection_properties("Defaults to 0.") },
        },
    },
    returns => {
        type => 'array',
        items => {
            type => 'object',
            properties => {
                node => { type => 'string', description => "The cluster node." },
                status => {
                    type => 'string',
                    enum => [qw(usable skipped)],
                    description => "Whether pvescp would use this node.",
                },
                ip => {
                    type => 'string',
                    optional => 1,
                    description => "Address used for the SSH connection.",
                },
                message => {
                    type => 'string',
                    optional => 1,
                    description => "Why the node is skipped.",
                },
            },
        },
    },
    code => sub {
        my ($param) = @_;

        my ($nodes, $skipped) = PVE::ClusterFanout::select_nodes($param, 0);

        my $result = [];
        for my $node (@$nodes) {
            my $ip = eval { PVE::Cluster::remote_node_ip($node, 1) };
            push @$result, {
                node => $node,
                status => 'usable',
                defined($ip) ? (ip => $ip) : (),
            };
        }
        for my $skip (@$skipped) {
            push @$result, { node => $skip->[0], status => 'skipped', message => $skip->[1] };
        }

        return $result;
    },
});

our $cmddef = {
    push => [__PACKAGE__, 'push_files', ['extra-args'], {}, $print_result,
        $PVE::RESTHandler::standard_output_options],
    pull => [__PACKAGE__, 'pull_files', ['extra-args'], {}, $print_result,
        $PVE::RESTHandler::standard_output_options],
    nodes => [
        __PACKAGE__,
        'nodes',
        [],
        {},
        sub {
            my ($result, $schema, $options) = @_;

            if ($options->{quiet}) {
                return;
            } elsif (!$options->{'output-format'} || $options->{'output-format'} eq 'text') {
                for my $entry (@$result) {
                    printf(
                        "%-20s %-8s %s\n",
                        $entry->{node},
                        $entry->{status},
                        $entry->{message} // $entry->{ip} // '',
                    );
                }
            } else {
                PVE::CLIFormatter::print_api_result($result, $schema, undef, $options);
            }
        },
        $PVE::RESTHandler::standard_output_options,
    ],
};

1;
