use strict;
use warnings;

use Cwd qw(getcwd);
use File::Basename qw(dirname);
use File::Path qw(make_path);
use File::Spec;
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use Test::More;

my @repo_root_candidates;
for my $anchor (
    dirname(File::Spec->rel2abs($0)),
    File::Spec->rel2abs($Bin),
    getcwd(),
) {
    next if !defined $anchor || $anchor eq q{};
    for my $candidate_root ($anchor, dirname($anchor)) {
        next if !defined $candidate_root || $candidate_root eq q{};
        next if grep { $_ eq $candidate_root } @repo_root_candidates;
        push @repo_root_candidates, $candidate_root;
    }
}

my $repo_root;
for my $candidate_root (@repo_root_candidates) {
    my $candidate_rc = File::Spec->catfile(
        $candidate_root, 'src', 'usr', 'local', 'emhttp', 'plugins', 'buddybackup', 'scripts', 'rc.buddybackup'
    );
    if (-f $candidate_rc) {
        $repo_root = $candidate_root;
        last;
    }
}

BAIL_OUT('Unable to locate repository root') if !defined $repo_root;

my $plugin_dir = File::Spec->catdir($repo_root, 'src', 'usr', 'local', 'emhttp', 'plugins', 'buddybackup');
my $rc_script  = File::Spec->catfile($plugin_dir, 'scripts', 'rc.buddybackup');
my $rc_php     = File::Spec->catfile($plugin_dir, 'scripts', 'rc.buddybackup.php');
my $deny_marker = '# BuddyBackup: buddies must use the dedicated SSH server';

sub slurp {
    my ($path) = @_;
    open my $fh, '<', $path or die "Cannot open $path: $!";
    my $content = do { local $/; <$fh> };
    close $fh;
    return $content;
}

sub write_file {
    my ($path, $body, $mode) = @_;
    open my $fh, '>', $path or die "Cannot write $path: $!";
    print $fh $body;
    close $fh;
    chmod($mode // 0644, $path);
}

sub extract_bash_function {
    my ($text, $func_name) = @_;
    if ($text =~ /(^$func_name\(\)\s*\{.*?\n\})/ms) {
        return $1;
    }
    die "Could not extract function $func_name";
}

sub which {
    my ($tool) = @_;
    for my $dir (split /:/, $ENV{PATH} // '') {
        my $path = File::Spec->catfile($dir, $tool);
        return $path if -x $path;
    }
    return;
}

my $content = slurp($rc_script);

my $main_sshd_code = join "\n", map { extract_bash_function($content, $_) } qw(
    dedicated_sshd_enabled
    report_receiver_ssh_error
    stage_main_sshd_config
    commit_main_sshd_config
    append_main_sshd_buddy_block
    remove_main_sshd_buddy_block
    remove_buddy_from_main_allow_users
    main_sshd_has_buddy_deny
    add_main_sshd_buddy_deny
    remove_main_sshd_buddy_deny
    sync_buddy_on_main_sshd
    remove_buddy_from_main_sshd
);

my $dedicated_sshd_code = join "\n", map { extract_bash_function($content, $_) } qw(
    dedicated_sshd_enabled
    report_receiver_ssh_error
    main_sshd_port
    dedicated_sshd_port_valid
    dedicated_sshd_config_content
    dedicated_sshd_listener_pid
    ensure_dedicated_sshd_host_key
    stop_dedicated_sshd
    sync_dedicated_sshd
);

# Runs one of the main-sshd entry points against a temp sshd_config.
# validation: 'ok' (always passes) or 'fail' (sshd -t rejects).
sub run_main_sshd {
    my (%opt) = @_;
    my $workdir = tempdir(CLEANUP => 1);
    my $log_file = File::Spec->catfile($workdir, 'calls.log');
    write_file($log_file, '');

    my $sshd_config = File::Spec->catfile($workdir, 'sshd_config');
    write_file($sshd_config, $opt{config});

    my $validation_exit = ($opt{validation} // 'ok') eq 'fail' ? 1 : 0;
    my $stub_sshd = File::Spec->catfile($workdir, 'sshd');
    write_file($stub_sshd, "#!/bin/bash\necho \"sshd \$*\" >> \"$log_file\"\n[[ $validation_exit -eq 1 ]] && echo 'line 1: Bad configuration option'\nexit $validation_exit\n", 0755);

    my $dedicated_setting = $opt{dedicated} eq 'unset' ? 'unset ReceiveDedicatedSSH' : qq{ReceiveDedicatedSSH="$opt{dedicated}"};
    my $runner = File::Spec->catfile($workdir, 'run.sh');
    write_file($runner, <<"SH", 0755);
#!/bin/bash
set -e
plugin="buddybackup"
username="buddybackup"
sshd_config="$sshd_config"
main_sshd_bin="$stub_sshd"
main_sshd_deny_marker="$deny_marker"
$dedicated_setting

$main_sshd_code

reload_sshd() { echo "reload_sshd" >> "$log_file"; }
logger() { :; }
append_to_buddybackup_log() { :; }
unraid_notify() { echo "notify \$*" >> "$log_file"; }

$opt{call} || echo "call failed"
SH

    my $out = `bash "$runner" 2>&1`;
    my $calls = slurp($log_file);
    return {
        rc      => $? >> 8,
        out     => $out,
        config  => slurp($sshd_config),
        calls   => $calls,
        reloads => scalar(() = $calls =~ /^reload_sshd$/mg),
    };
}

sub run_allow_users_filter {
    my ($line) = @_;
    my $r = run_main_sshd(config => "$line\n", dedicated => 'no', call => 'remove_buddy_from_main_allow_users "$sshd_config"');
    return $r->{config};
}

my $stock_config = <<'CONF';
# limetech - we need to allow root
PermitRootLogin yes
AllowUsers root alice
CONF

subtest 'normal mode: buddy account added to the main sshd' => sub {
    my $r = run_main_sshd(config => $stock_config, dedicated => 'no', call => 'sync_buddy_on_main_sshd');
    is($r->{rc}, 0, "succeeded: $r->{out}");
    like($r->{config}, qr/^AllowUsers root buddybackup$/m, 'buddy added to AllowUsers (existing upstream behaviour)');
    like($r->{config}, qr/^Match User buddybackup\n    PasswordAuthentication no\n    ChallengeResponseAuthentication no\n    PubkeyAuthentication yes\n/m, 'Match block appended');
    unlike($r->{config}, qr/DenyUsers/, 'no deny in normal mode');
    like($r->{calls}, qr/^sshd -t -f /m, 'change validated before applying');
    is($r->{reloads}, 1, 'main sshd reloaded once');
};

my $normal_config = <<'CONF';
PermitRootLogin yes
AllowUsers root alice buddybackup
Match User buddybackup
    PasswordAuthentication no
    ChallengeResponseAuthentication no
    PubkeyAuthentication yes
    AuthorizedKeysFile    .ssh/authorized_keys
CONF

subtest 'dedicated mode: account kept, global DenyUsers added at the top' => sub {
    my $r = run_main_sshd(config => $normal_config, dedicated => 'yes', call => 'sync_buddy_on_main_sshd');
    is($r->{rc}, 0, "succeeded: $r->{out}");
    is($r->{config}, "$deny_marker\nDenyUsers buddybackup\n$normal_config", 'only the marked deny line was added, before any Match');
    is($r->{reloads}, 1, 'main sshd reloaded once');
};

subtest 'dedicated mode is the default when the setting is missing' => sub {
    my $r = run_main_sshd(config => $normal_config, dedicated => 'unset', call => 'sync_buddy_on_main_sshd');
    is($r->{rc}, 0, "succeeded: $r->{out}");
    like($r->{config}, qr/\A\Q$deny_marker\E\nDenyUsers buddybackup\n/, 'buddy denied on the main sshd');
};

subtest 'dedicated mode is idempotent' => sub {
    my $already = "$deny_marker\nDenyUsers buddybackup\n$normal_config";
    my $r = run_main_sshd(config => $already, dedicated => 'yes', call => 'sync_buddy_on_main_sshd');
    is($r->{rc}, 0, "succeeded: $r->{out}");
    is($r->{config}, $already, 'config unchanged');
    is($r->{reloads}, 0, 'main sshd not reloaded');
    unlike($r->{calls}, qr/^sshd /m, 'nothing to validate when nothing changed');
};

subtest 'toggling dedicated mode off and on keeps other AllowUsers entries' => sub {
    my $on = run_main_sshd(config => $normal_config, dedicated => 'yes', call => 'sync_buddy_on_main_sshd');
    my $off = run_main_sshd(config => $on->{config}, dedicated => 'no', call => 'sync_buddy_on_main_sshd');
    is($off->{rc}, 0, "succeeded: $off->{out}");
    is($off->{config}, $normal_config, 'switching back restores the exact previous config');
    like($off->{config}, qr/^AllowUsers root alice buddybackup$/m, 'alice is still allowed');
};

subtest 'invalid result is never applied to the main sshd' => sub {
    my $r = run_main_sshd(config => $normal_config, dedicated => 'yes', call => 'sync_buddy_on_main_sshd', validation => 'fail');
    like($r->{out}, qr/call failed/, 'commit reports failure');
    is($r->{config}, $normal_config, 'live config untouched');
    is($r->{reloads}, 0, 'main sshd not reloaded');
    like($r->{calls}, qr/^notify .*rejected by sshd.*Bad configuration option/m, 'sshd error reported to the user');
};

subtest 'config without trailing newline: block starts on its own line' => sub {
    my $r = run_main_sshd(config => "PermitRootLogin yes", dedicated => 'no', call => 'sync_buddy_on_main_sshd');
    is($r->{rc}, 0, "succeeded: $r->{out}");
    like($r->{config}, qr/^PermitRootLogin yes\nMatch User buddybackup$/m, 'no glued "yesMatch" line');
};

subtest 'disable removes every buddy entry, including the deny' => sub {
    my $r = run_main_sshd(
        config => "$deny_marker\nDenyUsers buddybackup\n$normal_config",
        dedicated => 'yes',
        call => 'remove_buddy_from_main_sshd',
    );
    is($r->{rc}, 0, "succeeded: $r->{out}");
    is($r->{config}, "PermitRootLogin yes\nAllowUsers root alice\n", 'back to the pre-plugin config');
    is($r->{reloads}, 1, 'main sshd reloaded once');
};

subtest 'AllowUsers removal matches whole entries only' => sub {
    is(run_allow_users_filter('AllowUsers root buddybackup'),                 "AllowUsers root\n",              'trailing entry');
    is(run_allow_users_filter('AllowUsers buddybackup root'),                 "AllowUsers root\n",              'leading entry');
    is(run_allow_users_filter('AllowUsers root buddybackup@100.64.0.0/10'),   "AllowUsers root\n",              'user@host entry, root untouched');
    is(run_allow_users_filter('AllowUsers root buddybackup buddybackup'),     "AllowUsers root\n",              'duplicates');
    is(run_allow_users_filter('AllowUsers root buddybackup-foo'),             "AllowUsers root buddybackup-foo\n", 'similar name kept');
    is(run_allow_users_filter('AllowUsers buddybackup'),                      "AllowUsers buddybackup\n",       'never writes a bare AllowUsers');
    is(run_allow_users_filter("  AllowUsers root buddybackup"),               "  AllowUsers root\n",            'indentation kept');
    is(run_allow_users_filter('AllowUsers  root   alice'),                    "AllowUsers  root   alice\n",     'untouched line keeps its spacing');
};

SKIP: {
    my $sshd = which('sshd');
    my $keygen = which('ssh-keygen');
    skip 'sshd/ssh-keygen not available for effective-config check', 1 if !$sshd || !$keygen;

    subtest 'effective config: buddy denied even after a permissive Match block' => sub {
        my $workdir = tempdir(CLEANUP => 1);
        my $key = File::Spec->catfile($workdir, 'hostkey');
        system($keygen, '-q', '-t', 'ed25519', '-N', '', '-f', $key) == 0 or die 'ssh-keygen failed';
        my $config = "HostKey $key\nAllowUsers root buddybackup\nMatch Address 100.64.0.0/10\n    PubkeyAuthentication yes\n"
            . "Match User buddybackup\n    PasswordAuthentication no\n    ChallengeResponseAuthentication no\n    PubkeyAuthentication yes\n    AuthorizedKeysFile    .ssh/authorized_keys\n";
        my $r = run_main_sshd(config => $config, dedicated => 'yes', call => 'sync_buddy_on_main_sshd');
        my $file = File::Spec->catfile($workdir, 'sshd_config');
        write_file($file, $r->{config});
        is(system($sshd, '-t', '-f', $file), 0, 'real sshd accepts the result');
        my $effective = `"$sshd" -T -f "$file" -C user=buddybackup,host=x,addr=100.64.1.2`;
        like($effective, qr/^denyusers buddybackup$/mi, 'DenyUsers applies to the buddy');
        my $root = `"$sshd" -T -f "$file" -C user=root,host=x,addr=100.64.1.2`;
        like($root, qr/^allowusers root$/mi, 'root still allowed');
    };
}

sub run_sync {
    my (%opt) = @_;
    my $workdir = tempdir(CLEANUP => 1);
    my $bin_dir = File::Spec->catdir($workdir, 'bin');
    make_path($bin_dir);
    my $log_file = File::Spec->catfile($workdir, 'calls.log');
    write_file($log_file, '');

    my $proc_root = File::Spec->catdir($workdir, 'proc');
    make_path($proc_root);
    my $pidfile = File::Spec->catfile($workdir, 'sshd.pid');
    my $add_proc = sub {
        my ($pid, $comm) = @_;
        make_path(File::Spec->catdir($proc_root, $pid));
        write_file(File::Spec->catfile($proc_root, $pid, 'comm'), "$comm\n");
    };
    if ($opt{running}) {
        $add_proc->(4242, 'buddybackup-ssh');
        write_file($pidfile, "4242\n");
    }
    for my $session (@{ $opt{sessions} // [] }) {
        $add_proc->($session, 'buddybackup-ssh');
    }
    if (defined $opt{stale_pid}) {
        $add_proc->($opt{stale_pid}, 'nginx');
        write_file($pidfile, "$opt{stale_pid}\n");
    }

    my $ident_cfg = File::Spec->catfile($workdir, 'ident.cfg');
    write_file($ident_cfg, "NAME=\"tower\"\r\nPORTSSH=\"" . ($opt{main_port} // '22') . "\"\r\n");

    my $sshd_dir = File::Spec->catdir($workdir, 'etc-ssh-buddybackup');
    my $sshd_config = File::Spec->catfile($sshd_dir, 'sshd_config');
    make_path($sshd_dir) if defined $opt{existing_config_port};
    my $preseed_port = $opt{existing_config_port} // '';

    my $fail_validation = $opt{fail_validation} ? 1 : 0;
    my $fail_start = $opt{fail_start} ? 1 : 0;
    my $stub_sshd = File::Spec->catfile($workdir, 'buddybackup-ssh');
    write_file($stub_sshd, <<"SH", 0755);
#!/bin/bash
echo "sshd \$*" >> "$log_file"
if [[ "\$1" == "-t" ]]; then
    [[ $fail_validation -eq 1 ]] && { echo "bad option"; exit 1; }
    exit 0
fi
[[ $fail_start -eq 1 ]] && exit 1
mkdir -p "$proc_root/4242"
echo buddybackup-ssh > "$proc_root/4242/comm"
echo 4242 > "$pidfile"
SH

    write_file(File::Spec->catfile($bin_dir, 'ln'), "#!/bin/bash\necho \"ln \$*\" >> \"$log_file\"\n", 0755);
    write_file(File::Spec->catfile($bin_dir, 'ssh-keygen'), <<"SH", 0755);
#!/bin/bash
echo "ssh-keygen \$*" >> "$log_file"
while [[ \$# -gt 0 ]]; do
    if [[ "\$1" == "-f" ]]; then echo key > "\$2"; echo pub > "\$2.pub"; fi
    shift
done
SH
    write_file(File::Spec->catfile($bin_dir, 'logger'), "#!/bin/bash\nexit 0\n", 0755);
    write_file(File::Spec->catfile($bin_dir, 'pgrep'), "#!/bin/bash\necho \"pgrep \$*\" >> \"$log_file\"\nexit 1\n", 0755);

    my $runner = File::Spec->catfile($workdir, 'run.sh');
    write_file($runner, <<"SH", 0755);
#!/bin/bash
export PATH="$bin_dir:\$PATH"
plugin="buddybackup"
username="buddybackup"
ReceiveDedicatedSSH="$opt{enabled}"
ReceiveDedicatedSSHPort="$opt{port}"
unraid_ident_cfg="$ident_cfg"
proc_root="$proc_root"
dedicated_sshd_name="buddybackup-ssh"
dedicated_sshd_bin="$stub_sshd"
dedicated_sshd_dir="$sshd_dir"
dedicated_sshd_config="$sshd_config"
dedicated_sshd_authorized_keys="$sshd_dir/authorized_keys"
dedicated_sshd_host_key="$sshd_dir/ssh_host_ed25519_key"
dedicated_sshd_host_key_store="$workdir/boot_host_key"
dedicated_sshd_pidfile="$pidfile"

kill() {
    echo "kill \$*" >> "$log_file"
    [[ "\$1" != "-HUP" ]] && rm -rf "$proc_root/\$1"
    return 0
}
sleep() { :; }
append_to_buddybackup_log() { echo "log \$*" >> "$log_file"; }
unraid_notify() { echo "notify \$*" >> "$log_file"; }

$dedicated_sshd_code

if [[ -n "$preseed_port" ]]; then
    dedicated_sshd_config_content "$preseed_port" > "\$dedicated_sshd_config"
fi

sync_dedicated_sshd
echo "rc=\$?"
SH

    my $out = `bash "$runner" 2>&1`;
    my ($rc) = $out =~ /rc=(\d+)/;
    my $dir_mode = -d $sshd_dir ? sprintf('%o', (stat $sshd_dir)[2] & 07777) : undef;
    my $keys = File::Spec->catfile($sshd_dir, 'authorized_keys');
    return {
        rc         => $rc,
        out        => $out,
        calls      => slurp($log_file),
        config     => (-f $sshd_config ? slurp($sshd_config) : undef),
        running    => (-d File::Spec->catdir($proc_root, '4242') ? 1 : 0),
        proc_alive => sub { -d File::Spec->catdir($proc_root, $_[0]) },
        dir        => (-d $sshd_dir ? 1 : 0),
        dir_mode   => $dir_mode,
        keys_mode  => (-f $keys ? sprintf('%o', (stat $keys)[2] & 07777) : undef),
        sshd_dir   => $sshd_dir,
    };
}

subtest 'starts the dedicated sshd with a locked-down config' => sub {
    my $r = run_sync(enabled => 'yes', port => '2222');
    is($r->{rc}, 0, "sync succeeded: $r->{out}");
    ok($r->{running}, 'listener started');
    like($r->{calls}, qr/^sshd -t -f .*sshd_config\.new\nsshd -f .*sshd_config$/m, 'staged config validated right before start');
    like($r->{calls}, qr/^sshd -f .*sshd_config$/m, 'started with its own config');
    like($r->{calls}, qr/^ssh-keygen .*-t ed25519/m, 'host key generated on first start');
    unlike($r->{calls}, qr/^pgrep/m, 'listener found via pid file, not the process table');
    like($r->{config}, qr/^Port 2222$/m, 'configured port');
    like($r->{config}, qr/^AllowUsers buddybackup$/m, 'only the buddy user is allowed');
    like($r->{config}, qr/^PermitRootLogin no$/m, 'root login refused');
    like($r->{config}, qr/^PasswordAuthentication no$/m, 'passwords refused');
    like($r->{config}, qr/^AuthenticationMethods publickey$/m, 'public key only');
    like($r->{config}, qr/^AllowTcpForwarding no$/m, 'no forwarding');
    like($r->{config}, qr/^AuthorizedKeysFile \Q$r->{sshd_dir}\E\/authorized_keys$/m, 'keys read from the root-owned file');
    unlike($r->{config}, qr/^Subsystem/m, 'no sftp subsystem');
    is($r->{dir_mode}, '755', 'config dir traversable by the buddy user (sshd reads keys as that user)');
    is($r->{keys_mode}, '644', 'keys file created world-readable, not writable');
};

subtest 'running with unchanged config: no restart' => sub {
    my $r = run_sync(enabled => 'yes', port => '2222', running => 1, existing_config_port => '2222');
    is($r->{rc}, 0, "sync succeeded: $r->{out}");
    unlike($r->{calls}, qr/^kill/m, 'listener not signalled');
    unlike($r->{calls}, qr/^sshd -f/m, 'no second listener started');
};

subtest 'port change: listener re-execs via SIGHUP' => sub {
    my $r = run_sync(enabled => 'yes', port => '2244', running => 1, existing_config_port => '2222');
    is($r->{rc}, 0, "sync succeeded: $r->{out}");
    like($r->{config}, qr/^Port 2244$/m, 'config rewritten with new port');
    like($r->{calls}, qr/^kill -HUP 4242$/m, 'listener sent SIGHUP');
    unlike($r->{calls}, qr/^sshd -f/m, 'no second listener started');
};

subtest 'session processes with the same name are never signalled' => sub {
    my $stopped = run_sync(enabled => 'no', port => '2222', running => 1, sessions => [1111, 9999]);
    like($stopped->{calls}, qr/^kill 4242$/m, 'listener from the pid file terminated');
    unlike($stopped->{calls}, qr/^kill (?:-HUP )?(?:1111|9999)$/m, 'sessions left alone');
    ok($stopped->{proc_alive}->(1111), 'in-flight session survives');

    my $restarted = run_sync(enabled => 'yes', port => '2222', sessions => [1111]);
    is($restarted->{rc}, 0, "sync succeeded: $restarted->{out}");
    like($restarted->{calls}, qr/^sshd -f/m, 'a surviving session is not mistaken for the listener');
    unlike($restarted->{calls}, qr/^kill/m, 'session not signalled');
};

subtest 'stale pid file pointing at another process: treated as not running' => sub {
    my $r = run_sync(enabled => 'yes', port => '2222', stale_pid => 777);
    is($r->{rc}, 0, "sync succeeded: $r->{out}");
    unlike($r->{calls}, qr/^kill/m, 'unrelated process not signalled');
    like($r->{calls}, qr/^sshd -f/m, 'listener started');
};

for my $case (
    ['22',    'main sshd port'],
    ['1023',  'privileged port'],
    ['80',    'privileged port'],
    ['0',     'zero'],
    ['65536', 'out of range'],
    ['02222', 'leading zero'],
    ['abc',   'not a number'],
) {
    my ($port, $why) = @$case;
    subtest "rejects port '$port' ($why)" => sub {
        my $r = run_sync(enabled => 'yes', port => $port, running => 1);
        is($r->{rc}, 1, 'sync failed');
        like($r->{calls}, qr/^notify .*unprivileged port/m, 'user notified');
        ok(!$r->{running}, 'listener stopped');
        unlike($r->{calls}, qr/^sshd -f/m, 'not started');
    };
}

subtest 'missing port setting falls back to 2222' => sub {
    my $r = run_sync(enabled => 'yes', port => '');
    is($r->{rc}, 0, "sync succeeded: $r->{out}");
    like($r->{config}, qr/^Port 2222$/m, 'default port used');
};

subtest 'rejects the main sshd port read from ident.cfg' => sub {
    my $r = run_sync(enabled => 'yes', port => '2222', main_port => '2222');
    is($r->{rc}, 1, 'sync failed');
    unlike($r->{calls}, qr/^sshd -f/m, 'not started');
};

subtest 'config rejected by sshd -t: not started' => sub {
    my $r = run_sync(enabled => 'yes', port => '2222', fail_validation => 1);
    is($r->{rc}, 1, 'sync failed');
    like($r->{calls}, qr/^notify .*bad option/m, 'validation output reported');
    unlike($r->{calls}, qr/^sshd -f/m, 'not started');
    ok(!$r->{dir}, 'generated files removed');
};

subtest 'running listener and rejected new config: old one keeps running' => sub {
    my $r = run_sync(enabled => 'yes', port => '2244', running => 1, existing_config_port => '2222', fail_validation => 1);
    is($r->{rc}, 1, 'sync failed');
    like($r->{calls}, qr/^notify .*still running with the previous one/m, 'reported');
    unlike($r->{calls}, qr/^kill/m, 'listener not signalled');
    ok($r->{running}, 'listener still up');
    like($r->{config}, qr/^Port 2222$/m, 'live config untouched');
};

subtest 'not running and config already on disk: still validated before start' => sub {
    my $r = run_sync(enabled => 'yes', port => '2222', existing_config_port => '2222');
    is($r->{rc}, 0, "sync succeeded: $r->{out}");
    like($r->{calls}, qr/^sshd -t -f .*sshd_config\.new\nsshd -f /m, 'validated, then started');
};

subtest 'listener fails to bind: reported' => sub {
    my $r = run_sync(enabled => 'yes', port => '2222', fail_start => 1);
    is($r->{rc}, 1, 'sync failed');
    like($r->{calls}, qr/^notify .*did not start on port 2222/m, 'failure reported');
};

subtest 'disabled: running listener is stopped and files removed' => sub {
    my $r = run_sync(enabled => 'no', port => '2222', running => 1, existing_config_port => '2222');
    is($r->{rc}, 0, "sync succeeded: $r->{out}");
    like($r->{calls}, qr/^kill 4242$/m, 'listener terminated');
    ok(!$r->{running}, 'listener gone');
    ok(!$r->{dir}, 'generated config directory removed');
};

subtest 'static: wiring into lifecycle' => sub {
    my $php = slurp($rc_php);
    like($php, qr/setup_buddy_user'\);\s*passthru\(\$rc \. ' sync_dedicated_sshd'\);/, 'started after receiver user setup');
    like($php, qr/stop_dedicated_sshd'\);\s*passthru\(\$rc \. ' disable_backups_from_buddy'\);/, 'stopped when no buddy is enabled');
    like($php, qr/set_default\("ReceiveDedicatedSSH", "yes"\)/, 'enabled by default');
    like($php, qr/set_default\("ReceiveDedicatedSSHPort", "2222"\)/, 'default port 2222');
    like($php, qr/\$dedicated_sshd_enabled \? "" : \$authorized_keys/, 'buddy-owned keys file emptied in dedicated mode');
    like($php, qr/chown\(\$dedicated_sshd_authorized_keys, 'root'\)/, 'dedicated keys file owned by root');
    like(extract_bash_function($content, 'uninstall'), qr/stop_dedicated_sshd/, 'stopped on uninstall');
    like(extract_bash_function($content, 'setup_buddy_user'), qr/sync_buddy_on_main_sshd/, 'main sshd synced on every setup');
    like($content, qr/^dedicated_sshd_name="buddybackup-ssh"$/m, 'listener name differs from sshd');
    cmp_ok(length('buddybackup-ssh'), '<=', 15, 'listener name fits the 15-char kernel comm limit');
};

done_testing();
