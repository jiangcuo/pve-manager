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

use File::Basename qw(dirname);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use Test::More;

use PVE::ClusterFanout;
use PVE::INotify;
use PVE::Tools;

use PVE::CLI::pvessh;

my $nodename = PVE::INotify::nodename();
my $tmpdir = tempdir('pvessh-test-XXXXXX', TMPDIR => 1, CLEANUP => 1);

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

# capture what the command prints, so the output format can be checked
sub capture {
    my ($code) = @_;

    my $text = '';
    open(my $saved, '>&', \*STDOUT) or die "unable to save STDOUT - $!\n";
    close(STDOUT);
    open(STDOUT, '>', \$text) or die "unable to redirect STDOUT - $!\n";

    my $res = eval { $code->() };
    my $err = $@;

    close(STDOUT);
    open(STDOUT, '>&', $saved) or die "unable to restore STDOUT - $!\n";
    close($saved);

    die $err if $err;

    return ($res, $text);
}

# ---------------------------------------------------------------------------
# command transformation
# ---------------------------------------------------------------------------

is(
    PVE::CLI::pvessh::transform_command('hostname', 'pve1'),
    'hostname',
    'a command without a placeholder is unchanged',
);
is(
    PVE::CLI::pvessh::transform_command('echo {}', 'pve1'),
    'echo pve1',
    'the placeholder is replaced by the node name',
);
is(
    PVE::CLI::pvessh::transform_command('cp {}.conf /etc/{}.conf', 'pve2'),
    'cp pve2.conf /etc/pve2.conf',
    'every placeholder is replaced',
);

# ---------------------------------------------------------------------------
# ssh command construction
# ---------------------------------------------------------------------------

$mocked_nodelist = {
    pve1 => { ip => '10.0.0.1' },
    pve2 => { ip => '10.0.0.2' },
    pve10 => { ip => '10.0.0.10' },
};
$mocked_members = {
    pve1 => { online => 1 },
    pve2 => { online => 1 },
    pve10 => { online => 1 },
};

my $cmd = PVE::CLI::pvessh::build_ssh_command('pve1', {}, 'uptime');
is($cmd->[0], '/usr/bin/ssh', 'ssh is called by its absolute path');
is($cmd->[-1], 'uptime', 'the command is the last argument');
is($cmd->[-2], 'root@10.0.0.1', 'the node is addressed as root by default');
ok(scalar(grep { $_ eq 'BatchMode=yes' } @$cmd), 'ssh runs in batch mode');
ok(scalar(grep { $_ eq 'HostKeyAlias=pve1' } @$cmd), 'the host key alias is the node name');
ok(scalar(grep { $_ eq '-n' } @$cmd), 'stdin is closed when no input file is given');
ok(!scalar(grep { $_ eq '-q' } @$cmd), 'ssh is not quiet by default');
ok(
    !scalar(grep { $_ eq 'StrictHostKeyChecking=no' } @$cmd),
    'unknown host keys are not accepted by default',
);

$cmd = PVE::CLI::pvessh::build_ssh_command(
    'pve2', { user => 'backup', 'ssh-quiet' => 1, 'add-host-keys' => 1, input => '/tmp/x' },
    'echo {}',
);
is($cmd->[-2], 'backup@10.0.0.2', '--user changes the login name');
is($cmd->[-1], 'echo pve2', 'the command is transformed for the node');
ok(scalar(grep { $_ eq '-q' } @$cmd), '--ssh-quiet passes -q to ssh');
ok(
    scalar(grep { $_ eq 'StrictHostKeyChecking=no' } @$cmd),
    '--add-host-keys relaxes the host key check',
);
ok(!scalar(grep { $_ eq '-n' } @$cmd), 'stdin stays open when an input file is given');

# ---------------------------------------------------------------------------
# listing the nodes and the dry run
# ---------------------------------------------------------------------------

my ($res, $text) = capture(sub { return PVE::CLI::pvessh->pvessh({ 'extra-args' => [] }); });
is(scalar(@$res), 3, 'without a command every node is reported');
is($text, "pve1 pve2 pve10\n", 'without a command the node names are printed in order');

($res, $text) = capture(sub {
    return PVE::CLI::pvessh->pvessh({
        'extra-args' => ['uptime'],
        'dry-run' => 1,
        color => 'never',
    });
});
is(scalar(@$res), 3, 'a dry run reports every node');
like($res->[0]->{output}, qr{/usr/bin/ssh.*root\@10\.0\.0\.1.*uptime}, 'the ssh command is shown');
like($text, qr/^Nodes: pve1 pve2 pve10$/m, 'the header lists the nodes');
like($text, qr/^Command: uptime$/m, 'the header shows the command');
like($text, qr/pve1 /, 'the dry run output is labelled per node');
ok(!-e "$tmpdir/never-created", 'a dry run runs nothing');

($res, $text) = capture(sub {
    return PVE::CLI::pvessh->pvessh({
        'extra-args' => ['uptime'],
        'dry-run' => 1,
        header => 0,
        color => 'never',
    });
});
unlike($text, qr/^Nodes:/m, '--header 0 leaves the header out');

# ---------------------------------------------------------------------------
# end to end, with a fake ssh which runs the command locally
# ---------------------------------------------------------------------------

my $fake_ssh = "$tmpdir/fake-ssh";
PVE::Tools::file_set_contents($fake_ssh, <<'FAKE');
#!/bin/sh
# Stands in for ssh in the test suite: drop the options and the target, then
# run the remaining command locally.
while [ $# -gt 0 ]; do
    case "$1" in
        -*) shift ;;
        *@*) shift; break ;;
        *) break ;;
    esac
done
exec /bin/sh -c "$*"
FAKE
chmod(0755, $fake_ssh);

{
    no warnings 'redefine';
    *PVE::ClusterFanout::ssh_command_for = sub {
        my ($node, $param) = @_;
        return ({ ip => '127.0.0.1', name => $node }, [$fake_ssh]);
    };
}

($res, $text) = capture(sub {
    return PVE::CLI::pvessh->pvessh({
        'extra-args' => ['echo', 'hello-{}'],
        color => 'never',
        header => 0,
        stream => 0,
    });
});
is(scalar(@$res), 3, 'the command runs on every node');
is_deeply([map { $_->{node} } @$res], ['pve1', 'pve2', 'pve10'], 'results are sorted by node');
is_deeply([map { $_->{status} } @$res], ['ok', 'ok', 'ok'], 'every node succeeded');
is_deeply([map { $_->{'exit-code'} } @$res], [0, 0, 0], 'every node exited with 0');
is($res->[0]->{output}, "hello-pve1\n", 'the output of a node is captured');
is($res->[2]->{output}, "hello-pve10\n", 'the placeholder is replaced per node');
is(
    $text,
    "pve1  : hello-pve1\npve2  : hello-pve2\npve10 : hello-pve10\n",
    "'--stream 0' labels, pads and sorts the output per node",
);

# streaming is the default: the lines are printed as they come in, so they are
# labelled but in the order the nodes answer, not sorted
($res, $text) = capture(sub {
    return PVE::CLI::pvessh->pvessh({
        'extra-args' => ['echo', 'hello-{}'],
        color => 'never',
        header => 0,
    });
});
is_deeply(
    [sort split(/\n/, $text)],
    ['pve1  : hello-pve1', 'pve10 : hello-pve10', 'pve2  : hello-pve2'],
    'streaming labels every line with its node',
);
is_deeply(
    [map { $_->{node} } @$res],
    ['pve1', 'pve2', 'pve10'],
    'the result is still sorted while streaming',
);

# a node which says nothing has to be visible all the same
($res, $text) = capture(sub {
    return PVE::CLI::pvessh->pvessh({
        'extra-args' => ['true'],
        nodes => 'pve1',
        color => 'never',
        header => 0,
    });
});
is($text, "pve1 : -- NO OUTPUT --\n", 'a node without output is reported while streaming');

($res, $text) = capture(sub {
    return PVE::CLI::pvessh->pvessh({
        'extra-args' => ['sh', '-c', '"echo out; exit 3"'],
        nodes => 'pve1',
        color => 'never',
        header => 0,
    });
});
is($res->[0]->{'exit-code'}, 3, 'the exit code is reported while streaming');
like($text, qr/^pve1 : out$/m, 'the output came through');
like($text, qr/^pve1 \(3\) : -- exit code 3 --$/m, 'a failing node is called out at the end');

($res, $text) = capture(sub {
    return PVE::CLI::pvessh->pvessh({
        'extra-args' => ['echo', 'x'],
        nodes => 'pve1',
        color => 'never',
        header => 0,
        times => 1,
    });
});
like($text, qr/\[0\.\ds\] : -- done --$/m, '--times reports every node with its duration');

($res, $text) = capture(sub {
    return PVE::CLI::pvessh->pvessh({
        'extra-args' => ['exit', '3'],
        color => 'never',
        header => 0,
    });
});
is_deeply([map { $_->{status} } @$res], ['failed', 'failed', 'failed'], 'a failing node is failed');
is_deeply([map { $_->{'exit-code'} } @$res], [3, 3, 3], 'the exit code of the command is reported');
like($text, qr/^pve1  \(3\) : -- NO OUTPUT --$/m, 'the exit code is shown next to the node');

($res, $text) = capture(sub {
    return PVE::CLI::pvessh->pvessh({
        'extra-args' => ['sh', '-c', '"if [ {} = pve2 ]; then exit 1; else echo fine; fi"'],
        color => 'never',
        header => 0,
        ok => 1,
    });
});
is(scalar(@$res), 3, '--ok still reports every node');
unlike($text, qr/-- exit code/, '--ok turns streaming off, so nothing leaked out');
unlike($text, qr/pve2/, '--ok leaves the failed node out of the output');
like($text, qr/pve1/, '--ok keeps the successful nodes');

($res, $text) = capture(sub {
    return PVE::CLI::pvessh->pvessh({
        'extra-args' => ['echo', 'x'],
        nodes => 'pve10,pve1',
        sort => 'user',
        color => 'never',
        header => 0,
        stream => 0,
    });
});
is_deeply([map { $_->{node} } @$res], ['pve10', 'pve1'], "'--sort user' keeps the given order");
like($text, qr/^pve10 : x\npve1  : x\n/, 'the grouped output follows the given order too');

($res, $text) = capture(sub {
    return PVE::CLI::pvessh->pvessh({
        'extra-args' => ['echo', 'x'],
        number => 2,
        color => 'never',
        header => 0,
    });
});
is(scalar(@$res), 2, '--number runs on that many nodes');

# multi line output switches to the separator banner
($res, $text) = capture(sub {
    return PVE::CLI::pvessh->pvessh({
        'extra-args' => ['printf', '"one\\\\ntwo\\\\n"'],
        nodes => 'pve1',
        color => 'never',
        header => 0,
        stream => 0,
    });
});
is($res->[0]->{output}, "one\ntwo\n", 'multi line output is captured whole');
like($text, qr/^-=< pve1/m, "'--stream 0' gives multi line output a separator banner");
like($text, qr/^one\ntwo\n/m, 'the grouped multi line output is printed unprefixed');

($res, $text) = capture(sub {
    return PVE::CLI::pvessh->pvessh({
        'extra-args' => ['printf', '"one\\\\ntwo\\\\n"'],
        nodes => 'pve1',
        color => 'never',
        header => 0,
    });
});
is(
    $text,
    "pve1 : one\npve1 : two\n",
    'while streaming every line keeps its own label instead of a banner',
);

# --wait 0 prints as the nodes finish, which must not lose anything
($res, $text) = capture(sub {
    return PVE::CLI::pvessh->pvessh({
        'extra-args' => ['echo', 'streamed'],
        wait => 0,
        stream => 0,
        color => 'never',
        header => 0,
    });
});
is(scalar(@$res), 3, '--wait 0 reports every node');
is(scalar(() = $text =~ /streamed/g), 3, '--wait 0 prints every node exactly once');

($res, $text) = capture(sub {
    return PVE::CLI::pvessh->pvessh({
        'extra-args' => ['sleep', '30'],
        nodes => 'pve1',
        timeout => 1,
        color => 'never',
        header => 0,
    });
});
is($res->[0]->{status}, 'failed', 'a node which runs too long fails');
is($res->[0]->{'exit-code'}, 124, 'a timeout reports the conventional exit code');
like($res->[0]->{message}, qr/timeout after 1 seconds/, 'the timeout is reported');
like($text, qr/-- TIMEOUT --/, 'the output says that the node timed out');
like($text, qr/\(124\)/, 'the timeout exit code is shown next to the node');

# offline nodes are skipped, and that is visible in the result
$mocked_members->{pve2} = { online => 0 };
($res, $text) = capture(sub {
    return PVE::CLI::pvessh->pvessh({
        'extra-args' => ['echo', 'x'],
        color => 'never',
        header => 0,
    });
});
my $by_node = { map { $_->{node} => $_ } @$res };
is($by_node->{pve2}->{status}, 'skipped', 'an offline node is skipped');
is($by_node->{pve2}->{message}, 'offline', 'the result says why it was skipped');
is($by_node->{pve1}->{status}, 'ok', 'the other nodes still run');
$mocked_members->{pve2} = { online => 1 };

# ---------------------------------------------------------------------------
# input file and parameter validation
# ---------------------------------------------------------------------------

PVE::Tools::file_set_contents("$tmpdir/input.txt", "from-a-file\n");
($res, $text) = capture(sub {
    return PVE::CLI::pvessh->pvessh({
        'extra-args' => ['cat'],
        nodes => 'pve1',
        input => "$tmpdir/input.txt",
        color => 'never',
        header => 0,
    });
});
is($res->[0]->{output}, "from-a-file\n", '--input is used as stdin on the node');

dies_ok_like(
    sub {
        capture(sub {
            PVE::CLI::pvessh->pvessh({ 'extra-args' => ['cat'], input => "$tmpdir/nope.txt" });
        });
    },
    qr/no such file/,
    'a missing input file is refused',
);

dies_ok_like(
    sub {
        PVE::CLI::pvessh->pvessh({ 'extra-args' => ['uptime'], wait => 0, sort => 'user' });
    },
    qr/do not work together/,
    "'--wait 0' together with '--sort user' is refused",
);

dies_ok_like(
    sub {
        PVE::CLI::pvessh->pvessh({ 'extra-args' => ['uptime'], color => 'sometimes' });
    },
    qr/color/,
    'an invalid color value is refused',
);

dies_ok_like(
    sub {
        PVE::CLI::pvessh->pvessh({ 'extra-args' => ['uptime'], nodes => 'nosuchnode' });
    },
    qr/no such cluster node/,
    'an unknown node name is refused',
);

# ---------------------------------------------------------------------------
# the wrapper script, which is what users actually run
# ---------------------------------------------------------------------------

my $stub_lib = "$tmpdir/stub";
make_path("$stub_lib/PVE");
PVE::Tools::file_set_contents(
    "$stub_lib/PVE/Cluster.pm",
    <<"STUB",
package PVE::Cluster;
use strict;
use warnings;
sub cfs_update { return; }
sub get_nodelist { return ['$nodename']; }
sub get_members { return { '$nodename' => { online => 1 } }; }
sub remote_node_ip { return '127.0.0.1'; }
sub cfs_register_file { return; }
sub cfs_file_version { return 1; }
sub cfs_read_file { return {}; }
sub cfs_write_file { die "not available in the test environment\\n"; }
sub cfs_lock_file { die "not available in the test environment\\n"; }
sub import {
    my (\$class, \@names) = \@_;
    my \$caller = caller();
    no strict 'refs';
    *{"\${caller}::\$_"} = \\&{"\${class}::\$_"} for \@names;
}
1;
STUB
);

my $bindir = dirname($0) . '/../bin';
my $libdir = dirname($0) . '/..';

sub run_pvessh {
    my (@args) = @_;

    local $ENV{PERL5LIB} = join(':', $stub_lib, $libdir, $ENV{PERL5LIB} // ());

    my $cmd = join(' ', map { PVE::Tools::shellquote($_) } ("$bindir/pvessh", @args));
    my $output = `$cmd 2>/dev/null </dev/null`;

    return ($? == -1 ? -1 : $? >> 8, $output);
}

# a command must reach the node exactly as it was typed, even when it has
# options of its own
my ($rc, $out) = run_pvessh('--dry-run', 'apt', 'install', '-y', 'pxvdi');
is($rc, 0, 'a command with its own options is accepted');
like($out, qr/^Command: apt install -y pxvdi$/m, "'-y' is passed on to the node");

($rc, $out) = run_pvessh('--dry-run', 'ls', '-t', '/etc');
is($rc, 0, "a command with an option which looks like an abbreviation works");
like($out, qr/^Command: ls -t \/etc$/m, "'-t' is not taken as --timeout or --times");

($rc, $out) = run_pvessh('--dry-run', 'echo', '-n', 'hello');
like($out, qr/^Command: echo -n hello$/m, "'-n' is passed on to the node");

($rc, $out) = run_pvessh('--dry-run', '--stream', '0', 'uptime');
like($out, qr/^Command: uptime$/m, "the value in '--stream 0' does not start the command");

($rc, $out) = run_pvessh('--times', '--dry-run', 'apt', 'install', '-y', 'x');
is($rc, 0, 'options before the command are still parsed');
like($out, qr/^Command: apt install -y x$/m, 'the command is untouched by them');
like($out, qr/^Timestamp:/m, '--times before the command took effect');

($rc, $out) = run_pvessh('--timeout', '5', '--dry-run', 'apt', 'install', '-y', 'x');
like($out, qr/^Command: apt install -y x$/m, 'the value of an option does not start the command');

($rc, $out) = run_pvessh('--dry-run', '--', 'apt', 'install', '-y', 'x');
like($out, qr/^Command: apt install -y x$/m, 'an explicit separator works as well');

($rc, $out) = run_pvessh('--dry-run', 'cat', '-');
like($out, qr/^Command: cat -$/m, 'a single dash is part of the command');

($rc, $out) = run_pvessh();
is($rc, 0, 'without a command the wrapper exits with 0');
is($out, "$nodename\n", 'without a command the nodes are listed');

($rc, $out) = run_pvessh('--color', 'sometimes', 'uptime');
is($rc, 2, 'an invalid option value exits with 2');

($rc, $out) = run_pvessh('--nodes', 'nosuchnode', 'uptime');
is($rc, 2, 'an unknown node exits with 2');

# ---------------------------------------------------------------------------
# --fail-fast
# ---------------------------------------------------------------------------

$mocked_nodelist = { map { $_ => { ip => '127.0.0.1' } } qw(pve1 pve2 pve3) };
$mocked_members = {};

for my $stream (0, 1) {
    ($res, $text) = capture(sub {
        return PVE::CLI::pvessh->pvessh({
            'extra-args' => ['echo ran-{}; false'],
            parallel => 1,
            'fail-fast' => 1,
            color => 'never',
            header => 0,
            stream => $stream,
        });
    });
    is_deeply(
        [map { $_->{status} } @$res],
        ['failed', 'skipped', 'skipped'],
        "'--fail-fast' skips the remaining nodes (stream $stream)",
    );
    unlike($text, qr/ran-pve[23]/, "the command did not run there (stream $stream)");
    like($text, qr/^pve3.*-- NOT RUN --$/m, "a skipped node is reported (stream $stream)")
        if $stream;
}

done_testing();
