package PVE::ClusterFanout;

# Shared machinery for CLI tools which do the same thing on every cluster node
# at once: pick the nodes, run one child process per node in parallel, and
# report the result per node.
#
# The output style is the one pvessh has always used: a header, one padded and
# coloured label per node, the exit value of a node in parentheses, optional
# timings, and a separator banner for multi line results.

use strict;
use warnings;

use File::Temp qw(tempdir);
use Fcntl qw(F_GETFL F_SETFL O_NONBLOCK);
use IO::Select;
use POSIX qw(WNOHANG);
use Time::HiRes qw(gettimeofday usleep);

use PVE::Cluster;
use PVE::INotify;
use PVE::JSONSchema qw(get_standard_option);
use PVE::RESTHandler;
use PVE::SSHInfo;
use PVE::Tools qw(split_list);

my $nodename = PVE::INotify::nodename();

# set by prepare_cli_args() when the output is meant to be parsed, so that the
# progress of each node does not end up in the middle of the JSON on stdout
our $machine_readable = 0;

my $boolean_values = { map { $_ => 1 } qw(0 1 true false yes no on off) };

my $ternary_on = { map { $_ => 1 } qw(always yes on true 1) };
my $ternary_off = { map { $_ => 1 } qw(never no off false 0) };

sub local_node_name {
    return $nodename;
}

# ----------------------------------------------------------------------------
# node selection
# ----------------------------------------------------------------------------

# compare node names by base name first and by number second, so that pve2
# comes before pve10
sub cmp_node_names {
    my ($first, $second) = @_;

    my ($base1, $base2) = ($first, $second);
    my $num1 = $base1 =~ s/(\d+)/{N}/ ? $1 : 0;
    my $num2 = $base2 =~ s/(\d+)/{N}/ ? $1 : 0;

    return $base1 ne $base2 ? $base1 cmp $base2 : $num1 <=> $num2;
}

sub sort_node_names {
    return sort { cmp_node_names($a, $b) } @_;
}

# returns ($nodes, $skipped), where $skipped holds [ $node, $reason ] pairs
sub select_nodes {
    my ($param, $include_local_default) = @_;

    PVE::Cluster::cfs_update();

    my $all = PVE::Cluster::get_nodelist();
    my $members = PVE::Cluster::get_members() || {};

    my $known = { map { $_ => 1 } @$all };

    my $include_local = $param->{local} // $include_local_default;

    my $requested;
    my $keep_order = 0;
    if (defined($param->{nodes})) {
        $requested = [split_list($param->{nodes})];
        for my $node (@$requested) {
            die "no such cluster node '$node' - known nodes: "
                . join(', ', sort_node_names(@$all)) . "\n"
                if !$known->{$node};
        }
        $keep_order = 1;
    } else {
        $requested = [sort_node_names(@$all)];
    }

    my $excluded = { map { $_ => 1 } split_list($param->{'skip-nodes'} // '') };

    my ($nodes, $skipped) = ([], []);
    my $seen = {};

    for my $node (@$requested) {
        next if $seen->{$node}++;

        if ($excluded->{$node}) {
            push @$skipped, [$node, 'excluded'];
            next;
        }

        if ($node eq $nodename && !$include_local) {
            push @$skipped, [$node, 'local node'];
            next;
        }

        if ($node ne $nodename && !$param->{force}) {
            my $member = $members->{$node};
            if ($member && !$member->{online}) {
                push @$skipped, [$node, 'offline'];
                next;
            }
        }

        push @$nodes, $node;
    }

    if ($keep_order && ($param->{sort} // 'node') ne 'user') {
        $nodes = [sort_node_names(@$nodes)];
    }

    return ($nodes, $skipped);
}

# pick $count nodes at random, used by 'pvessh --number'
sub random_nodes {
    my ($nodes, $count) = @_;

    return $nodes if $count >= scalar(@$nodes);

    my @pool = @$nodes;
    my @picked;
    while ($count-- > 0) {
        push @picked, splice(@pool, int(rand(scalar(@pool))), 1);
    }

    return [sort_node_names(@picked)];
}

# ----------------------------------------------------------------------------
# ssh
# ----------------------------------------------------------------------------

# returns ($info, $ssh_command_without_host)
sub ssh_command_for {
    my ($node, $param) = @_;

    my $info = PVE::SSHInfo::get_ssh_info($node);

    my @extra = ('-o', 'ConnectTimeout=10');
    push @extra, ('-o', 'StrictHostKeyChecking=no') if $param->{'add-host-keys'};

    my $base = PVE::SSHInfo::ssh_info_to_command_base($info, @extra);

    return ($info, $base);
}

sub ssh_target {
    my ($info, $param) = @_;

    my $user = $param->{user} // 'root';

    return "$user\@$info->{ip}";
}

# ssh joins its remaining arguments with spaces and hands the result to the
# remote login shell, so anything which must stay one argument is quoted here
sub remote_shell_command {
    my ($snippet) = @_;

    return 'sh -c ' . PVE::Tools::shellquote($snippet);
}

# ----------------------------------------------------------------------------
# running one child per node
# ----------------------------------------------------------------------------

sub new_logdir {
    return tempdir('pve-fanout-XXXXXX', TMPDIR => 1, CLEANUP => 1);
}

sub logfile_for {
    my ($param, $logdir, $node, $suffix) = @_;

    # '--output' is for the output the user asked to keep, everything else
    # stays in the temporary directory
    return "$param->{output}.$node" if $suffix eq 'log' && defined($param->{output});

    return "$logdir/$node.$suffix";
}

sub read_logfile {
    my ($file) = @_;

    # not file_get_contents(), which refuses files above a size limit and would
    # turn a long output into an empty one
    open(my $fh, '<', $file) or return '';
    local $/ = undef;
    my $text = <$fh>;
    close($fh);

    return $text // '';
}

# The output of a job goes through a pipe instead of straight into its log
# file, so that the parent can hand every line to a callback while the job is
# still running. The parent writes everything it reads to the log file, so
# '--output' and anything which parses the whole output still work.
sub start_job {
    my ($job, $other_handles) = @_;

    pipe(my $reader, my $writer) or die "unable to create a pipe - $!\n";

    open($job->{loghandle}, '>', $job->{logfile})
        or die "unable to open $job->{logfile} - $!\n";

    my $pid = fork();
    if (!defined($pid)) {
        close($reader);
        close($writer);
        die "fork failed - $!\n";
    }

    if ($pid == 0) {
        # child
        eval {
            close($reader);
            # perl closes these on exec by itself, but a missed read end would
            # mean no end of file for another job, so be explicit about it
            close($_) for @$other_handles;
            close($job->{loghandle});

            my $stdin = $job->{stdin} // '/dev/null';
            open(STDIN, '<', $stdin) or die "unable to open $stdin - $!\n";
            open(STDOUT, '>&', $writer) or die "unable to redirect STDOUT - $!\n";
            open(STDERR, '>&', $writer) or die "unable to redirect STDERR - $!\n";

            $ENV{LC_ALL} = 'C';

            # perl warns about a failed exec by itself, which would report the
            # same problem twice
            no warnings 'exec';
            exec(@{ $job->{cmd} }) or die "unable to execute $job->{cmd}->[0] - $!\n";
        };
        print STDERR "pvefanout: $@" if $@;
        POSIX::_exit(125);
    }

    close($writer);

    my $flags = 0;
    fcntl($reader, F_GETFL, $flags);
    fcntl($reader, F_SETFL, $flags | O_NONBLOCK);

    $job->{pid} = $pid;
    $job->{reader} = $reader;
    $job->{pending} = '';
    $job->{start} = gettimeofday();

    return $pid;
}

# Runs one child per job, calling $on_finish for every job in completion order.
# Without '--parallel' every job runs at once.
#
# For '--fail-fast' $on_finish has to set the 'status' of the job to 'failed',
# as only the caller knows which exit codes count as a failure.
#
# With $on_line it is called as ($job, $line) for every line a job writes, as
# soon as it is written, which is what makes the output of a long running
# command visible while it runs.
sub run_jobs {
    my ($jobs, $param, $on_finish, $on_line) = @_;

    my $parallel = $param->{parallel} || scalar(@$jobs);
    my $timeout = $param->{timeout};

    my @queue = @$jobs;
    my $running = {};
    my $select = IO::Select->new();
    my $aborted = 0;

    my $take_line = sub {
        my ($job, $line) = @_;

        return if !$on_line;

        $on_line->($job, $line);

        return;
    };

    my $drain = sub {
        my ($job) = @_;

        my $buffer = '';
        while (1) {
            my $count = sysread($job->{reader}, $buffer, 65536);

            if (!defined($count)) {
                # nothing to read right now
                return 0 if $!{EAGAIN} || $!{EWOULDBLOCK} || $!{EINTR};
                return 1;
            }

            return 1 if $count == 0; # end of file

            print { $job->{loghandle} } $buffer;

            $job->{pending} .= $buffer;
            while ($job->{pending} =~ s/^(.*\n)//) {
                $take_line->($job, $1);
            }
        }
    };

    my $close_job = sub {
        my ($job) = @_;

        $select->remove($job->{reader});
        close($job->{reader});
        delete $job->{reader};

        # a last line without a newline of its own
        if (length($job->{pending} // '')) {
            $take_line->($job, $job->{pending});
            $job->{pending} = '';
        }

        close($job->{loghandle});
        delete $job->{loghandle};

        return;
    };

    while (@queue || %$running) {
        while (@queue && scalar(keys %$running) < $parallel) {
            my $job = shift @queue;

            if ($aborted) {
                $job->{status} = 'skipped';
                $job->{message} = 'aborted after earlier failure';
                $on_finish->($job);
                next;
            }

            my $pid = start_job($job, [map { $_->{reader} } values %$running]);
            $running->{$pid} = $job;
            $select->add($job->{reader});
        }

        last if !%$running;

        # hand out whatever the jobs have written so far
        for my $handle ($select->can_read(0.05)) {
            my ($job) = grep { ($_->{reader} // 0) == $handle } values %$running;
            next if !$job;

            $close_job->($job) if $drain->($job);
        }

        while ((my $pid = waitpid(-1, WNOHANG)) > 0) {
            my $job = $running->{$pid};
            next if !$job;

            my $raw = $?;
            $job->{reaped} = 1;
            $job->{seconds} = sprintf("%.1f", gettimeofday() - $job->{start}) + 0;
            $job->{'exit-code'} = $raw >> 8;
            $job->{signal} = $raw & 127;
            $job->{'timed-out'} = 1 if $job->{killed};
        }

        # a job is done once it was reaped and its output is read to the end
        for my $pid (keys %$running) {
            my $job = $running->{$pid};
            next if !$job->{reaped};

            # the child is gone, so the rest of its output is already in the
            # pipe and can be read without waiting
            if ($job->{reader}) {
                $drain->($job);
                $close_job->($job);
            }

            delete $running->{$pid};

            $on_finish->($job);

            $aborted = 1
                if $param->{'fail-fast'} && ($job->{status} // '') eq 'failed';
        }

        if ($timeout) {
            my $now = gettimeofday();
            for my $pid (keys %$running) {
                my $job = $running->{$pid};
                next if ($now - $job->{start}) <= $timeout;

                if (!$job->{killed}) {
                    kill('TERM', $pid);
                    $job->{killed} = $now;
                } elsif (($now - $job->{killed}) > 5) {
                    kill('KILL', $pid);
                }
            }
        }
    }

    return;
}

# ----------------------------------------------------------------------------
# output
# ----------------------------------------------------------------------------

sub parse_ternary {
    my ($value) = @_;

    return undef if !defined($value);

    $value = lc($value);

    return 1 if $ternary_on->{$value};
    return 0 if $ternary_off->{$value};
    return undef if $value eq 'auto';

    die "invalid value '$value' - expected never, auto or always\n";
}

sub init_output {
    my ($param, $nodes) = @_;

    my $color = parse_ternary($param->{color});
    $color = (-t STDOUT) ? 1 : 0 if !defined($color);

    my $palette = $color
        ? {
            strong => "\e[1m",
            reset => "\e[0m",
            first => "\e[36m",
            second => "\e[94m",
        }
        : { strong => '', reset => '', first => '', second => '' };

    my $out = {
        palette => $palette,
        exit_value => parse_ternary($param->{'exit-value'}),
        separator => parse_ternary($param->{separator}),
        times => $param->{times} ? 1 : 0,
        columns => $ENV{COLUMNS} || 80,
        name_len => 0,
        exit_len => 0,
        time_len => 0,
        multiline => 0,
        current => 'first',
        stable_colors => $param->{stream} ? 1 : 0,
        node_colors => {},
    };

    for my $node (@$nodes) {
        $out->{name_len} = length($node) if length($node) > $out->{name_len};
    }

    return $out;
}

# length without the escape sequences
sub visible_length {
    my ($text) = @_;

    $text =~ s/\e.+?m//g;
    $text =~ s/[^[:print:]]//g;

    return length($text);
}

sub next_color {
    my ($out) = @_;

    my $color = $out->{palette}->{ $out->{current} };
    $out->{current} = $out->{current} eq 'first' ? 'second' : 'first';

    return $color;
}

# while the output of several nodes is interleaved a node has to keep its
# colour, otherwise the lines of one node change colour as they come in
sub node_color {
    my ($out, $node) = @_;

    $out->{node_colors}->{$node} //= next_color($out);

    return $out->{node_colors}->{$node};
}

sub pick_color {
    my ($out, $node) = @_;

    return node_color($out, $node) if $out->{stable_colors};

    return next_color($out);
}

sub header_lines {
    my ($out, $fields) = @_;

    my $palette = $out->{palette};
    my $color = $palette->{first};

    my $text = '';
    for my $field (@$fields) {
        my ($name, $value) = @$field;
        next if !defined($value) || $value eq '';
        $text .= "$color$palette->{strong}$name:$palette->{reset} $value\n";
    }

    return $text;
}

sub note_job {
    my ($out, $job) = @_;

    $out->{name_len} = length($job->{node}) if length($job->{node}) > $out->{name_len};

    my $lines = $job->{lines} // [];
    $out->{multiline} = 1 if scalar(@$lines) > 1;

    my $exit_code = $job->{'exit-code'} // 0;
    if ($exit_code != 0) {
        my $len = length($exit_code);
        $out->{exit_len} = $len if $len > $out->{exit_len};
    }

    if (defined($job->{seconds})) {
        my $len = length(sprintf("%.1f", $job->{seconds}));
        $out->{time_len} = $len if $len > $out->{time_len};
    }

    return;
}

sub format_label {
    my ($out, $job, $color) = @_;

    my $palette = $out->{palette};
    my $exit_code = $job->{'exit-code'} // 0;

    my $label = sprintf("$palette->{strong}%-$out->{name_len}s$palette->{reset}", $job->{node});

    if ($out->{exit_value} || (!defined($out->{exit_value}) && $out->{exit_len})) {
        if ($exit_code || $out->{exit_value}) {
            $label .= sprintf("$color (%$out->{exit_len}d)", $exit_code);
        } else {
            $label .= sprintf("  %$out->{exit_len}s ", '');
        }
    }

    $label .= sprintf(" [%$out->{time_len}.1fs]", $job->{seconds})
        if $out->{times} && defined($job->{seconds});

    return $label;
}

# pvessh style block for the output of one node
sub format_job {
    my ($out, $job) = @_;

    my $palette = $out->{palette};
    my $color = pick_color($out, $job->{node});

    my $lines = $job->{lines} // [];
    $lines = ["-- NO OUTPUT --\n"] if !scalar(@$lines);

    my $label = format_label($out, $job, $color);

    my $text = '';
    if ($out->{separator} || (!defined($out->{separator}) && $out->{multiline})) {
        my $width = visible_length($label) + 8;
        my $dashes = $out->{columns} - $width;
        $dashes = 0 if $dashes < 0;
        $text .= "$color-=< $label$color >=-" . ('-' x $dashes) . "$palette->{reset}\n";
        $text .= join('', @$lines);
    } else {
        $text .= "$color$label$color : $_$palette->{reset}" for @$lines;
    }

    return $text;
}

# one line per node, for tools which report a result instead of output
sub format_status_line {
    my ($out, $job, $columns) = @_;

    my $palette = $out->{palette};
    my $color = pick_color($out, $job->{node});

    my $label = format_label($out, $job, $color);

    my $text = "$color$label$color :";
    $text .= " $_" for grep { defined($_) && $_ ne '' } @$columns;

    return "$text$palette->{reset}\n";
}

# one line of output, labelled with the node it came from
sub format_stream_line {
    my ($out, $node, $line) = @_;

    my $palette = $out->{palette};
    my $color = node_color($out, $node);

    $out->{name_len} = length($node) if length($node) > $out->{name_len};

    $line .= "\n" if $line !~ m/\n$/;

    my $label = sprintf("$palette->{strong}%-$out->{name_len}s$palette->{reset}", $node);

    return "$color$label$color : $line$palette->{reset}";
}

sub human_bytes {
    my ($bytes) = @_;

    return '-' if !defined($bytes);
    return "$bytes B" if $bytes < 1024;

    my @units = ('KiB', 'MiB', 'GiB', 'TiB', 'PiB');
    my $value = $bytes / 1024;
    my $idx = 0;
    while ($value >= 1024 && $idx < $#units) {
        $value /= 1024;
        $idx++;
    }

    return sprintf("%.1f %s", $value, $units[$idx]);
}

# split captured output into lines, keeping the newlines like pvessh does
sub output_lines {
    my ($text) = @_;

    return [] if !defined($text) || $text eq '';

    my @lines = split(/(?<=\n)/, $text);

    return \@lines;
}

sub first_error_line {
    my ($text) = @_;

    for my $line (split(/\n/, $text // '')) {
        next if $line !~ m/\S/;
        next
            if $line !~ m/^(rsync|ssh|pvescp|pvessh)[:\s]|rsync\ error|Permission\ denied|
                          No\ such\ file|Connection\ closed|Host\ key|
                          connection\ unexpectedly\ closed/x;

        $line =~ s/^\s+|\s+$//g;
        return $line;
    }

    my @lines = grep { m/\S/ } split(/\n/, $text // '');
    return undef if !scalar(@lines);

    my $last = $lines[-1];
    $last =~ s/^\s+|\s+$//g;

    return $last;
}

# ----------------------------------------------------------------------------
# shared schema
# ----------------------------------------------------------------------------

my $node_completion = sub { return PVE::Cluster::get_nodelist(); };

sub node_selection_properties {
    my ($local_default_description) = @_;

    return {
        nodes => get_standard_option(
            'pve-node-list',
            {
                description => "Only use these nodes. Defaults to all cluster nodes.",
                optional => 1,
                completion => $node_completion,
            },
        ),
        'skip-nodes' => get_standard_option(
            'pve-node-list',
            {
                description => "Do not use these nodes.",
                optional => 1,
                completion => $node_completion,
            },
        ),
        'local' => {
            description => "Include the local node. $local_default_description",
            type => 'boolean',
            optional => 1,
        },
        force => {
            description => "Also use nodes which the cluster reports as"
                . " offline, and override the safety checks.",
            type => 'boolean',
            default => 0,
            optional => 1,
        },
    };
}

sub execution_properties {
    return {
        parallel => {
            description => "Limit how many nodes are used at the same time."
                . " By default all nodes run at once.",
            type => 'integer',
            minimum => 1,
            optional => 1,
        },
        timeout => {
            description => "Give up on a node after this many seconds.",
            type => 'integer',
            minimum => 1,
            optional => 1,
        },
        'fail-fast' => {
            description => "Do not start further nodes after the first"
                . " failure.",
            type => 'boolean',
            default => 0,
            optional => 1,
        },
        'add-host-keys' => {
            description => "Accept unknown SSH host keys instead of failing.",
            type => 'boolean',
            default => 0,
            optional => 1,
        },
        output => {
            description => "Write the output of each node to '<output>.<node>'"
                . " instead of a temporary file.",
            type => 'string',
            optional => 1,
        },
    };
}

sub output_style_properties {
    return {
        color => {
            description => "Use ANSI colors: never, auto (only on a terminal)"
                . " or always.",
            type => 'string',
            enum => [qw(never auto always)],
            default => 'auto',
            optional => 1,
        },
        'exit-value' => {
            description => "Show the exit value of a node: never, auto (only"
                . " when it is non-zero) or always.",
            type => 'string',
            enum => [qw(never auto always)],
            default => 'auto',
            optional => 1,
        },
        times => {
            description => "Show how long each node took.",
            type => 'boolean',
            default => 0,
            optional => 1,
        },
        header => {
            description => "Print a header with the nodes and what is run.",
            type => 'boolean',
            default => 1,
            optional => 1,
        },
        'no-progress' => {
            description => "Do not report each node while it finishes. The"
                . " summary is still printed, use '--quiet' to suppress that"
                . " as well.",
            type => 'boolean',
            default => 0,
            optional => 1,
        },
    };
}

# ----------------------------------------------------------------------------
# command line helpers
# ----------------------------------------------------------------------------

# CLIHandler's reserved first arguments, which it looks at before any option
# is parsed
my $reserved_commands = { map { $_ => 1 } qw(help verifyapi bashcomplete) };

# Fix up the command line before PVE::JSONSchema::get_options() sees it.
#
# Two things need doing:
#
# 1) PVE registers boolean options as options with an optional value, so
#    Getopt::Long consumes the next argument as their value. 'pvescp push
#    --delete /src /dst' would take '/src' as the value of '--delete' and fail,
#    so the implied '1' is inserted and options may be passed before the
#    positional arguments, the way scp, rsync and ssh allow.
#
# 2) With 'verbatim_args' the positional arguments are a command for another
#    shell, which must not be parsed as options at all: 'pvessh apt install -y
#    pxvdi' has to pass '-y' through, and 'pvessh ls -t /etc' must not fail
#    with '-t is ambiguous (timeout, times)'. PVE configures Getopt::Long to
#    permute, so option parsing does not stop by itself. Inserting '--' before
#    the first argument which is not an option stops it, which is what the
#    'posix_default' of a hand written parser would have done.
#
# Also notes whether the output is meant to be parsed, so that progress output
# can stay out of the way of the formatted result.
sub prepare_cli_args {
    my ($properties, $args, $options) = @_;

    $options //= {};

    my ($booleans, $takes_value) = ({}, {});
    for my $set ($properties, $PVE::RESTHandler::standard_output_options) {
        for my $name (keys %$set) {
            if (($set->{$name}->{type} // '') eq 'boolean') {
                $booleans->{$name} = 1;
            } else {
                $takes_value->{$name} = 1;
            }
        }
    }

    # 'pvessh help' and friends have to reach CLIHandler untouched
    my $verbatim = $options->{verbatim_args}
        && scalar(@$args)
        && !$reserved_commands->{ $args->[0] };

    my $res = [];
    my $idx = 0;
    while ($idx < scalar(@$args)) {
        my $arg = $args->[$idx++];

        # everything behind an explicit '--' is taken as it is
        if ($arg eq '--') {
            push @$res, $arg, @$args[$idx .. $#$args];
            last;
        }

        if ($verbatim && $arg !~ m/^-./) {
            push @$res, '--', $arg, @$args[$idx .. $#$args];
            last;
        }

        push @$res, $arg;

        if ($arg =~ m/^--?([\w-]+)=(.*)$/) {
            $machine_readable = 1 if $1 eq 'output-format' && $2 ne 'text';
            next;
        }

        next if $arg !~ m/^--?([\w-]+)$/;
        my $name = $1;

        if ($booleans->{$name}) {
            my $next = $args->[$idx];
            next if !defined($next);

            my $is_value = $boolean_values->{ lc($next) };
            # 'true', 'false' and 'yes' are commands as well, so as the last
            # argument, like in 'pvessh --ok true', they are what is to be run
            $is_value = 0
                if $verbatim && $idx == $#$args && $next =~ m/^(?:true|false|yes)$/;

            if ($is_value) {
                # consume it, so that it does not start the command
                push @$res, $next;
                $idx++;
            } else {
                push @$res, '1';
            }
            next;
        }

        if ($takes_value->{$name} && $idx < scalar(@$args)) {
            # the value of an option never starts the positional arguments
            my $value = $args->[$idx++];
            $machine_readable = 1 if $name eq 'output-format' && $value ne 'text';
            push @$res, $value;
            next;
        }
    }

    return $res;
}

sub progress_enabled {
    my ($param) = @_;

    return 0 if $machine_readable;
    return 0 if $param->{'no-progress'};

    return 1;
}

1;
