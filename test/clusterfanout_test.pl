#!/usr/bin/perl

use strict;
use warnings;

# The cluster file system is not available in a test environment, so provide a
# minimal PVE::Cluster before anything can pull in the real one.
BEGIN {
    $INC{'PVE/Cluster.pm'} = __FILE__;

    package PVE::Cluster;

    sub cfs_update { return; }

    sub get_nodelist {
        return [sort keys %$main::mocked_nodelist];
    }

    sub get_members {
        return $main::mocked_members;
    }

    sub remote_node_ip {
        my ($node) = @_;
        return $main::mocked_nodelist->{$node}->{ip};
    }

    # PVE::RPCEnvironment pulls in PVE::AccessControl, which registers its
    # config files while it is loaded
    sub cfs_register_file { return; }
    sub cfs_read_file { die "not available in the test environment\n"; }
    sub cfs_write_file { die "not available in the test environment\n"; }
    sub cfs_lock_file { die "not available in the test environment\n"; }

    sub import {
        my ($class, @names) = @_;
        my $caller = caller();
        no strict 'refs';
        *{"${caller}::$_"} = \&{"${class}::$_"} for @names;
    }
}

our $mocked_nodelist = {};
our $mocked_members = {};

use File::Temp qw(tempdir);
use Test::More;
use Time::HiRes qw(gettimeofday);

use PVE::ClusterFanout;
use PVE::INotify;
use PVE::Tools;

my $nodename = PVE::INotify::nodename();
my $tmpdir = tempdir('pvefanout-test-XXXXXX', TMPDIR => 1, CLEANUP => 1);

sub dies_ok_like {
    my ($code, $regex, $name) = @_;

    my $ok = !eval { $code->(); 1 };
    my $err = $@ // '';

    if ($ok && $err =~ $regex) {
        pass($name);
    } else {
        fail($name);
        diag($ok ? "wrong error: $err" : "did not die");
    }

    return;
}

# ---------------------------------------------------------------------------
# node names
# ---------------------------------------------------------------------------

is_deeply(
    [PVE::ClusterFanout::sort_node_names(qw(pve10 pve2 pve1 pve5))],
    [qw(pve1 pve2 pve5 pve10)],
    'nodes are sorted by number, not lexically',
);
is_deeply(
    [PVE::ClusterFanout::sort_node_names(qw(node-b2 node-a10 node-a2))],
    [qw(node-a2 node-a10 node-b2)],
    'nodes are sorted by base name first',
);
is_deeply(
    [PVE::ClusterFanout::sort_node_names(qw(beta alpha))],
    [qw(alpha beta)],
    'nodes without a number are sorted by name',
);

# ---------------------------------------------------------------------------
# node selection
# ---------------------------------------------------------------------------

$mocked_nodelist = {
    pve1 => { ip => '10.0.0.1' },
    pve2 => { ip => '10.0.0.2' },
    pve10 => { ip => '10.0.0.10' },
    $nodename => { ip => '127.0.0.1' },
};
$mocked_members = {
    pve1 => { online => 1 },
    pve2 => { online => 0 },
    pve10 => { online => 1 },
    $nodename => { online => 1 },
};

my ($nodes, $skipped) = PVE::ClusterFanout::select_nodes({}, 0);
is_deeply($nodes, ['pve1', 'pve10'], 'offline and local nodes are skipped by default');
is_deeply(
    { map { $_->[0] => $_->[1] } @$skipped },
    { pve2 => 'offline', $nodename => 'local node' },
    'the reason for skipping a node is reported',
);

($nodes, $skipped) = PVE::ClusterFanout::select_nodes({}, 1);
is_deeply(
    [PVE::ClusterFanout::sort_node_names(@$nodes)],
    [PVE::ClusterFanout::sort_node_names('pve1', 'pve10', $nodename)],
    'the local node is included when the tool defaults to it',
);

($nodes, $skipped) = PVE::ClusterFanout::select_nodes({ 'local' => 0 }, 1);
ok(!scalar(grep { $_ eq $nodename } @$nodes), "'--local 0' overrides the default");

($nodes, $skipped) = PVE::ClusterFanout::select_nodes({ nodes => 'pve10,pve1' }, 0);
is_deeply($nodes, ['pve1', 'pve10'], 'explicit nodes are sorted by default');

($nodes, $skipped) = PVE::ClusterFanout::select_nodes({ nodes => 'pve10,pve1', sort => 'user' }, 0);
is_deeply($nodes, ['pve10', 'pve1'], "'--sort user' keeps the given order");

($nodes, $skipped) = PVE::ClusterFanout::select_nodes({ 'skip-nodes' => 'pve1' }, 0);
is_deeply($nodes, ['pve10'], 'skip-nodes removes a node');

($nodes, $skipped) = PVE::ClusterFanout::select_nodes({ force => 1 }, 0);
is_deeply($nodes, ['pve1', 'pve2', 'pve10'], 'force also uses offline nodes');

dies_ok_like(
    sub { PVE::ClusterFanout::select_nodes({ nodes => 'nosuchnode' }, 0) },
    qr/no such cluster node/,
    'unknown node names are refused',
);

my $picked = PVE::ClusterFanout::random_nodes(['a', 'b', 'c', 'd'], 2);
is(scalar(@$picked), 2, 'random_nodes returns the requested number of nodes');
is(scalar(keys %{ { map { $_ => 1 } @$picked } }), 2, 'random_nodes does not repeat a node');
is_deeply(
    PVE::ClusterFanout::random_nodes(['a', 'b'], 5),
    ['a', 'b'],
    'random_nodes returns everything if asked for more than there is',
);

# ---------------------------------------------------------------------------
# ternary options
# ---------------------------------------------------------------------------

is(PVE::ClusterFanout::parse_ternary('never'), 0, "'never' is off");
is(PVE::ClusterFanout::parse_ternary('always'), 1, "'always' is on");
is(PVE::ClusterFanout::parse_ternary('auto'), undef, "'auto' is undecided");
is(PVE::ClusterFanout::parse_ternary(undef), undef, 'an unset option is undecided');
is(PVE::ClusterFanout::parse_ternary('YES'), 1, 'the value is case insensitive');
dies_ok_like(
    sub { PVE::ClusterFanout::parse_ternary('sometimes') },
    qr/invalid value/,
    'an invalid ternary value is refused',
);

# ---------------------------------------------------------------------------
# argument preparation
# ---------------------------------------------------------------------------

my $props = {
    flag => { type => 'boolean' },
    count => { type => 'integer' },
};

is_deeply(
    PVE::ClusterFanout::prepare_cli_args($props, ['--flag', '/src/', '/dst']),
    ['--flag', '1', '/src/', '/dst'],
    'a boolean before a positional argument gets its implied value',
);
is_deeply(
    PVE::ClusterFanout::prepare_cli_args($props, ['--count', '4', '/src/']),
    ['--count', '4', '/src/'],
    'an option which takes a value is left alone',
);
is_deeply(
    PVE::ClusterFanout::prepare_cli_args($props, ['--flag', '0', '/src/']),
    ['--flag', '0', '/src/'],
    'an explicit boolean value is kept',
);
is_deeply(
    PVE::ClusterFanout::prepare_cli_args($props, ['--flag=1', '/src/']),
    ['--flag=1', '/src/'],
    'the --option=value form is kept',
);
is_deeply(
    PVE::ClusterFanout::prepare_cli_args($props, ['--quiet', '/src/']),
    ['--quiet', '1', '/src/'],
    'the standard output options are normalized too',
);

# with verbatim_args the positional arguments are a command for another shell,
# which must not be parsed as options of the tool itself
is_deeply(
    PVE::ClusterFanout::prepare_cli_args(
        $props, ['apt', 'install', '-y', 'pxvdi'], { verbatim_args => 1 },
    ),
    ['--', 'apt', 'install', '-y', 'pxvdi'],
    'the command is separated from the options',
);
is_deeply(
    PVE::ClusterFanout::prepare_cli_args($props, ['ls', '-t', '/etc'], { verbatim_args => 1 }),
    ['--', 'ls', '-t', '/etc'],
    'an option of the command is not treated as an abbreviation',
);
is_deeply(
    PVE::ClusterFanout::prepare_cli_args(
        $props, ['--flag', 'apt', 'install', '-y', 'x'], { verbatim_args => 1 },
    ),
    ['--flag', '1', '--', 'apt', 'install', '-y', 'x'],
    'options before the command are still parsed',
);
is_deeply(
    PVE::ClusterFanout::prepare_cli_args(
        $props, ['--count', '5', 'ls', '-t'], { verbatim_args => 1 },
    ),
    ['--count', '5', '--', 'ls', '-t'],
    'the value of an option does not start the command',
);
is_deeply(
    PVE::ClusterFanout::prepare_cli_args(
        $props, ['--', '--flag', '-y'], { verbatim_args => 1 },
    ),
    ['--', '--flag', '-y'],
    'an explicit separator is kept as it is',
);
is_deeply(
    PVE::ClusterFanout::prepare_cli_args($props, ['cat', '-'], { verbatim_args => 1 }),
    ['--', 'cat', '-'],
    'a single dash is part of the command',
);
is_deeply(
    PVE::ClusterFanout::prepare_cli_args($props, [], { verbatim_args => 1 }),
    [],
    'an empty command line stays empty',
);
for my $reserved (qw(help verifyapi bashcomplete)) {
    is_deeply(
        PVE::ClusterFanout::prepare_cli_args($props, [$reserved], { verbatim_args => 1 }),
        [$reserved],
        "'$reserved' reaches CLIHandler untouched",
    );
}
is_deeply(
    PVE::ClusterFanout::prepare_cli_args($props, ['/src/', '/dst', '--flag']),
    ['/src/', '/dst', '--flag'],
    'without verbatim_args the positional arguments are not separated',
);

is($PVE::ClusterFanout::machine_readable, 0, 'text output is the default');
PVE::ClusterFanout::prepare_cli_args($props, ['--output-format', 'text', 'cmd']);
is($PVE::ClusterFanout::machine_readable, 0, "'--output-format text' stays text");
PVE::ClusterFanout::prepare_cli_args($props, ['--output-format', 'json', 'cmd']);
is($PVE::ClusterFanout::machine_readable, 1, "'--output-format json' is machine readable");

$PVE::ClusterFanout::machine_readable = 0;
PVE::ClusterFanout::prepare_cli_args($props, ['--output-format=yaml', 'cmd']);
is($PVE::ClusterFanout::machine_readable, 1, 'the --output-format=value form is detected');

$PVE::ClusterFanout::machine_readable = 0;
ok(PVE::ClusterFanout::progress_enabled({}), 'progress is on by default');
ok(!PVE::ClusterFanout::progress_enabled({ 'no-progress' => 1 }), "'--no-progress' turns it off");
$PVE::ClusterFanout::machine_readable = 1;
ok(!PVE::ClusterFanout::progress_enabled({}), 'machine readable output turns progress off');
$PVE::ClusterFanout::machine_readable = 0;

# ---------------------------------------------------------------------------
# the parallel job runner
# ---------------------------------------------------------------------------

sub make_jobs {
    my ($count, $shell) = @_;

    my $jobs = [];
    for my $idx (1 .. $count) {
        push @$jobs, {
            node => "node$idx",
            cmd => ['sh', '-c', $shell],
            logfile => "$tmpdir/job$idx.log",
        };
    }

    return $jobs;
}

my $done = [];
my $collect = sub { push @$done, $_[0]; };

$done = [];
PVE::ClusterFanout::run_jobs(make_jobs(4, 'exit 0'), { parallel => 2 }, $collect);
is(scalar(@$done), 4, 'every job is run');
is_deeply(
    [sort map { $_->{node} } @$done],
    ['node1', 'node2', 'node3', 'node4'],
    'every job is reported back exactly once',
);
is_deeply([map { $_->{'exit-code'} } @$done], [0, 0, 0, 0], 'exit codes are collected');

$done = [];
PVE::ClusterFanout::run_jobs(make_jobs(3, 'exit 23'), { parallel => 3 }, $collect);
is_deeply([map { $_->{'exit-code'} } @$done], [23, 23, 23], 'non zero exit codes are reported');

my $start = gettimeofday();
$done = [];
PVE::ClusterFanout::run_jobs(make_jobs(4, 'sleep 1'), { parallel => 2 }, $collect);
my $limited = sprintf("%.1f", gettimeofday() - $start);
is(scalar(@$done), 4, 'all jobs finish with a concurrency limit');
ok($limited >= 1.9, "parallel => 2 runs 4 one second jobs in two rounds (took ${limited}s)");

$start = gettimeofday();
$done = [];
PVE::ClusterFanout::run_jobs(make_jobs(8, 'sleep 1'), {}, $collect);
my $unlimited = sprintf("%.1f", gettimeofday() - $start);
is(scalar(@$done), 8, 'all jobs finish without a concurrency limit');
ok($unlimited < 1.9, "8 one second jobs run at once by default (took ${unlimited}s)");

$done = [];
PVE::ClusterFanout::run_jobs(make_jobs(2, 'sleep 30'), { parallel => 2, timeout => 1 }, $collect);
is(scalar(@$done), 2, 'timed out jobs are still reported');
ok($done->[0]->{'timed-out'}, 'a timed out job is marked');
ok($done->[0]->{signal}, 'a timed out job was killed by a signal');

$done = [];
PVE::ClusterFanout::run_jobs(
    make_jobs(4, 'exit 1'),
    { parallel => 1, 'fail-fast' => 1 },
    sub {
        my ($job) = @_;
        $job->{status} = 'failed'
            if defined($job->{'exit-code'}) && $job->{'exit-code'} != 0;
        push @$done, { node => $job->{node}, status => $job->{status} };
    },
);
is(scalar(@$done), 4, 'fail-fast still reports every job');
is($done->[0]->{status}, 'failed', 'the first job failed');
is_deeply(
    [map { $_->{status} } @$done[1 .. 3]],
    ['skipped', 'skipped', 'skipped'],
    'fail-fast skips the queued jobs',
);

$done = [];
PVE::ClusterFanout::run_jobs(
    make_jobs(1, 'echo captured-stdout; echo captured-stderr >&2'), {}, $collect,
);
my $log = PVE::ClusterFanout::read_logfile($done->[0]->{logfile});
like($log, qr/captured-stdout/, 'stdout of a job is captured');
like($log, qr/captured-stderr/, 'stderr of a job is captured');

PVE::Tools::file_set_contents("$tmpdir/stdin.txt", "from-stdin\n");
$done = [];
PVE::ClusterFanout::run_jobs(
    [{
        node => 'node1',
        cmd => ['cat'],
        stdin => "$tmpdir/stdin.txt",
        logfile => "$tmpdir/stdin.log",
    }],
    {},
    $collect,
);
is(
    PVE::ClusterFanout::read_logfile("$tmpdir/stdin.log"),
    "from-stdin\n",
    'a job can be given a file as stdin',
);

is(PVE::ClusterFanout::read_logfile("$tmpdir/nope.log"), '', 'a missing log file reads as empty');

# ---------------------------------------------------------------------------
# streaming the output while a job runs
# ---------------------------------------------------------------------------

my $lines = [];
my $collect_line = sub {
    my ($job, $line) = @_;
    push @$lines, [$job->{node}, $line];
};

$lines = [];
$done = [];
PVE::ClusterFanout::run_jobs(
    [{
        node => 'node1',
        cmd => ['sh', '-c', 'echo first; echo second'],
        logfile => "$tmpdir/stream1.log",
    }],
    {},
    $collect,
    $collect_line,
);
is_deeply(
    $lines,
    [['node1', "first\n"], ['node1', "second\n"]],
    'every line is handed over in order, with its newline',
);
is(
    PVE::ClusterFanout::read_logfile("$tmpdir/stream1.log"),
    "first\nsecond\n",
    'the log file is written while streaming',
);

$lines = [];
$done = [];
PVE::ClusterFanout::run_jobs(
    [{
        node => 'node1',
        cmd => ['printf', 'no newline at the end'],
        logfile => "$tmpdir/stream2.log",
    }],
    {},
    $collect,
    $collect_line,
);
is_deeply(
    $lines,
    [['node1', 'no newline at the end']],
    'a last line without a newline is handed over as well',
);

# the point of all this: a line must arrive while the job is still running
$lines = [];
$done = [];
my $first_line_at;
my $finished_at;
$start = gettimeofday();
PVE::ClusterFanout::run_jobs(
    [{
        node => 'node1',
        cmd => ['sh', '-c', 'echo early; sleep 2; echo late'],
        logfile => "$tmpdir/stream3.log",
    }],
    {},
    sub { $finished_at //= gettimeofday() - $start; push @$done, $_[0]; },
    sub {
        my ($job, $line) = @_;
        $first_line_at //= gettimeofday() - $start;
        push @$lines, [$job->{node}, $line];
    },
);
ok(
    defined($first_line_at) && $first_line_at < 1,
    sprintf("a line arrives while the job runs (after %.1fs)", $first_line_at // -1),
);
ok(
    defined($finished_at) && $finished_at >= 1.9,
    sprintf("the job itself only finishes later (after %.1fs)", $finished_at // -1),
);
is(scalar(@$lines), 2, 'both lines arrived');

# the same with two jobs, whose lines interleave
$lines = [];
$done = [];
PVE::ClusterFanout::run_jobs(
    [
        map {
            {
                node => "node$_",
                cmd => ['sh', '-c', "echo start-$_; sleep 1; echo end-$_"],
                logfile => "$tmpdir/stream-both-$_.log",
            }
        } (1, 2)
    ],
    {},
    $collect,
    $collect_line,
);
is(scalar(@$lines), 4, 'every line of both jobs arrived');
is_deeply(
    [sort map { $_->[1] } @$lines],
    ["end-1\n", "end-2\n", "start-1\n", "start-2\n"],
    'no line is lost when two jobs write at the same time',
);
is_deeply(
    [sort map { $_->[0] } @$lines],
    ['node1', 'node1', 'node2', 'node2'],
    'every line is attributed to the job it came from',
);

# a timed out job must still hand over what it managed to write
$lines = [];
$done = [];
PVE::ClusterFanout::run_jobs(
    [{
        node => 'node1',
        cmd => ['sh', '-c', 'echo before-the-timeout; sleep 30'],
        logfile => "$tmpdir/stream4.log",
    }],
    { timeout => 1 },
    $collect,
    $collect_line,
);
is_deeply(
    $lines, [['node1', "before-the-timeout\n"]], 'the output before a timeout is not lost',
);
ok($done->[0]->{'timed-out'}, 'the job is still marked as timed out');

# stable colours, so that interleaved lines keep their node's colour
my $stream_out = PVE::ClusterFanout::init_output({ color => 'always', stream => 1 }, ['pve1', 'pve2']);
my $one = PVE::ClusterFanout::format_stream_line($stream_out, 'pve1', "a\n");
my $two = PVE::ClusterFanout::format_stream_line($stream_out, 'pve2', "b\n");
my $again = PVE::ClusterFanout::format_stream_line($stream_out, 'pve1', "c\n");
like($one, qr/\e\[36m/, 'the first node gets the first colour');
like($two, qr/\e\[94m/, 'the second node gets the second colour');
like($again, qr/\e\[36m/, 'a node keeps its colour for its next line');

my $plain_stream = PVE::ClusterFanout::init_output({ color => 'never', stream => 1 }, ['pve1', 'pve-long']);
is(
    PVE::ClusterFanout::format_stream_line($plain_stream, 'pve1', "hello\n"),
    "pve1     : hello\n",
    'a streamed line is labelled with the padded node name',
);
is(
    PVE::ClusterFanout::format_stream_line($plain_stream, 'pve1', 'no newline'),
    "pve1     : no newline\n",
    'a streamed line without a newline gets one',
);

# ---------------------------------------------------------------------------
# log file names
# ---------------------------------------------------------------------------

is(
    PVE::ClusterFanout::logfile_for({}, '/tmp/x', 'pve1', 'log'),
    '/tmp/x/pve1.log',
    'without --output the log stays in the temporary directory',
);
is(
    PVE::ClusterFanout::logfile_for({ output => '/var/tmp/run' }, '/tmp/x', 'pve1', 'log'),
    '/var/tmp/run.pve1',
    '--output names the log file per node',
);
is(
    PVE::ClusterFanout::logfile_for({ output => '/var/tmp/run' }, '/tmp/x', 'pve1', 'probe'),
    '/tmp/x/pve1.probe',
    '--output does not catch the internal pre-check output',
);

# ---------------------------------------------------------------------------
# formatting
# ---------------------------------------------------------------------------

is(PVE::ClusterFanout::human_bytes(0), '0 B', 'human_bytes for zero');
is(PVE::ClusterFanout::human_bytes(1023), '1023 B', 'human_bytes below one KiB');
is(PVE::ClusterFanout::human_bytes(1024 * 1024), '1.0 MiB', 'human_bytes for one MiB');
is(PVE::ClusterFanout::human_bytes(undef), '-', 'human_bytes for undefined');

is_deeply(PVE::ClusterFanout::output_lines(undef), [], 'no output means no lines');
is_deeply(PVE::ClusterFanout::output_lines(''), [], 'empty output means no lines');
is_deeply(
    PVE::ClusterFanout::output_lines("a\nb\n"),
    ["a\n", "b\n"],
    'output is split into lines which keep their newline',
);
is_deeply(
    PVE::ClusterFanout::output_lines("no newline"),
    ["no newline"],
    'a last line without a newline is kept',
);

is(
    PVE::ClusterFanout::first_error_line("noise\nrsync: [sender] failed: No such file\n"),
    'rsync: [sender] failed: No such file',
    'the error line is picked out of the output',
);
is(
    PVE::ClusterFanout::first_error_line("only one line\n"),
    'only one line',
    'without a known error the last line is used',
);
is(PVE::ClusterFanout::first_error_line("\n\n"), undef, 'empty output has no error line');

is(PVE::ClusterFanout::visible_length("\e[36mpve1\e[0m"), 4, 'escape sequences do not count');

my $plain = PVE::ClusterFanout::init_output({ color => 'never' }, ['pve1', 'pve-long']);
is($plain->{name_len}, 8, 'the label width comes from the longest node name');

is(
    PVE::ClusterFanout::header_lines($plain, [['Nodes', 'pve1 pve2'], ['User', undef]]),
    "Nodes: pve1 pve2\n",
    'the header skips fields which are not set',
);

my $job = { node => 'pve1', 'exit-code' => 0, seconds => 1.2, lines => ["hello\n"] };
PVE::ClusterFanout::note_job($plain, $job);
is(
    PVE::ClusterFanout::format_job($plain, $job),
    "pve1     : hello\n",
    'single line output is prefixed with the padded node name',
);

$job = { node => 'pve1', 'exit-code' => 3, seconds => 1.2, lines => ["bad\n"] };
PVE::ClusterFanout::note_job($plain, $job);
like(
    PVE::ClusterFanout::format_job($plain, $job),
    qr/^pve1     \(3\) : bad$/m,
    'a non zero exit code is shown next to the node name',
);

$job = { node => 'pve1', 'exit-code' => 0, seconds => 1.2, lines => ["one\n", "two\n"] };
PVE::ClusterFanout::note_job($plain, $job);
my $block = PVE::ClusterFanout::format_job($plain, $job);
like($block, qr/^-=< pve1/, 'multi line output gets a separator banner');
like($block, qr/^one\ntwo\n/m, 'multi line output is printed as it came');

$job = { node => 'pve1', 'exit-code' => 0, lines => [] };
like(
    PVE::ClusterFanout::format_job($plain, $job),
    qr/-- NO OUTPUT --/,
    'a node without output says so',
);

my $timed = PVE::ClusterFanout::init_output({ color => 'never', times => 1 }, ['pve1']);
$job = { node => 'pve1', 'exit-code' => 0, seconds => 2.5, lines => ["x\n"] };
PVE::ClusterFanout::note_job($timed, $job);
like(
    PVE::ClusterFanout::format_job($timed, $job),
    qr/\[2\.5s\]/,
    '--times shows how long the node took',
);

# once a node had a non zero exit code the column is reserved on every label,
# so that the output stays aligned
like(
    PVE::ClusterFanout::format_label($plain, { node => 'pve2', 'exit-code' => 0 }, ''),
    qr/^pve2 {8}$/,
    'the exit code column stays reserved on the labels of the other nodes',
);

# the same goes for the separator: once one node had multi line output, every
# node gets the banner so the output stays readable
like(
    PVE::ClusterFanout::format_job($plain, { node => 'pve2', 'exit-code' => 0, lines => ["y\n"] }),
    qr/^-=< pve2\s+>=-/m,
    'the separator style is kept for the other nodes',
);

my $fresh = PVE::ClusterFanout::init_output({ color => 'never' }, ['pve1', 'pve-long']);
is(
    PVE::ClusterFanout::format_status_line($fresh, { node => 'pve1' }, ['ok', '1.0 MiB']),
    "pve1     : ok 1.0 MiB\n",
    'a status line lists its columns after the node name',
);
is(
    PVE::ClusterFanout::format_status_line($fresh, { node => 'pve1' }, ['skipped', undef]),
    "pve1     : skipped\n",
    'a status line skips empty columns',
);

my $colored = PVE::ClusterFanout::init_output({ color => 'always' }, ['pve1', 'pve2']);
my $first = PVE::ClusterFanout::format_job($colored, { node => 'pve1', lines => ["a\n"] });
my $second = PVE::ClusterFanout::format_job($colored, { node => 'pve2', lines => ["b\n"] });
like($first, qr/\e\[36m/, 'the first node uses the first color');
like($second, qr/\e\[94m/, 'the next node uses the second color');
unlike(
    PVE::ClusterFanout::format_job($plain, { node => 'pve1', lines => ["a\n"] }),
    qr/\e\[/,
    "'--color never' emits no escape sequences",
);

# ---------------------------------------------------------------------------
# explicit values of booleans in front of a command
# ---------------------------------------------------------------------------

for my $case (
    [['--flag', '0', 'uptime', '-p'], ['--flag', '0', '--', 'uptime', '-p'], 'an explicit value'],
    [['--flag', 'false', 'uptime'], ['--flag', 'false', '--', 'uptime'], "'false' and a command"],
    [['--flag', 'true'], ['--flag', '1', '--', 'true'], "'true' as the command"],
    [['--flag', '0'], ['--flag', '0'], 'an explicit value without a command'],
) {
    my ($args, $expected, $name) = @$case;
    is_deeply(
        PVE::ClusterFanout::prepare_cli_args($props, $args, { verbatim_args => 1 }),
        $expected,
        "verbatim: $name",
    );
}

my $long = ('x' x 99 . "\n") x 20000;
PVE::Tools::file_set_contents("$tmpdir/long.log", $long);
ok(
    PVE::ClusterFanout::read_logfile("$tmpdir/long.log") eq $long,
    'an output of more than 1 MiB is read completely',
);
is(PVE::ClusterFanout::read_logfile("$tmpdir/missing.log"), '', 'a missing log file is empty');

done_testing();
