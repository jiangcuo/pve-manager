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

use PVE::INotify;
use PVE::Tools;

use PVE::CLI::pvescp;

my $nodename = PVE::INotify::nodename();

my $quiet = { 'no-progress' => 1, 'skip-space-check' => 1 };

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------

sub dies_ok_like {
    my ($code, $regex, $name) = @_;

    my $ok = !eval {
        local $SIG{__WARN__} = sub { };
        $code->();
        1;
    };
    my $err = $@ // '';

    if ($ok && $err =~ $regex) {
        pass($name);
    } else {
        fail($name);
        diag($ok ? "wrong error: $err" : "did not die");
    }

    return;
}

sub lives_ok_quiet {
    my ($code, $name) = @_;

    my $res = eval {
        local $SIG{__WARN__} = sub { };
        $code->();
    };
    if ($@) {
        fail($name);
        diag("died: $@");
    } else {
        pass($name);
    }

    return $res;
}

sub run_snippet {
    my ($snippet) = @_;

    my $out = '';
    PVE::Tools::run_command(
        ['sh', '-c', $snippet],
        outfunc => sub { $out .= "$_[0]\n" },
        errfunc => sub { },
    );

    return $out;
}

sub has_option {
    my ($list, $option) = @_;

    return scalar(grep { $_ eq $option } @$list);
}

# ---------------------------------------------------------------------------
# paths
# ---------------------------------------------------------------------------

is(PVE::CLI::pvescp::normalize_path('/foo//bar/'), '/foo/bar', 'normalize_path collapses and strips');
is(PVE::CLI::pvescp::normalize_path('/'), '/', 'normalize_path keeps root');
is(PVE::CLI::pvescp::normalize_path('/foo/'), '/foo', 'normalize_path strips trailing slash');

ok(PVE::CLI::pvescp::is_below('/etc/pve', '/etc/pve'), 'is_below matches identical paths');
ok(PVE::CLI::pvescp::is_below('/etc/pve/nodes/x', '/etc/pve'), 'is_below matches subdirectory');
ok(!PVE::CLI::pvescp::is_below('/etc/pvex', '/etc/pve'), 'is_below does not match name prefix');
ok(!PVE::CLI::pvescp::is_below('/etc', '/etc/pve'), 'is_below does not match parent');

# ---------------------------------------------------------------------------
# target guards
# ---------------------------------------------------------------------------

dies_ok_like(
    sub { PVE::CLI::pvescp::check_target_path('opt/foo', {}, 'remote') },
    qr/must be absolute/,
    'a relative target is refused',
);

dies_ok_like(
    sub { PVE::CLI::pvescp::check_target_path('/etc/pve/foo', {}, 'remote') },
    qr/cluster file system/,
    'a target inside /etc/pve is refused',
);

lives_ok_quiet(
    sub { PVE::CLI::pvescp::check_target_path('/etc/pve/foo', { force => 1 }, 'remote') },
    'a target inside /etc/pve is allowed with --force',
);

dies_ok_like(
    sub { PVE::CLI::pvescp::check_target_path('/', {}, 'remote') },
    qr/overwrite the system/,
    'the root directory is refused as target',
);

for my $virtual (qw(/dev /proc /sys)) {
    dies_ok_like(
        sub { PVE::CLI::pvescp::check_target_path($virtual, {}, 'remote') },
        qr/virtual file system/,
        "$virtual is refused as target",
    );
}

lives_ok_quiet(
    sub { PVE::CLI::pvescp::check_target_path('/', { force => 1 }, 'remote') },
    'the root directory is allowed with --force',
);

# ordinary system directories have to stay usable
is(
    PVE::CLI::pvescp::check_target_path('/etc/', {}, 'remote'),
    '/etc',
    '/etc is a normal target and gets normalized',
);
is(PVE::CLI::pvescp::check_target_path('/usr', {}, 'remote'), '/usr', '/usr is a normal target');
is(
    PVE::CLI::pvescp::check_target_path('/usr/local/bin/', {}, 'remote'),
    '/usr/local/bin',
    'a subdirectory is a normal target',
);
is(
    PVE::CLI::pvescp::check_target_path('/var/lib/vz/template/iso', {}, 'remote'),
    '/var/lib/vz/template/iso',
    'a deep target below /var is allowed',
);
is(
    PVE::CLI::pvescp::check_target_path('/dev/shm/scratch', {}, 'remote'),
    '/dev/shm/scratch',
    'a subdirectory of a virtual file system is allowed',
);

# --delete is guarded by the confirmation only, not by the target path
lives_ok_quiet(
    sub { PVE::CLI::pvescp::check_target_path('/opt', { delete => 1 }, 'remote') },
    '--delete is allowed for a first level target',
);
lives_ok_quiet(
    sub { PVE::CLI::pvescp::check_target_path('/etc', { delete => 1 }, 'remote') },
    '--delete is allowed for a system directory',
);

# ---------------------------------------------------------------------------
# rsync options
# ---------------------------------------------------------------------------

my $opts = PVE::CLI::pvescp::rsync_base_options({});
ok(has_option($opts, '--archive'), 'rsync uses --archive by default');
ok(has_option($opts, '--protect-args'), 'rsync protects file names');
ok(has_option($opts, '--stats'), 'rsync reports statistics');
ok(!has_option($opts, '--delete'), 'rsync does not delete by default');
ok(!has_option($opts, '--ignore-existing'), 'the default does not skip existing files');

ok(
    has_option(PVE::CLI::pvescp::rsync_base_options({ overwrite => 'never' }), '--ignore-existing'),
    "overwrite 'never' maps to --ignore-existing",
);
ok(
    has_option(PVE::CLI::pvescp::rsync_base_options({ overwrite => 'newer' }), '--update'),
    "overwrite 'newer' maps to --update",
);
ok(
    has_option(PVE::CLI::pvescp::rsync_base_options({ overwrite => 'checksum' }), '--checksum'),
    "overwrite 'checksum' maps to --checksum",
);
ok(
    has_option(PVE::CLI::pvescp::rsync_base_options({ overwrite => 'always' }), '--ignore-times'),
    "overwrite 'always' maps to --ignore-times",
);

$opts = PVE::CLI::pvescp::rsync_base_options({
    backup => 1,
    delete => 1,
    compress => 1,
    mkdir => 1,
    'dry-run' => 1,
    bwlimit => 2048,
    exclude => ['*.tmp', 'cache/'],
    'rsync-opt' => ['--no-perms'],
});
ok(has_option($opts, '--backup'), 'backup adds --backup');
ok(has_option($opts, '--suffix=.bak~'), 'backup uses the default suffix');
ok(has_option($opts, '--delete'), 'delete adds --delete');
ok(has_option($opts, '--compress'), 'compress adds --compress');
ok(has_option($opts, '--mkpath'), 'mkdir adds --mkpath');
ok(has_option($opts, '--dry-run'), 'dry-run adds --dry-run');
ok(has_option($opts, '--bwlimit=2048'), 'bwlimit is passed through');
ok(has_option($opts, '--exclude=*.tmp'), 'the first exclude pattern is passed through');
ok(has_option($opts, '--exclude=cache/'), 'the second exclude pattern is passed through');
ok(has_option($opts, '--no-perms'), 'extra rsync options are passed through');

is(
    PVE::CLI::pvescp::rsync_base_options({ backup => 1, 'backup-suffix' => '.old' })->[-1],
    '--suffix=.old',
    'a custom backup suffix is used',
);

# ---------------------------------------------------------------------------
# rsync output parsing
# ---------------------------------------------------------------------------

my $stats = <<'STATS';
sending incremental file list
./
a.txt

Number of files: 2 (reg: 1, dir: 1)
Total transferred file size: 1,234 bytes
sent 1,357 bytes  received 42 bytes  2,798.00 bytes/sec
STATS

is(PVE::CLI::pvescp::parse_transferred_bytes($stats, 'push'), 1357, 'push reports sent bytes');
is(PVE::CLI::pvescp::parse_transferred_bytes($stats, 'pull'), 42, 'pull reports received bytes');
is(
    PVE::CLI::pvescp::parse_transferred_bytes($stats, 'push', 1),
    1234,
    'a dry run reports the size which would be transferred',
);
is(PVE::CLI::pvescp::parse_transferred_bytes('nothing useful', 'push'), undef, 'no stats, no bytes');

# ---------------------------------------------------------------------------
# shell snippets, run for real
# ---------------------------------------------------------------------------

my $tmpdir = tempdir('pvescp-test-XXXXXX', TMPDIR => 1, CLEANUP => 1);

make_path("$tmpdir/src/sub");
PVE::Tools::file_set_contents("$tmpdir/src/a.txt", "hello\n");
PVE::Tools::file_set_contents("$tmpdir/src/sub/b.txt", "world\n");

like(
    run_snippet(PVE::CLI::pvescp::avail_snippet("$tmpdir/does/not/exist/yet")),
    qr/PVESCP_AVAIL=\d+/,
    'the space snippet walks up to an existing directory',
);
like(
    run_snippet(PVE::CLI::pvescp::avail_snippet("$tmpdir/with space/dir")),
    qr/PVESCP_AVAIL=\d+/,
    'the space snippet handles paths with spaces',
);
like(
    run_snippet(PVE::CLI::pvescp::size_snippet(["$tmpdir/src"])),
    qr/PVESCP_SIZE=\d+/,
    'the size snippet reports the source size',
);
like(
    run_snippet(PVE::CLI::pvescp::size_snippet(["$tmpdir/missing"])),
    qr/PVESCP_MISSING=1/,
    'the size snippet reports a missing source',
);

is(PVE::CLI::pvescp::local_source_size(["$tmpdir/src/a.txt"]), 6, 'the local source size is read');
ok(PVE::CLI::pvescp::local_free_space($tmpdir) > 0, 'the local free space is read');

# ---------------------------------------------------------------------------
# end to end, using the local node only (no SSH involved)
# ---------------------------------------------------------------------------

$mocked_nodelist = { $nodename => { ip => '127.0.0.1' } };
$mocked_members = { $nodename => { online => 1 } };

my $res = PVE::CLI::pvescp->push_files({
    %$quiet,
    'local' => 1,
    'extra-args' => ["$tmpdir/src/", "$tmpdir/dst"],
});

is(scalar(@$res), 1, 'push returns one result per node');
is($res->[0]->{node}, $nodename, 'the result names the node');
is($res->[0]->{status}, 'ok', 'push to the local node succeeds');
ok(defined($res->[0]->{bytes}) && $res->[0]->{bytes} > 0, 'push reports transferred bytes');
is(PVE::Tools::file_get_contents("$tmpdir/dst/a.txt"), "hello\n", 'push copied the file');
is(
    PVE::Tools::file_get_contents("$tmpdir/dst/sub/b.txt"),
    "world\n",
    'push copied the subdirectory',
);

PVE::Tools::file_set_contents("$tmpdir/dst/a.txt", "do not touch\n");
$res = PVE::CLI::pvescp->push_files({
    %$quiet,
    'local' => 1,
    overwrite => 'never',
    'extra-args' => ["$tmpdir/src/", "$tmpdir/dst"],
});
is($res->[0]->{status}, 'ok', "push with overwrite 'never' succeeds");
is(
    PVE::Tools::file_get_contents("$tmpdir/dst/a.txt"),
    "do not touch\n",
    "push with overwrite 'never' keeps the existing file",
);

$res = PVE::CLI::pvescp->push_files({
    %$quiet,
    'local' => 1,
    'extra-args' => ["$tmpdir/src/", "$tmpdir/dst"],
});
is(
    PVE::Tools::file_get_contents("$tmpdir/dst/a.txt"),
    "hello\n",
    'the default overwrite replaces a differing file',
);

PVE::Tools::file_set_contents("$tmpdir/dst/a.txt", "old content\n");
$res = PVE::CLI::pvescp->push_files({
    %$quiet,
    'local' => 1,
    backup => 1,
    'extra-args' => ["$tmpdir/src/", "$tmpdir/dst"],
});
is(
    PVE::Tools::file_get_contents("$tmpdir/dst/a.txt.bak~"),
    "old content\n",
    'backup keeps the overwritten file',
);

$res = PVE::CLI::pvescp->push_files({
    %$quiet,
    'local' => 1,
    'dry-run' => 1,
    'extra-args' => ["$tmpdir/src/", "$tmpdir/dryrun"],
});
is($res->[0]->{status}, 'ok', 'a dry run succeeds');
ok(!-e "$tmpdir/dryrun", 'a dry run does not create the target');
is($res->[0]->{bytes}, 12, 'a dry run reports the size which would be transferred');

$res = PVE::CLI::pvescp->push_files({
    %$quiet,
    'local' => 1,
    exclude => ['sub/'],
    'extra-args' => ["$tmpdir/src/", "$tmpdir/excluded"],
});
ok(-f "$tmpdir/excluded/a.txt", 'exclude still copies the other files');
ok(!-e "$tmpdir/excluded/sub", 'exclude skips the excluded directory');

# a trailing slash on the target must survive, even when a source has one too
$res = PVE::CLI::pvescp->push_files({
    %$quiet,
    'local' => 1,
    mkdir => 1,
    'extra-args' => ["$tmpdir/src/a.txt", "$tmpdir/as-dir/"],
});
is($res->[0]->{status}, 'ok', 'push of a single file into a directory succeeds');
ok(-d "$tmpdir/as-dir", 'a target with a trailing slash becomes a directory');
is(
    PVE::Tools::file_get_contents("$tmpdir/as-dir/a.txt"),
    "hello\n",
    'the file is placed inside the target directory',
);

$res = PVE::CLI::pvescp->push_files({
    %$quiet,
    'local' => 1,
    mkdir => 1,
    'extra-args' => ["$tmpdir/src/a.txt", "$tmpdir/as-file/renamed.txt"],
});
is($res->[0]->{status}, 'ok', 'push of a single file to a new name succeeds');
ok(-f "$tmpdir/as-file/renamed.txt", 'a target without a trailing slash becomes a file');

# pull puts every node into its own subdirectory
$res = PVE::CLI::pvescp->pull_files({
    %$quiet,
    'extra-args' => ["$tmpdir/src", "$tmpdir/collect"],
});
is($res->[0]->{status}, 'ok', 'pull from the local node succeeds');
is(
    PVE::Tools::file_get_contents("$tmpdir/collect/$nodename/src/a.txt"),
    "hello\n",
    'pull uses a per node subdirectory',
);

$res = PVE::CLI::pvescp->pull_files({
    'no-progress' => 1,
    'extra-args' => ["$tmpdir/does-not-exist", "$tmpdir/collect2"],
});
is($res->[0]->{status}, 'skipped', 'pull skips nodes without the source');
like($res->[0]->{message}, qr/does not exist/, 'pull reports why the node was skipped');

# the free space pre-check runs against the real file system
$res = PVE::CLI::pvescp->push_files({
    'no-progress' => 1,
    'local' => 1,
    'extra-args' => ["$tmpdir/src/", "$tmpdir/checked"],
});
is($res->[0]->{status}, 'ok', 'push with the space pre-check succeeds');
ok(-f "$tmpdir/checked/a.txt", 'push with the space pre-check copied the file');

$res = PVE::CLI::pvescp->push_files({
    %$quiet,
    'local' => 1,
    'rsync-opt' => ['--not-an-option'],
    'extra-args' => ["$tmpdir/src/", "$tmpdir/broken"],
});
is($res->[0]->{status}, 'failed', 'a broken rsync invocation is reported as failed');
ok(defined($res->[0]->{message}), 'a failure carries a message');

# ---------------------------------------------------------------------------
# parameter validation
# ---------------------------------------------------------------------------

dies_ok_like(
    sub {
        PVE::CLI::pvescp->push_files({
            %$quiet,
            overwrite => 'nonsense',
            'extra-args' => ["$tmpdir/src/", "$tmpdir/dst"],
        });
    },
    qr/overwrite/,
    'an invalid overwrite mode is refused',
);

dies_ok_like(
    sub { PVE::CLI::pvescp->push_files({ %$quiet, 'extra-args' => ["$tmpdir/src"] }) },
    qr/at least one source/,
    'a missing target path is refused',
);

dies_ok_like(
    sub {
        PVE::CLI::pvescp->push_files({
            %$quiet, 'extra-args' => ["$tmpdir/nope", "$tmpdir/dst"],
        });
    },
    qr/no such file or directory/,
    'a missing local source is refused',
);

dies_ok_like(
    sub {
        PVE::CLI::pvescp->pull_files({
            %$quiet, 'extra-args' => ["relative/path", "$tmpdir/dst"],
        });
    },
    qr/must be absolute/,
    'a relative remote source is refused',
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

sub run_pvescp {
    my (@args) = @_;

    local $ENV{PERL5LIB} = join(':', $stub_lib, $libdir, $ENV{PERL5LIB} // ());

    my $cmd = join(' ', map { PVE::Tools::shellquote($_) } ("$bindir/pvescp", @args));
    my $rc = system("$cmd >/dev/null 2>&1 </dev/null");

    return $rc == -1 ? -1 : $rc >> 8;
}

is(
    run_pvescp('push', '--local', '1', '--no-progress', '1', "$tmpdir/src/", "$tmpdir/w-ok"),
    0,
    'the wrapper exits with 0 after a successful transfer',
);
ok(-f "$tmpdir/w-ok/a.txt", 'the wrapper really copied the files');

is(
    run_pvescp('push', '--local', '--mkdir', "$tmpdir/src/a.txt", "$tmpdir/w-mk/sub/"),
    0,
    "'--mkdir' works without a value",
);
ok(-f "$tmpdir/w-mk/sub/a.txt", "'--mkdir' created the parent directories");

# boolean options before the paths have to work, which is what the wrapper
# normalizes the arguments for
is(
    run_pvescp('push', '--local', '--no-progress', "$tmpdir/src/", "$tmpdir/w-bool"),
    0,
    'the wrapper accepts boolean options before the paths',
);
ok(-f "$tmpdir/w-bool/a.txt", 'the transfer ran with normalized arguments');

is(
    run_pvescp(
        'push', '--local', '1', '--no-progress', '1', '--rsync-opt', '--not-an-option',
        "$tmpdir/src/", "$tmpdir/w-fail",
    ),
    1,
    'the wrapper exits with 1 if a node failed',
);

is(
    run_pvescp('push', '--local', '1', "$tmpdir/src/", '/etc/pve/pvescp-test'),
    2,
    'the wrapper exits with 2 for a refused target',
);

is(
    run_pvescp('push', '--local', '1', "$tmpdir/src/", '/'),
    2,
    'the wrapper exits with 2 for the root directory',
);

is(
    run_pvescp('push', '--local', '1', '--overwrite', 'nonsense', "$tmpdir/src/", "$tmpdir/x"),
    2,
    'the wrapper exits with 2 for an invalid option value',
);

is(
    run_pvescp('push', '--local', '1', "$tmpdir/src/"),
    2,
    'the wrapper exits with 2 if the target is missing',
);

is(
    run_pvescp(
        'push', '--local', '1', '--delete', '1', '--no-progress', '1',
        "$tmpdir/src/", "$tmpdir/w-ok",
    ),
    2,
    "the wrapper exits with 2 if '--delete' is not confirmed",
);

# ---------------------------------------------------------------------------
# ways around the /etc/pve check
# ---------------------------------------------------------------------------

is(PVE::CLI::pvescp::normalize_path('/etc/./pve/.'), '/etc/pve', "normalize_path drops '.'");
is(PVE::CLI::pvescp::normalize_path('/.'), '/', "normalize_path keeps root for '/.'");
is(PVE::CLI::pvescp::normalize_path('/a/.b/c.'), '/a/.b/c.', 'normalize_path keeps other dots');

for my $path ('/etc/../etc/pve', '/etc/pve/..', '/..') {
    dies_ok_like(
        sub { PVE::CLI::pvescp::check_target_path($path, {}, 'remote') },
        qr/must not contain/,
        "'$path' is refused",
    );
}
dies_ok_like(
    sub { PVE::CLI::pvescp::check_target_path('/etc/./pve', {}, 'remote') },
    qr/cluster file system/,
    "'/etc/./pve' is refused",
);
is(PVE::CLI::pvescp::check_target_path('/opt/a..b', {}, 'remote'), '/opt/a..b', 'dots in a name');

make_path("$tmpdir/withpve/pve", "$tmpdir/plain/pve2");

for my $case (
    ["$tmpdir/withpve/pve", {}, 'a source called pve'],
    ["$tmpdir/withpve/", {}, 'the content of a directory with a pve'],
    ["$tmpdir/withpve/.", {}, "the same as 'dir/.'"],
    ["$tmpdir/plain/", { delete => 1 }, 'the content of any directory with --delete'],
) {
    my ($source, $param, $name) = @$case;
    dies_ok_like(
        sub { PVE::CLI::pvescp::check_push_sources([$source], '/etc', $param) },
        qr/cluster file system/,
        "$name is refused for /etc",
    );
    lives_ok_quiet(
        sub { PVE::CLI::pvescp::check_push_sources([$source], '/etc', { %$param, force => 1 }) },
        "$name is allowed with --force",
    );
    lives_ok_quiet(
        sub { PVE::CLI::pvescp::check_push_sources([$source], '/opt', $param) },
        "$name is allowed for another target",
    );
}
for my $source ("$tmpdir/plain/", "$tmpdir/plain/pve2", "$tmpdir/withpve") {
    lives_ok_quiet(
        sub { PVE::CLI::pvescp::check_push_sources([$source], '/etc', {}) },
        "'$source' is allowed for /etc",
    );
}

$mocked_nodelist = { pve => { ip => '127.0.0.1' } };
$mocked_members = {};
dies_ok_like(
    sub { PVE::CLI::pvescp->pull_files({ %$quiet, 'dry-run' => 1, 'extra-args' => ['/x', '/etc'] }) },
    qr/cluster file system/,
    "pulling from a node called 'pve' into /etc is refused",
);

# ---------------------------------------------------------------------------
# --fail-fast, where nothing can be reached
# ---------------------------------------------------------------------------

$mocked_nodelist = { map { $_ => { ip => '127.0.0.1' } } qw(n1 n2 n3) };
{
    no warnings 'redefine';
    local *PVE::ClusterFanout::ssh_command_for = sub {
        return ({ ip => '127.0.0.1' }, ['false']);
    };

    for my $skip_check (0, 1) {
        $res = PVE::CLI::pvescp->push_files({
            'no-progress' => 1,
            'skip-space-check' => $skip_check,
            parallel => 1,
            'fail-fast' => 1,
            'extra-args' => ["$tmpdir/src/a.txt", "$tmpdir/unreachable"],
        });
        is_deeply(
            [map { $_->{status} } @$res],
            ['failed', 'skipped', 'skipped'],
            "'--fail-fast' skips the remaining nodes (skip-space-check $skip_check)",
        );
    }
}

ok(PVE::CLI::pvescp::cli_properties()->{mkdir}, "'--mkdir' is known to be a boolean");

done_testing();
