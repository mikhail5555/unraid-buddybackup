use strict;
use warnings;
no warnings 'qw';

use File::Basename qw(dirname);
use File::Spec;
use FindBin qw($Bin);
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use Test::More;

# Commands TrueNAS replication tasks run on the receiver of an SSH push, taken from
# github.com/truenas/zettarepl (TS-25.04.0, TS-25.10.x, 26.0.0-RC.1, TS-27.0.1 and stable/27):
# replication/run.py, dataset/, snapshot/, transport/base_ssh.py, ssh.py and zfscli/.

my $repo_root = dirname(File::Spec->rel2abs($Bin));
$repo_root = File::Spec->rel2abs($Bin) if !-d "$repo_root/src";
my $script = "$repo_root/src/usr/local/emhttp/plugins/buddybackup/deps/restrict_zfs";
BAIL_OUT('Unable to locate restrict_zfs') if !-f $script;

my $SCOPE = 'tank/BuddyBackup/Pavel';
my $PATH  = 'PATH=$PATH:/usr/local/sbin:/usr/sbin:/sbin';

# Python's shlex.quote
sub quote {
    my ($arg) = @_;
    return $arg if $arg =~ /^[\w@%+=:,.\/-]+\z/a;
    $arg =~ s/'/'"'"'/g;
    return "'$arg'";
}

sub shell_exec { return 'sh -c ' . quote("$PATH " . join(' ', map { quote($_) } @_) . ' 2>&1') }
sub receive    { return 'sh -c ' . quote("$PATH " . join(' ', map { quote($_) } @_)) }

sub verdict {
    my ($command) = @_;
    local $ENV{SSH_ORIGINAL_COMMAND} = $command;
    my $stderr = gensym;
    my $pid = open3(undef, my $stdout, $stderr, $^X, $script, '--dry-run', '--log=stderr', '--dataset', $SCOPE);
    my @log = <$stderr>;
    waitpid($pid, 0);
    return 'blocked' if !@log || grep { !/^would run command: / } @log;
    return 'allowed';
}

my @GET       = qw(zfs get -H -p -t filesystem,volume);
my @DATASETS  = qw(zfs list -t filesystem,volume -H -o);
my @SNAPSHOTS = qw(zfs list -t snapshot -H -o);
my @RECV      = qw(zfs recv -s -F);

for my $dataset ("$SCOPE/data", "$SCOPE/my data") {
    subtest "push to '$dataset'" => sub {
        my @needed = (
            ['target type',               shell_exec(@GET, 'type', $dataset)],
            ['target encryption',         shell_exec(@GET, 'encryption,encryptionroot', $dataset)],
            ['parent encryption',         shell_exec(@GET, 'encryption', $dataset)],
            ['existing data',             shell_exec(@GET, 'type,mounted,mountpoint,referenced,snapdir,used', $dataset)],
            ['existing child data',       shell_exec(@GET, 'type,mounted,mountpoint', $dataset)],
            ['resume token',              shell_exec(@GET, 'receive_resume_token', $dataset)],
            ['progress',                  shell_exec(@GET, 'used', $dataset)],
            ['datasets, recursive',       shell_exec(@DATASETS, 'readonly,receive_resume_token,name', qw(-s name -r), $dataset)],
            ['datasets',                  shell_exec(@DATASETS, 'readonly,receive_resume_token,name', qw(-s name -d 0), $dataset)],
            ['datasets to mount',         shell_exec(@DATASETS, 'type,mounted,canmount,mountpoint,name', qw(-s name -r), $dataset)],
            ['snapshots, recursive',      shell_exec(@SNAPSHOTS, qw(name -s name -r), $dataset)],
            ['snapshots',                 shell_exec(@SNAPSHOTS, qw(name -s name -d 1), $dataset)],
            ['snapshot GUIDs, recursive', shell_exec(@SNAPSHOTS, qw(guid,name -s name -r), $dataset)],
            ['snapshot GUIDs',            shell_exec(@SNAPSHOTS, qw(guid,name -s name -d 1), $dataset)],
            ['snapshots by age',          shell_exec(@SNAPSHOTS, qw(name -s createtxg -d 1), $dataset)],
            ['create parent',             shell_exec(qw(zfs create -p), $dataset)],
            ['unmount',                   shell_exec(qw(zfs umount), $dataset)],
            ['receive option probe',      shell_exec(qw(zfs recv -x))],
            ['receive',                   receive(@RECV, qw(-x mountpoint -x sharenfs -x sharesmb), $dataset)],
            ['receive without mounting',  receive(@RECV, qw(-u -x mountpoint -x sharenfs -x sharesmb), $dataset)],
            ['receive a volume',          receive(@RECV, $dataset)],
            ['receive, inherit key',      receive(@RECV, qw(-x mountpoint -x encryption), $dataset)],
            ['receive with override',     receive(@RECV, qw(-x mountpoint -o compression=zstd), $dataset)],
            ['discard partial receive',   shell_exec(qw(zfs recv -A), $dataset)],
            ['set readonly',              shell_exec(qw(zfs set readonly=on), $dataset)],
            ['inherit readonly',          shell_exec(qw(zfs inherit readonly), $dataset)],
        );
        is(verdict($_->[1]), 'allowed', "$_->[0]: $_->[1]") for @needed;

        my $receive    = join(' ', @RECV, quote($dataset));
        my $decompress = 'exec 3>&1; eval $(exec 4>&1 >&3 3>&-; { lz4c -d 4>&-; echo "pipestatus0=$?;" >&4; } | { '
            . $receive . ' 4>&-; echo "pipestatus1=$?;" >&4; }); exit 0';
        my @refused = (
            ['retention',             shell_exec(qw(zfs destroy), "$dataset\@autosnap_2027-01-01_00:00:00_daily,autosnap_2027-01-02_00:00:00_daily")],
            ['partial full receive',  shell_exec(qw(zfs destroy -r), "$dataset\@autosnap_2027-01-01_00:00:00_daily")],
            ['from scratch',          shell_exec(qw(zfs destroy -r), $dataset)],
            ['mount',                 shell_exec(qw(zfs mount), $dataset)],
            ['sudo',                  'sh -c ' . quote("$PATH sudo " . join(' ', @GET, 'type', quote($dataset)) . ' 2>&1')],
            ['stream compression',    receive('sh', '-c', $decompress)],
            ['mountpoint override',   receive(@RECV, qw(-o mountpoint=/mnt/user), $dataset)],
        );
        is(verdict($_->[1]), 'blocked', "$_->[0]: $_->[1]") for @refused;
    };
}

subtest 'outside the buddy dataset' => sub {
    for my $dataset ('tank/BuddyBackup/Other', 'tank/BuddyBackup/Other data', "$SCOPE-2") {
        is(verdict(shell_exec(@SNAPSHOTS, qw(guid,name -s name -r), $dataset)), 'blocked', "list snapshots of $dataset");
        is(verdict(receive(@RECV, $dataset)), 'blocked', "receive into $dataset");
    }
    is(verdict(shell_exec(@DATASETS, qw(name -s name -r))), 'blocked', 'browse all datasets');
    is(verdict(shell_exec(@SNAPSHOTS, qw(guid,name -s name -r), "$SCOPE/a'; id; '")), 'blocked', 'command injection through a quoted name');
};

done_testing();
