use strict;
use warnings;

use File::Basename qw(dirname);
use File::Path qw(make_path);
use File::Spec;
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use Test::More;

my $repo_root = dirname(File::Spec->rel2abs($Bin));
$repo_root = File::Spec->rel2abs($Bin) if !-d "$repo_root/src";
my $plugin_dir = "$repo_root/src/usr/local/emhttp/plugins/buddybackup";
my $rc_script  = "$plugin_dir/scripts/rc.buddybackup";
my $rc_php     = "$plugin_dir/scripts/rc.buddybackup.php";
my $wrapper    = "$plugin_dir/scripts/hold_before_receive";
my $page       = "$plugin_dir/BuddysBackupSettings.page";

BAIL_OUT('Unable to locate repository root') if !-f $rc_script;

my $HOLD  = 'buddybackup_retention';
my $PAVEL = 'tank/BuddyBackup/Pavel';

sub slurp {
    my ($path) = @_;
    return '' if !-f $path;
    open my $fh, '<', $path or die "Cannot open $path: $!";
    local $/;
    return scalar <$fh>;
}

sub write_file {
    my ($path, $body, $mode) = @_;
    open my $fh, '>', $path or die "Cannot write $path: $!";
    print $fh $body;
    close $fh;
    chmod($mode // 0644, $path);
}

# A server with an in-memory ZFS: snapshots and their hold tags live in one file.
sub new_server {
    my (%snapshots) = @_;
    my $dir = tempdir(CLEANUP => 1);
    make_path("$dir/bin", "$dir/plugin");
    my $server = { dir => $dir, state => "$dir/snapshots", log => "$dir/calls.log", list => "$dir/plugin/protected_snapshots.list" };
    write_file($server->{state}, join('', map { "$_\t$snapshots{$_}\n" } sort keys %snapshots));
    write_file($server->{log}, '');
    write_file("$dir/pools", "tank\n");
    write_file("$dir/datasets", "tank\n$PAVEL\n$PAVEL/my data\n");
    write_file("$dir/plugin/sanoid.conf", "[$PAVEL]\n    daily = 7\n");

    write_file("$dir/bin/logger", "#!/bin/bash\necho \"logger \$*\" >> \"$server->{log}\"\n", 0755);
    write_file("$dir/bin/$_", "#!/bin/bash\nexec cat\n", 0755) for qw(mbuffer zstdmt);
    write_file("$dir/bin/sanoid", "#!/bin/bash\necho sanoid >> \"$server->{log}\"\n", 0755);
    write_file("$dir/bin/zpool", "#!/bin/bash\nname=\"\${*: -1}\"\n[[ \"\$name\" == name ]] && exec cat \"$dir/pools\"\ngrep -Fqx -- \"\$name\" \"$dir/pools\"\n", 0755);
    write_file("$dir/bin/zfs", <<"ZFS", 0755);
#!/usr/bin/env perl
use strict; use warnings;
my (\$state, \$log, \$dir) = ('$server->{state}', '$server->{log}', '$dir');
open my \$in, '<', \$state or die; my (%tags, \@order);
while (<\$in>) { chomp; my (\$s, \$t) = split /\\t/, \$_, 2; push \@order, \$s; \$tags{\$s} = { map { \$_ => 1 } grep { length } split /,/, \$t // '' }; }
close \$in;
my \$stream = \$ARGV[0] =~ /^rec/ ? ' ' . (<STDIN> // '') : '';
open my \$lg, '>>', \$log or die; print \$lg "zfs \@ARGV\$stream\\n"; close \$lg;
exit 0 if \$ARGV[0] =~ /^rec/;
my \$save = sub { open my \$out, '>', \$state or die; print \$out "\$_\\t" . join(',', sort keys %{ \$tags{\$_} }) . "\\n" for \@order; close \$out; };
my (\$cmd, \$target) = (\$ARGV[0], \$ARGV[-1]);
if (\$cmd eq 'list' && grep { \$_ eq 'snapshot' } \@ARGV) {
    exit 1 if -e "\$dir/fail_snapshot_list";
    for (\@order) { print "\$_\\t" . scalar(keys %{ \$tags{\$_} }) . "\\n" if m{^\\Q\$target\\E[/@]}; }
    exit 0;
}
if (\$cmd eq 'list') { open my \$d, '<', "\$dir/datasets" or die; exit((grep { chomp; \$_ eq \$target } <\$d>) ? 0 : 1); }
if (\$cmd eq 'get' && \$target !~ /\@/) { print "-\\n"; exit 0; }
if (!\$tags{\$target}) { print STDERR "dataset does not exist\\n"; exit 1; }
if (\$cmd eq 'holds') { print "\$target\\t\$_\\tFri Jan  1 10:00 2027\\n" for sort keys %{ \$tags{\$target} }; exit 0; }
if (\$cmd eq 'get') { print scalar(keys %{ \$tags{\$target} }) . "\\n"; exit 0; }
if (\$cmd eq 'hold')    { if (-e "\$dir/hold_race") { \$tags{\$target}{\$ARGV[1]} = 1; \$save->(); exit 1; } exit 1 if -e "\$dir/fail_hold" || \$tags{\$target}{\$ARGV[1]}++; \$save->(); exit 0; }
if (\$cmd eq 'release') { exit 1 if -e "\$dir/fail_release" || !delete \$tags{\$target}{\$ARGV[1]}; \$save->(); exit 0; }
exit 2;
ZFS
    return $server;
}

sub run_mocked {
    my ($server, $command, %env) = @_;
    local %ENV = (
        %ENV, %env,
        PATH        => "$server->{dir}/bin:$ENV{PATH}",
        CONFIG      => "$server->{dir}/none.cfg",
        plugin_path => "$server->{dir}/plugin",
        sanoid_bin  => "$server->{dir}/bin/sanoid",
        BUDDYBACKUP_UNRAID_VERSION_FILE => "$server->{dir}/none",
    );
    # The script prepends system directories to PATH, so the mocks are exported as functions.
    my $mocks = join '', map { "$_() { \"$server->{dir}/bin/$_\" \"\$@\"; }; export -f $_; " } qw(zfs zpool logger mbuffer zstdmt);
    write_file("$server->{dir}/run.sh", "#!/bin/bash\n$mocks\n$command\n", 0755);
    my $out = `printf "<backup stream>" | bash "$server->{dir}/run.sh" 2>&1`;
    return ($? >> 8, $out);
}

sub run_rc {
    my ($server, $args, %env) = @_;
    return run_mocked($server, "bash \"$rc_script\" $args", %env);
}

sub holds {
    my ($server) = @_;
    return { map { my ($snapshot, $tags) = split /\t/, $_, 2; $snapshot => $tags // '' } split /\n/, slurp($server->{state}) };
}

my $DAILY   = "$PAVEL/data\@autosnap_2027-01-01_00:00:01_daily";
my $WEEKLY  = "$PAVEL/my data\@autosnap_2027-01-01_00:00:01_weekly";
my $HOURLY  = "$PAVEL/data\@autosnap_2027-01-01_10:00:01_hourly";
my $YEARLY  = "$PAVEL/data\@autosnap_2027-01-01_00:00:01_yearly";
my $MANUAL  = "$PAVEL/data\@test1";
my $FOREIGN = "tank/Media\@autosnap_2027-01-01_00:00:01_daily";

sub receive {
    my ($server, $types, $command) = @_;
    my $forced = "bash '$wrapper' --hold '$PAVEL=$types' '$^X' '$plugin_dir/deps/restrict_zfs' --log=stderr --dataset '$PAVEL' --uid a";
    return run_mocked($server, $forced, SSH_ORIGINAL_COMMAND => $command, BUDDYBACKUP_RC_PHP => '/none');
}

my $RECEIVE = "mbuffer  -q -s 128k -m 16M | zstdmt -dc | zfs receive -s -F '$PAVEL/data' 2>&1";

subtest 'kept snapshots are held before a receive starts' => sub {
    my $server = new_server($DAILY => '', $WEEKLY => '', $HOURLY => '', $YEARLY => '', $MANUAL => '', $FOREIGN => '');
    my ($rc, $out) = receive($server, 'daily,weekly,monthly', $RECEIVE);
    is($rc, 0, "receive succeeded: $out");
    is_deeply(holds($server), {
        $DAILY => $HOLD, $WEEKLY => $HOLD, $HOURLY => '', $YEARLY => '', $MANUAL => '', $FOREIGN => '',
    }, 'daily and weekly held (also with a space in the name); hourly, unkept yearly, manual and foreign not');
    like(slurp($server->{log}), qr/zfs hold .*\nzfs receive -s -F \Q$PAVEL\E\/data <backup stream>\n\z/s, 'holds come first and the stream arrives intact');

    write_file($server->{log}, '');
    receive($server, 'daily,weekly,monthly', $RECEIVE);
    unlike(slurp($server->{log}), qr/zfs hold /, 'already held snapshots are left alone');

    for my $spelling ("zfs recv -F $PAVEL/data", "sh -c 'PATH=\$PATH:/sbin zfs receive -F $PAVEL/data 2>&1'", "echo ok; zfs receive -F $PAVEL/data") {
        my $other = new_server($DAILY => '');
        receive($other, 'daily', $spelling);
        is(holds($other)->{$DAILY}, $HOLD, "held before: $spelling");
        like(slurp($other->{log}), qr/^zfs rec(?:v|eive) /m, 'and received');
    }
};

subtest 'other commands do not touch any snapshot' => sub {
    my $server = new_server($DAILY => '');
    my ($rc, $out) = receive($server, 'daily', "zfs get -H receive_resume_token $PAVEL");
    is(slurp($server->{log}), "zfs get -H receive_resume_token $PAVEL\n", 'only the requested command runs');
    for my $forbidden ("zfs hold mine $DAILY", "zfs release $HOLD $DAILY", "zfs destroy $DAILY") {
        write_file($server->{log}, '');
        ($rc) = receive($server, 'daily', $forbidden);
        isnt($rc, 0, "blocked: $forbidden");
        is(slurp($server->{log}), '', 'and not run');
    }
};

subtest 'a receive is refused when its snapshots cannot be protected' => sub {
    for my $failure (qw(fail_hold fail_snapshot_list)) {
        my $server = new_server($DAILY => '');
        write_file("$server->{dir}/$failure", '');
        my ($rc, $out) = receive($server, 'daily', $RECEIVE);
        isnt($rc, 0, "$failure: refused");
        like($out, qr/could not protect the existing snapshots of '\Q$PAVEL\E', receive refused/, 'the buddy sees why');
        unlike(slurp($server->{log}), qr/^zfs receive/m, 'nothing was received');
    }

    my $raced = new_server($DAILY => '');
    write_file("$raced->{dir}/hold_race", '');
    my ($rc) = receive($raced, 'daily', $RECEIVE);
    is($rc, 0, 'a hold placed by a parallel receive is fine');

    my $missing = new_server();
    write_file("$missing->{dir}/datasets", "tank\n");
    ($rc) = receive($missing, 'daily', $RECEIVE);
    is($rc, 0, 'a dataset that does not exist has nothing to protect');
};

subtest 'sanoid pruning hook releases only our hold on the pruned snapshot' => sub {
    my $server = new_server($DAILY => "$HOLD,mine", $WEEKLY => $HOLD, $HOURLY => '');
    my %target = (SANOID_TARGET => "$PAVEL/data");
    my ($rc, $out) = run_rc($server, 'release_pruned_snapshot_hold', %target, SANOID_SNAPNAME => 'autosnap_2027-01-01_00:00:01_daily');
    is($rc, 0, "released: $out");
    is_deeply(holds($server), { $DAILY => 'mine', $WEEKLY => $HOLD, $HOURLY => '' }, 'other tags and snapshots keep their holds');

    ($rc) = run_rc($server, 'release_pruned_snapshot_hold', %target, SANOID_SNAPNAME => 'autosnap_2027-01-01_10:00:01_hourly');
    is($rc, 0, 'a snapshot without a hold can be pruned');

    write_file("$server->{dir}/fail_release", '');
    ($rc) = run_rc($server, 'release_pruned_snapshot_hold', SANOID_TARGET => "$PAVEL/my data", SANOID_SNAPNAME => 'autosnap_2027-01-01_00:00:01_weekly');
    isnt($rc, 0, 'a failed release makes sanoid skip the snapshot');
};

subtest 'releasing a dataset' => sub {
    my $server = new_server($DAILY => $HOLD, $WEEKLY => "$HOLD,mine", $FOREIGN => $HOLD);
    my ($rc, $out) = run_rc($server, "release_dataset_snapshot_holds '$PAVEL'");
    is($rc, 0, "released: $out");
    is_deeply(holds($server), { $DAILY => '', $WEEKLY => 'mine', $FOREIGN => $HOLD }, 'only our holds below the dataset');

    ($rc) = run_rc($server, "release_dataset_snapshot_holds 'tank/gone'");
    is($rc, 0, 'destroyed dataset on an imported pool needs no retry');
    ($rc) = run_rc($server, "release_dataset_snapshot_holds 'offline/data'");
    isnt($rc, 0, 'offline pool reports failure so it is retried');
};

my $php_available = `php -v 2>/dev/null` ? 1 : 0;

SKIP: {
    skip 'php CLI is required', 1 if !$php_available;

    subtest 'retention settings decide what is protected' => sub {
        my $dir = tempdir(CLEANUP => 1);
        my $list = "$dir/protected.list";
        write_file("$dir/plugin.cfg", "ReceiveBackups=\"disable\"\n");
        write_file("$dir/rc", "#!/bin/bash\necho \"\$*\" >> \"$dir/rc.log\"\n[[ ! -e \"$dir/fail\" ]]\n", 0755);
        write_file("$dir/test.php", <<"PHP");
<?php
\$argv = array('test.php', 'noop');
ob_start();
require_once '$rc_php';
ob_end_clean();
\$plugin_config_path = '$dir/plugin.cfg';
\$extra_sanoid_config_path = '$dir/none.cfg';
\$incoming_config_path = '$dir/incoming.cfg';
\$sanoid_config_path = '$dir/sanoid.conf';
\$protected_snapshots_path = '$list';
\$log_script = 'cat >/dev/null';
\$rc = '$dir/rc';
\$empath = '/plugin';
update_sanoid_conf();
sync_snapshot_protection();
file_put_contents('$dir/forced', incoming_forced_command('a', array('$PAVEL', 'tank/my data'), desired_snapshot_protection()));
PHP
        my $sync = sub {
            my ($incoming) = @_;
            write_file("$dir/incoming.cfg", $incoming);
            write_file("$dir/rc.log", '');
            my $out = `php "$dir/test.php" 2>&1`;
            is($out, '', 'no PHP output or warnings');
            return slurp("$dir/rc.log");
        };
        my $buddy = sub {
            my (%o) = (enable => 'yes', destination_dataset => $PAVEL, daily => 7, weekly => 4, monthly => 3, yearly => 0, hourly => 24, @_);
            return join('', map { "$_=\"$o{$_}\"\n" } sort keys %o);
        };

        is($sync->("[a]\n" . $buddy->()), '', 'nothing to release');
        is(slurp($list), "$PAVEL\n", 'protected dataset is listed');
        my $restricted = "/plugin/deps/restrict_zfs --dataset '$PAVEL' --dataset 'tank/my data' --uid 'a'";
        is(slurp("$dir/forced"), "/plugin/scripts/hold_before_receive --hold '$PAVEL=daily,weekly,monthly' $restricted", 'on by default for kept types, never hourly');
        like(slurp("$dir/sanoid.conf"), qr/^    pre_pruning_script = \Q$dir\E\/rc release_pruned_snapshot_hold\n    script_timeout = 30$/m, 'sanoid releases the hold before pruning');

        $sync->("[a]\n" . $buddy->(monthly => 0, yearly => 1));
        like(slurp("$dir/forced"), qr/--hold '\Q$PAVEL\E=daily,weekly,yearly' /, 'follows the retention counts');

        write_file("$dir/fail", '');
        like($sync->("[a]\n" . $buddy->(protect_snapshots => 'no')), qr/^release_dataset_snapshot_holds \Q$PAVEL\E$/m, 'switching off releases the holds');
        is(slurp("$dir/forced"), $restricted, 'and stops placing new ones');
        is(slurp($list), "$PAVEL\n", 'failed release stays listed');
        unlink "$dir/fail";
        like($sync->("[a]\n" . $buddy->(protect_snapshots => 'no')), qr/^release_dataset_snapshot_holds /m, 'and is retried');
        ok(!-e $list, 'list removed once everything is released');

        $sync->("[a]\n" . $buddy->());
        like($sync->("[b]\n" . $buddy->(destination_dataset => 'tank/Other')), qr/^release_dataset_snapshot_holds \Q$PAVEL\E\n\z/m, 'removing a buddy releases its holds only');
        is(slurp($list), "tank/Other\n", 'remaining buddy stays protected');
        like($sync->("[b]\n" . $buddy->(destination_dataset => 'tank/Other', enable => 'no')), qr/^release_dataset_snapshot_holds tank\/Other$/m, 'disabling a buddy releases its holds');
    };
}

subtest 'static: wiring' => sub {
    my $rc = slurp($rc_script);
    like($rc, qr/remove_cron_files\n\s+release_all_snapshot_holds/, 'uninstall releases holds after the cron job is gone');
    like(slurp($rc_php), qr/sync_incoming_buddies\(\);\n\s+sync_snapshot_protection\(\);/, 'holds are released after the forced commands stop placing them');
    ok(-x $wrapper, 'forced command is executable');
    like(slurp($page), qr/Snapshot retention.*name="protect_snapshots".*<\/dl>/s, 'option is part of the snapshot retention settings');
    my ($delegated) = $rc =~ /zfs allow -u "\$\{username\}" (\S+)/;
    like($delegated, qr/\bhold\b/, 'the buddy user may place holds');
    unlike($delegated, qr/release|destroy/, 'but never release them or destroy snapshots');
};

done_testing();
