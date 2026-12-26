package PVE::CLI::pvessh;

use strict;
use warnings;

use PVE::CLIFormatter;
use PVE::CLIHandler;
use PVE::ClusterFanout;
use PVE::JSONSchema qw(get_standard_option);
use PVE::RESTHandler;
use PVE::RPCEnvironment;
use PVE::Tools;

use base qw(PVE::CLIHandler);

my $nodename = PVE::ClusterFanout::local_node_name();

sub setup_environment {
    PVE::RPCEnvironment->setup_default_cli_env();
}

# ----------------------------------------------------------------------------
# helpers
# ----------------------------------------------------------------------------

# '{}' in the command is replaced by the node it runs on
sub transform_command {
    my ($command, $node) = @_;

    $command =~ s/\{\}/$node/g;

    return $command;
}

sub build_ssh_command {
    my ($node, $param, $command) = @_;

    my ($info, $ssh_base) = PVE::ClusterFanout::ssh_command_for($node, $param);

    my $cmd = [@$ssh_base];
    push @$cmd, '-q' if $param->{'ssh-quiet'};
    push @$cmd, '-n' if !defined($param->{input});
    push @$cmd, PVE::ClusterFanout::ssh_target($info, $param);
    push @$cmd, transform_command($command, $node);

    return $cmd;
}

# ----------------------------------------------------------------------------
# schema
# ----------------------------------------------------------------------------

my $run_properties = {
    %{ PVE::ClusterFanout::node_selection_properties("Defaults to 1.") },
    %{ PVE::ClusterFanout::execution_properties() },
    %{ PVE::ClusterFanout::output_style_properties() },
    number => {
        description => "Run the command on this many randomly selected nodes"
            . " instead of on all of them.",
        type => 'integer',
        minimum => 1,
        optional => 1,
    },
    sort => {
        description => "Order of the results: by node name, or the order the"
            . " nodes were given in '--nodes'.",
        type => 'string',
        enum => [qw(node user)],
        default => 'node',
        optional => 1,
    },
    stream => {
        description => "Print the output of every node as it is written,"
            . " labelled with the node it came from. Turn this off to collect"
            . " the output and print it per node once a node has finished,"
            . " which is what '--wait', '--sort', '--separator' and '--ok'"
            . " shape. '--ok' turns it off by itself, as it has to know the"
            . " exit code before it can print anything.",
        type => 'boolean',
        default => 1,
        optional => 1,
    },
    wait => {
        description => "With '--stream 0', collect the output of all nodes"
            . " before printing it. Turn this off to see each node as soon as"
            . " it finishes.",
        type => 'boolean',
        default => 1,
        optional => 1,
    },
    separator => {
        description => "Print a separator before the output of a node: never,"
            . " auto (only for multi line output) or always.",
        type => 'string',
        enum => [qw(never auto always)],
        default => 'auto',
        optional => 1,
    },
    ok => {
        description => "Only show nodes where the command succeeded.",
        type => 'boolean',
        default => 0,
        optional => 1,
    },
    input => {
        description => "Use this local file as stdin for the command on every"
            . " node.",
        type => 'string',
        optional => 1,
    },
    user => {
        description => "Connect as this user instead of root.",
        type => 'string',
        default => 'root',
        optional => 1,
    },
    'ssh-quiet' => {
        description => "Pass '-q' to ssh, which silences its warnings.",
        type => 'boolean',
        default => 0,
        optional => 1,
    },
    'dry-run' => {
        description => "Print the ssh command for every node instead of"
            . " running it.",
        type => 'boolean',
        default => 0,
        optional => 1,
    },
};

sub cli_properties {
    return $run_properties;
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
                description => "Result for this node.",
                type => 'string',
                enum => [qw(ok failed skipped)],
            },
            'exit-code' => {
                description => "Exit code of the command.",
                type => 'integer',
                optional => 1,
            },
            seconds => {
                description => "How long the command took.",
                type => 'number',
                optional => 1,
            },
            output => {
                description => "Everything the command wrote to stdout and"
                    . " stderr.",
                type => 'string',
                optional => 1,
            },
            message => {
                description => "Additional information, e.g. why a node was"
                    . " skipped.",
                type => 'string',
                optional => 1,
            },
        },
    },
};

# ----------------------------------------------------------------------------
# the command
# ----------------------------------------------------------------------------

__PACKAGE__->register_method({
    name => 'pvessh',
    path => 'run',
    method => 'POST',
    description => "Run a shell command via ssh on all cluster nodes in"
        . " parallel. Without a command the usable nodes are listed. '{}' in"
        . " the command is replaced by the name of the node it runs on.",
    parameters => {
        additionalProperties => 0,
        properties => {
            %$run_properties,
            'extra-args' => get_standard_option(
                'extra-args',
                { description => "The command to run on every node." },
            ),
        },
    },
    returns => $result_schema,
    code => sub {
        my ($param) = @_;

        die "'--wait 0' and '--sort user' do not work together\n"
            if defined($param->{wait}) && !$param->{wait} && ($param->{sort} // '') eq 'user';

        # '--ok' has to know the exit code of a node before it prints anything
        my $stream = $param->{stream} // 1;
        $stream = 0 if $param->{ok};

        my ($nodes, $skipped) = PVE::ClusterFanout::select_nodes($param, 1);

        $nodes = PVE::ClusterFanout::random_nodes($nodes, $param->{number})
            if $param->{number};

        my $command = join(' ', @{ $param->{'extra-args'} // [] });

        my $text_output = !$PVE::ClusterFanout::machine_readable;
        $stream = 0 if !$text_output;

        my $out = PVE::ClusterFanout::init_output({ %$param, stream => $stream }, $nodes);

        # without a command just report which nodes would be used
        if ($command eq '') {
            print join(' ', @$nodes) . "\n" if $text_output;

            return [
                map { { node => $_, status => 'ok' } } @$nodes,
            ];
        }

        if ($text_output && ($param->{header} // 1)) {
            print PVE::ClusterFanout::header_lines($out, [
                ['Nodes', join(' ', @$nodes)],
                ['User', $param->{user}],
                ['Input', $param->{input}],
                ['Timestamp', $param->{times} ? scalar(localtime) : undef],
                ['Command', $command],
            ]);
            print "\n";
        }

        die "no nodes left - "
            . (scalar(@$skipped) ? "all candidates were skipped" : "the cluster node list is empty")
            . "\n"
            if !scalar(@$nodes);

        my $result = [];

        if ($param->{'dry-run'}) {
            for my $node (@$nodes) {
                my $cmd = build_ssh_command($node, $param, $command);
                my $line = PVE::Tools::cmd2string($cmd);

                push @$result, { node => $node, status => 'ok', output => "$line\n" };

                next if !$text_output;

                print PVE::ClusterFanout::format_job($out, {
                    node => $node,
                    lines => ["$line\n"],
                });
            }

            return $result;
        }

        if (defined($param->{input})) {
            die "no such file '$param->{input}'\n" if !-f $param->{input};
        }

        my $logdir = PVE::ClusterFanout::new_logdir();

        my $jobs = [];
        for my $node (@$nodes) {
            push @$jobs, {
                node => $node,
                cmd => build_ssh_command($node, $param, $command),
                stdin => $param->{input},
                logfile => PVE::ClusterFanout::logfile_for($param, $logdir, $node, 'log'),
            };
        }

        my $wait = $param->{wait} // 1;
        my $finished = [];

        my $on_line = $stream
            ? sub {
                my ($job, $line) = @_;

                $job->{line_count}++;
                print PVE::ClusterFanout::format_stream_line($out, $job->{node}, $line);
            }
            : undef;

        PVE::ClusterFanout::run_jobs(
            $jobs,
            $param,
            sub {
                my ($job) = @_;

                my $entry = {
                    node => $job->{node},
                    seconds => $job->{seconds},
                };

                if (($job->{status} // '') eq 'skipped') {
                    $entry->{status} = 'skipped';
                    $entry->{message} = $job->{message};
                    $job->{lines} = ["-- NOT RUN --\n"];
                } else {
                    my $text = PVE::ClusterFanout::read_logfile($job->{logfile});

                    $entry->{output} = $text;
                    $job->{lines} = PVE::ClusterFanout::output_lines($text);

                    if ($job->{'timed-out'}) {
                        # a killed child exits with a signal and no exit code,
                        # so report the conventional code of a timeout - the
                        # exit code of pvessh itself is taken from here
                        $entry->{status} = 'failed';
                        $entry->{'exit-code'} = 124;
                        $entry->{message} = "timeout after $param->{timeout} seconds";
                        push @{ $job->{lines} }, "-- TIMEOUT --\n";
                    } elsif ($job->{signal}) {
                        $entry->{status} = 'failed';
                        $entry->{'exit-code'} = 128 + $job->{signal};
                        $entry->{message} = "killed by signal $job->{signal}";
                        push @{ $job->{lines} }, "-- KILLED BY SIGNAL $job->{signal} --\n";
                    } else {
                        $entry->{'exit-code'} = $job->{'exit-code'};
                        $entry->{status} = $job->{'exit-code'} == 0 ? 'ok' : 'failed';
                    }

                    $job->{'exit-code'} = $entry->{'exit-code'};
                }

                # run_jobs() needs this for '--fail-fast'
                $job->{status} = $entry->{status};

                PVE::ClusterFanout::note_job($out, $job);

                push @$result, $entry;
                push @$finished, $job;

                return if !$text_output;

                if ($stream) {
                    # the lines were printed as they came in, so only say
                    # something when the result is not obvious from them
                    my $note;
                    if ($job->{status} eq 'skipped') {
                        $note = '-- NOT RUN --';
                    } elsif ($job->{'timed-out'}) {
                        $note = '-- TIMEOUT --';
                    } elsif ($job->{signal}) {
                        $note = "-- killed by signal $job->{signal} --";
                    } elsif (!$job->{line_count}) {
                        $note = '-- NO OUTPUT --';
                    } elsif (($job->{'exit-code'} // 0) != 0) {
                        $note = "-- exit code $job->{'exit-code'} --";
                    } elsif ($out->{times}) {
                        $note = '-- done --';
                    }

                    print PVE::ClusterFanout::format_status_line($out, $job, [$note])
                        if defined($note);

                    return;
                }

                return if $wait;
                return if $param->{ok} && ($job->{'exit-code'} // 0) != 0;

                print PVE::ClusterFanout::format_job($out, $job);
            },
            $on_line,
        );

        if ($text_output && !$stream && $wait) {
            my $by_node = { map { $_->{node} => $_ } @$finished };
            my @order =
                ($param->{sort} // 'node') eq 'user'
                ? @$nodes
                : PVE::ClusterFanout::sort_node_names(@$nodes);

            for my $node (@order) {
                my $job = $by_node->{$node};
                next if !$job;
                next if $param->{ok} && ($job->{'exit-code'} // 0) != 0;

                print PVE::ClusterFanout::format_job($out, $job);
            }
        }

        my $order = {};
        my $idx = 0;
        if (($param->{sort} // 'node') eq 'user') {
            $order->{$_} = $idx++ for @$nodes;
        } else {
            $order->{$_} = $idx++ for PVE::ClusterFanout::sort_node_names(@$nodes);
        }
        $order->{ $_->[0] } //= 1000 + $idx++ for @$skipped;

        push @$result, { node => $_->[0], status => 'skipped', message => $_->[1] } for @$skipped;

        return [
            sort { ($order->{ $a->{node} } // 0) <=> ($order->{ $b->{node} } // 0) } @$result
        ];
    },
});

# pvessh keeps its old exit code: the first non-zero exit code of a node, so
# that 'pvessh systemctl is-active foo' can still be used in a script.
my $print_result = sub {
    my ($result, $schema, $options) = @_;

    if ($options->{quiet}) {
        # nothing to print
    } elsif ($options->{'output-format'} && $options->{'output-format'} ne 'text') {
        PVE::CLIFormatter::print_api_result($result, $schema, undef, $options);
    }
    # the text output was already printed while the nodes finished

    for my $entry (@$result) {
        my $code = $entry->{'exit-code'};
        exit($code) if defined($code) && $code != 0;
    }

    return;
};

our $cmddef = [
    __PACKAGE__, 'pvessh', ['extra-args'], {}, $print_result,
    $PVE::RESTHandler::standard_output_options,
];

1;
