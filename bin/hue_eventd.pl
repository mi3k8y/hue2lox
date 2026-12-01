#!/usr/bin/perl
# hue2lox - event daemon
#
# One supervisor process plus one listener process per Hue Bridge.
#
#   listener  : keeps the bridge event stream (SSE) open, turns every state
#               change into UDP datagrams for the Miniserver and every
#               button / rotary event into pulses.
#   supervisor: receives commands from the Miniserver on a UDP port and
#               forwards them to the right bridge over a kept-alive HTTPS
#               connection; restarts listeners that died.
#
# Started by cron.01min (watchdog) and by the web UI. A second instance exits
# immediately because the first one holds the lock file.
#
# Usage: hue_eventd.pl [--foreground]

use strict;
use warnings;
use POSIX qw(setsid WNOHANG);
use Socket qw(SOL_SOCKET SO_KEEPALIVE IPPROTO_TCP MSG_DONTWAIT);
use IO::Socket::INET;
use IO::Socket::SSL;
use IO::Select;
use Fcntl qw(:flock);
use Time::HiRes ();
use JSON;
use LoxBerry::System;
use LoxBerry::Log;

require "$lbpbindir/Hue2Lox.pm";

my $FOREGROUND = grep { $_ eq '--foreground' } @ARGV;

Hue2Lox::init(datadir => $lbpdatadir);
my $cfg = Hue2Lox::load_config();

# Nothing to do: stay silent, the watchdog asks again every minute
exit 0 unless $cfg->{daemon_enabled} && @{ $cfg->{bridges} };

# ---- single instance --------------------------------------------------------
Hue2Lox::ensure_rundir() or die "Cannot create " . Hue2Lox::rundir() . "\n";
open(my $LOCK, '>>', Hue2Lox::lock_file()) or die "Cannot open lock file: $!\n";
exit 0 unless flock($LOCK, LOCK_EX | LOCK_NB);

# ---- detach -----------------------------------------------------------------
unless ($FOREGROUND) {
    my $pid = fork();
    die "fork failed: $!\n" unless defined $pid;
    exit 0 if $pid;
    setsid();
    open(STDIN,  '<', '/dev/null');
    open(STDOUT, '>', '/dev/null');
    open(STDERR, '>', '/dev/null');
}

my $log = LoxBerry::Log->new(name => 'eventd', addtime => 1);
LOGSTART("hue2lox event daemon");

# Names from the bridge may contain non-ASCII characters; the log is bytes
sub linf  { LOGINF(Hue2Lox::bytes($_[0]));  return; }
sub lok   { LOGOK(Hue2Lox::bytes($_[0]));   return; }
sub lwarn { LOGWARN(Hue2Lox::bytes($_[0])); return; }
sub lerr  { LOGERR(Hue2Lox::bytes($_[0]));  return; }
sub ldeb  { LOGDEB(Hue2Lox::bytes($_[0]));  return; }

# At most 20 lines per 10 minutes for warnings that are triggered by traffic
my %limited = (slot => -1, n => 0);
sub lwarn_limited {
    my ($msg) = @_;
    my $slot = int(time / 600);
    %limited = (slot => $slot, n => 0) if $limited{slot} != $slot;
    my $n = ++$limited{n};
    lwarn($msg) if $n <= 20;
    lwarn("Further command warnings are suppressed for up to 10 minutes") if $n == 21;
    return;
}

Hue2Lox::init(logger => sub {
    my ($lvl, $msg) = @_;
    $lvl eq 'err' ? lerr($msg) : $lvl eq 'warn' ? lwarn($msg) : linf($msg);
});

# Perl warnings must never flood the RAM disk the logs live on
my $warnings = 0;
$SIG{__WARN__} = sub {
    return if ++$warnings > 25;
    my $w = $_[0];
    chomp $w;
    lwarn("perl: $w");
};

if (open(my $fh, '>', Hue2Lox::pid_file())) {
    print $fh $$;
    close $fh;
}

my $MS_IP = Hue2Lox::effective_ms_ip($cfg);
if (length $MS_IP) {
    linf("State updates go to $MS_IP:$cfg->{ms_port} (UDP)");
}
else {
    lwarn("No Miniserver address known - state updates are not sent. Set it on the Settings page.");
}

# -I path of the LoxBerry libraries, for child scripts started from here
(my $LBINC = $INC{'LoxBerry/System.pm'} // '') =~ s{/LoxBerry/System\.pm$}{};

# ---- command socket ---------------------------------------------------------
my ($CMD, $cmd_retry);
sub open_cmd_port {
    $cmd_retry = time + 30;
    $CMD = IO::Socket::INET->new(
        LocalPort => $cfg->{cmd_port},
        Proto     => 'udp',
        ReuseAddr => 1,
    );
    return $CMD ? 1 : 0;
}
if (open_cmd_port()) {
    linf("Listening for commands on UDP port $cfg->{cmd_port}");
}
else {
    lerr("Cannot open UDP port $cfg->{cmd_port} for commands: $! - retrying every 30 s; control from Loxone via UDP is unavailable until then");
}

# ---- supervisor -------------------------------------------------------------
my $STOP = 0;
$SIG{TERM} = $SIG{INT} = sub { $STOP = 1; };
$SIG{HUP}  = 'IGNORE';
$SIG{PIPE} = 'IGNORE';

# Scene numbers and command routing come from the device cache. If there is
# none yet (first start) or it stems from an older plugin version (upgrade),
# build it before the listeners start.
unless (Hue2Lox::cache_current()) {
    linf("No current device cache - reading the devices from the bridges");
    system($^X, "-I$LBINC", "$lbpbindir/hue_grabber.pl", '--no-udp');
}

my (%kids, %respawn);
spawn($_) for @{ $cfg->{bridges} };

my $sel = $CMD ? IO::Select->new($CMD) : undef;
until ($STOP) {
    if ($sel) {
        handle_commands() if $sel->can_read(1);
    }
    else {
        Time::HiRes::sleep(1);
        if (time >= $cmd_retry && open_cmd_port()) {
            $sel = IO::Select->new($CMD);
            linf("Listening for commands on UDP port $cfg->{cmd_port}");
        }
    }
    while ((my $pid = waitpid(-1, WNOHANG)) > 0) {
        my $b = delete $kids{$pid} or next;
        next if $STOP;
        lwarn("[$b->{name}] listener process ended - restarting in 5 s");
        $respawn{ $b->{id} } = [ time + 5, $b ];
    }
    for my $bid (keys %respawn) {
        next if $respawn{$bid}[0] > time;
        spawn($respawn{$bid}[1]);
        delete $respawn{$bid};
    }
}

linf("Stopping");
kill 'TERM', keys %kids if %kids;
for (1 .. 30) {
    while ((my $pid = waitpid(-1, WNOHANG)) > 0) { delete $kids{$pid}; }
    last unless %kids;
    Time::HiRes::sleep(0.1);
}
kill 'KILL', keys %kids if %kids;
unlink Hue2Lox::pid_file();
LOGEND;
exit 0;

# ============================================================
# SUPERVISOR: listeners
# ============================================================
sub spawn {
    my ($b) = @_;
    my $pid = fork();
    unless (defined $pid) {
        lerr("[$b->{name}] fork failed: $!");
        $respawn{ $b->{id} } = [ time + 30, $b ];
        return;
    }
    if ($pid == 0) {
        $SIG{TERM} = $SIG{INT} = 'DEFAULT';
        close $LOCK;
        close $CMD if $CMD;
        Hue2Lox::detach_connections();
        my $ok = eval { listener($b); 1 };
        lerr("[$b->{name}] listener crashed: $@") unless $ok;
        POSIX::_exit($ok ? 0 : 1);
    }
    $kids{$pid} = $b;
    linf("[$b->{name}] listener started for $b->{ip} (pid $pid)");
    return;
}

# ============================================================
# SUPERVISOR: commands from the Miniserver
# ============================================================
sub handle_commands {
    my (%merged, @order);
    # Keys that start something, as opposed to keys that set a level.
    # (Declared here, not at file level: the main loop above never returns,
    # so a file-level initialisation below it would never run.)
    my %TRIGGER = (scene => 1, scene_copy => 1, smart_scene => 1, recall => 1, dynamic => 1, alert => 1);
    # Drain everything that is queued and merge per resource: when a slider
    # floods us, only the latest value of each key reaches the bridge.
    while (@order < 200) {
        my $peer = $CMD->recv(my $buf, 8192, MSG_DONTWAIT);
        last unless defined $peer;
        for my $line (split /[\r\n]+/, $buf) {
            next unless $line =~ /\S/;
            my $c = Hue2Lox::parse_command($line);
            unless ($c) {
                $line =~ s/[^\x20-\x7e]/?/g;
                $line = substr($line, 0, 120);
                Hue2Lox::monitor(RX => "$line  -> rejected: not a valid command");
                lwarn_limited("Rejected command: $line");
                next;
            }
            my $key = "$c->{rtype}/$c->{rid}";
            if (my $m = $merged{$key}) {
                for my $k (keys %{ $c->{kv} }) {
                    my $v = $c->{kv}{$k};
                    if ($k eq 'dim' && exists $m->{kv}{dim}) {
                        $m->{kv}{dim} += $v;                 # relative steps add up
                    }
                    elsif ($TRIGGER{$k} && !$v && $m->{kv}{$k}) {
                        # A trigger sent as a pulse (value, then 0 right after):
                        # the 0 must not cancel the trigger that is still waiting
                    }
                    else {
                        $m->{kv}{$k} = $v;                   # levels: the newest wins
                    }
                }
                $m->{bridge} = $c->{bridge} if defined $c->{bridge};
            }
            else {
                $merged{$key} = $c;
                push @order, $key;
            }
        }
    }
    for my $key (@order) {
        my $c    = $merged{$key};
        my $text = "$key/" . join('&', map { "$_=$c->{kv}{$_}" } sort keys %{ $c->{kv} });
        my $r    = Hue2Lox::execute($cfg, $c);
        Hue2Lox::monitor(RX => "$text  -> $r->{msg}");
        if ($r->{ok}) { ldeb("Command $text -> $r->{msg}"); }
        else          { lwarn_limited("Command $text failed: $r->{msg}"); }
    }
    return;
}

# ============================================================
# LISTENER (one process per bridge)
# ============================================================
sub listener {
    my ($b)  = @_;
    my $ppid = getppid();
    my %st   = (
        b             => $b,
        name          => $b->{name},
        ppid          => $ppid,
        last          => {},     # topic -> last value sent (states only)
        timers        => {},     # topic -> time when it falls back to 0
        scene_active  => {},     # room (grouped_light id) -> { scene id => activation order }
        scene_seq     => 0,
        udp           => undef,
        udp_retry     => 0,
        last_resend   => time,
        rediscover_at => 0,
        synced        => 0,
    );
    my ($backoff, $fails) = (2, 0);
    while (1) {
        POSIX::_exit(0) if getppid() != $ppid;
        my $started = time;
        eval { sse_session(\%st); 1 };
        my $err = $@ || 'event stream ended';
        chomp $err;
        if (time - $started > 60) { ($backoff, $fails) = (2, 0); }
        $fails++;
        my $text = "[$st{name}] $err - reconnecting in $backoff s (attempt $fails)";
        if    ($fails < 3)                      { lwarn($text); }
        elsif ($fails == 3 || $fails % 30 == 0) { lerr($text); }
        my $until = Time::HiRes::time() + $backoff;
        while (Time::HiRes::time() < $until) {
            POSIX::_exit(0) if getppid() != $ppid;
            run_timers(\%st);
            Time::HiRes::sleep(0.2);
        }
        $backoff = $backoff * 2 > 60 ? 60 : $backoff * 2;
    }
}

sub sse_session {
    my ($st) = @_;
    my $b = $st->{b};
    my ($host, $port) = $b->{ip} =~ /^(.*?)(?::(\d+))?$/;
    $port ||= 443;

    my $sock = IO::Socket::SSL->new(
        PeerHost        => $host,
        PeerPort        => $port,
        Proto           => 'tcp',
        Timeout         => 8,
        SSL_verify_mode => SSL_VERIFY_NONE,
    );
    unless ($sock) {
        # For a plain TCP failure the useful text is in $!, not in $SSL_ERROR
        my ($os, $ssl) = ("$!", $SSL_ERROR // '');
        my $why = (length $os && $ssl =~ /^$|configuration failed/) ? $os : $ssl;
        die "cannot connect to $b->{ip}: " . ($why || 'unknown error') . "\n";
    }

    # Detect a dead peer (power cut, cable) within ~90 s instead of never.
    # 4/5/6 = TCP_KEEPIDLE / TCP_KEEPINTVL / TCP_KEEPCNT on Linux.
    eval {
        setsockopt($sock, SOL_SOCKET, SO_KEEPALIVE, pack('l', 1));
        setsockopt($sock, IPPROTO_TCP, 4, pack('l', 60));
        setsockopt($sock, IPPROTO_TCP, 5, pack('l', 10));
        setsockopt($sock, IPPROTO_TCP, 6, pack('l', 3));
    };

    print $sock join("\r\n",
        'GET /eventstream/clip/v2 HTTP/1.1',
        "Host: $host",
        "hue-application-key: $b->{app_key}",
        'Accept: text/event-stream',
        'Cache-Control: no-cache',
        'Connection: keep-alive',
        '', '')
        or die "cannot send request: $!\n";
    $sock->blocking(0);

    my $sel = IO::Select->new($sock);
    my %p   = (buf => '', headers => 0, chunked => 0, left => 0, crlf => 0, body => '');
    my $connected = time;
    my $last_rx   = time;
    my $live      = 0;

    while (1) {
        POSIX::_exit(0) if getppid() != $st->{ppid};
        run_timers($st);
        housekeeping($st) if $live;
        die "no response from the bridge\n" if !$p{headers} && time - $connected > 15;
        die "event stream silent for 30 minutes\n" if time - $last_rx > 1800;

        unless ($sock->pending) {
            next unless $sel->can_read(next_wait($st));
        }
        my $n = sysread($sock, my $data, 16384);
        unless (defined $n) {
            next if $!{EAGAIN} || $!{EWOULDBLOCK} || $!{EINTR};
            die "read error: $!\n";
        }
        die "connection closed by the bridge\n" if $n == 0;
        $last_rx = time;
        $p{buf} .= $data;
        my @events = sse_feed(\%p);

        if ($p{headers} && !$live) {
            # Stream is open: anything that changes from now on is queued in
            # the socket, so the snapshot cannot miss an update.
            snapshot($st);
            $live = 1;
        }
        handle_event($st, $_) for @events;
    }
}

# How long select may sleep: until the next pending reset, at most 1 s
sub next_wait {
    my ($st) = @_;
    my $wait = 1;
    my $now  = Time::HiRes::time();
    for my $due (values %{ $st->{timers} }) {
        my $d = $due - $now;
        $wait = $d if $d < $wait;
    }
    return $wait < 0.01 ? 0.01 : $wait;
}

# HTTP response head, chunked transfer decoding and SSE framing.
# Consumes $p->{buf}; returns the payloads of all complete events.
sub sse_feed {
    my ($p) = @_;
    unless ($p->{headers}) {
        my $i = index($p->{buf}, "\r\n\r\n");
        if ($i < 0) {
            die "oversized response header\n" if length($p->{buf}) > 65536;
            return ();
        }
        my $head = substr($p->{buf}, 0, $i + 4, '');
        my ($status) = $head =~ m{^HTTP/\d(?:\.\d)?\s+(\d{3})};
        die "malformed response from the bridge\n" unless defined $status;
        die "application key rejected by the bridge (HTTP $status) - register the bridge again\n"
            if $status == 401 || $status == 403;
        die "event stream returned HTTP $status\n" unless $status == 200;
        $p->{chunked} = $head =~ /^Transfer-Encoding:[ \t]*chunked/mi ? 1 : 0;
        $p->{headers} = 1;
    }
    if ($p->{chunked}) {
        while (1) {
            if ($p->{left} > 0) {
                my $take = length($p->{buf}) < $p->{left} ? length($p->{buf}) : $p->{left};
                last unless $take;
                $p->{body} .= substr($p->{buf}, 0, $take, '');
                $p->{left} -= $take;
                $p->{crlf} = 1 if $p->{left} == 0;
                next;
            }
            if ($p->{crlf}) {
                last if length($p->{buf}) < 2;
                substr($p->{buf}, 0, 2, '');
                $p->{crlf} = 0;
                next;
            }
            last unless $p->{buf} =~ s/^([0-9a-fA-F]+)[^\r\n]*\r\n//;
            my $size = hex($1);
            die "event stream ended by the bridge\n" if $size == 0;
            $p->{left} = $size;
        }
    }
    else {
        $p->{body} .= $p->{buf};
        $p->{buf} = '';
    }
    $p->{body} =~ s/\r\n/\n/g;
    my @events;
    while ($p->{body} =~ s/^(.*?)\n\n//s) {
        my @data;
        for my $line (split /\n/, $1) {
            push @data, $1 if $line =~ /^data:[ ]?(.*)$/;
        }
        push @events, join("\n", @data) if @data;
    }
    die "event buffer overflow\n" if length($p->{body}) > 4_000_000;
    return @events;
}

# Full state of the bridge; only values that differ from what the Miniserver
# already has are sent (everything on the very first run).
sub snapshot {
    my ($st) = @_;
    my ($res, $err) = Hue2Lox::fetch_resources($st->{b});
    die "state snapshot failed: $err\n" unless $res;
    my @lines;
    push @lines, state_lines($st, $_) for @$res;

    # Active scene number of every room and zone of this bridge
    $st->{scene_active} = {};
    scene_track($st, $_) for @$res;
    my $info = Hue2Lox::scene_info();
    my %rooms = map { $_->{g} => 1 } grep { ($_->{b} // '') eq $st->{b}{id} } values %$info;
    push @lines, scene_line($st, $_) for sort keys %rooms;

    # Active smart scene of every room and zone of this bridge
    $st->{smart_active} = {};
    smart_track($st, $_) for @$res;
    my $sinfo = Hue2Lox::smart_info();
    my %srooms = map { $_->{g} => 1 } grep { ($_->{b} // '') eq $st->{b}{id} } values %$sinfo;
    push @lines, smart_line($st, $_) for sort keys %srooms;

    transmit($st, \@lines);
    my $selected = grep { ref $_ eq 'HASH' && Hue2Lox::category($_->{type})
            && Hue2Lox::is_exposed($cfg, $_->{type}, $_->{id}) } @$res;
    lok("[$st->{name}] event stream connected, $selected selected resource(s), "
        . scalar(@lines) . " value(s) " . ($st->{synced} ? 'changed while offline' : 'sent'));
    $st->{synced} = 1;
    return;
}

# The bridge may pack several changes of the same resource into one frame.
# The Miniserver evaluates each command recognition once per datagram, so a
# batch must not carry the same topic twice: of several values only the
# newest is kept.
sub coalesce {
    my ($lines) = @_;
    my %newest;
    for my $i (0 .. $#$lines) {
        $newest{$1} = $i if $lines->[$i] =~ /^([^=]+)=/;
    }
    return [ map { $lines->[$_] }
        grep { $lines->[$_] !~ /^([^=]+)=/ || $newest{$1} == $_ } 0 .. $#$lines ];
}

sub handle_event {
    my ($st, $json) = @_;
    my $containers = eval { decode_json($json) };
    return unless ref $containers eq 'ARRAY';
    my (@lines, %rooms, %srooms, %armed);
    for my $c (@$containers) {
        next unless ref $c eq 'HASH';
        my $type = $c->{type} // '';
        if ($type eq 'error') {
            lwarn_limited("[$st->{name}] bridge reported an error event");
            next;
        }
        # Devices were added or removed: refresh the device cache shortly
        $st->{rediscover_at} ||= time + 15 if $type eq 'add' || $type eq 'delete';
        next unless $type eq 'update' || $type eq 'add';
        for my $r (@{ ref $c->{data} eq 'ARRAY' ? $c->{data} : [] }) {
            push @lines, state_lines($st, $r);
            my $room = scene_track($st, $r);
            $rooms{$room} = 1 if defined $room;
            my $sroom = smart_track($st, $r);
            $srooms{$sroom} = 1 if defined $sroom;

            # Button presses and dial rotations
            my ($ev, $arm) = event_lines($st, $r);
            next unless @$ev;
            # An event value (button code, dial steps) is sent, then falls
            # back to 0. If the previous event of the same input has not been
            # reset yet - a pending timer, or an earlier event in this very
            # frame - deliver what we have and the 0 first, so that this
            # event is a change of its own.
            my @again = grep { $armed{$_} || $st->{timers}{$_} } @$arm;
            if (@again) {
                transmit($st, coalesce(\@lines)) if @lines;
                @lines = ();
                delete @{ $st->{timers} }{@again};
                transmit($st, [ map { "$_=0" } @again ]);
            }
            push @lines, @$ev;
            for my $topic (@$arm) {
                $armed{$topic} = 1;
                $st->{timers}{$topic} = Time::HiRes::time() + $cfg->{event_reset_ms} / 1000;
            }
        }
    }
    push @lines, scene_line($st, $_) for sort keys %rooms;
    push @lines, smart_line($st, $_) for sort keys %srooms;
    transmit($st, coalesce(\@lines));
    return;
}

# State fields of one (possibly partial) resource that changed
sub state_lines {
    my ($st, $r) = @_;
    return () unless ref $r eq 'HASH' && defined $r->{id};
    my $t = $r->{type} // '';
    return () unless Hue2Lox::category($t);
    return () unless Hue2Lox::is_exposed($cfg, $t, $r->{id});
    my $base = "hue/$t/$r->{id}";
    my $last = $st->{last};
    my @out;
    for my $p (Hue2Lox::state_pairs($r)) {
        my $topic = "$base/$p->[0]";
        next if defined $last->{$topic} && $last->{$topic} eq $p->[1];
        # Remembered in any case (level is derived from on and bri), but only
        # the selected fields go out
        $last->{$topic} = $p->[1];
        push @out, "$topic=$p->[1]" if Hue2Lox::field_in($cfg, $t, $p->[0]);
    }
    if (($t eq 'light' || $t eq 'grouped_light') && defined $last->{"$base/on"}) {
        # level = what a Loxone dimmer would show: 0 when off, else brightness
        my $level = $last->{"$base/on"} ? ($last->{"$base/bri"} // 100) : 0;
        unless (defined $last->{"$base/level"} && $last->{"$base/level"} eq $level) {
            $last->{"$base/level"} = $level;
            push @out, "$base/level=$level" if Hue2Lox::field_in($cfg, $t, 'level');
        }
    }
    return @out;
}

# Keeps track of which scenes are active. Scenes do not have to be selected
# for this - what is reported is the scene *number* of the room they belong
# to. Returns the grouped_light id of that room when something changed.
sub scene_track {
    my ($st, $r) = @_;
    return undef unless ref $r eq 'HASH' && ($r->{type} // '') eq 'scene';
    return undef unless ref $r->{status} eq 'HASH' && defined $r->{status}{active};
    my $info = Hue2Lox::scene_info()->{ $r->{id} // '' } or return undef;
    my $room = $info->{g};
    my $act  = $st->{scene_active}{$room} ||= {};
    if ($r->{status}{active} eq 'inactive') { delete $act->{ $r->{id} }; }
    else                                    { $act->{ $r->{id} } = ++$st->{scene_seq}; }
    return $room;
}

# "hue/grouped_light/<id>/scene=<n>" when the active scene of a room changed
sub scene_line {
    my ($st, $room) = @_;
    return () unless Hue2Lox::is_exposed($cfg, 'grouped_light', $room);
    my $act = $st->{scene_active}{$room} || {};
    # Should two scenes claim to be active, the one activated last counts
    my ($cur) = sort { $act->{$b} <=> $act->{$a} } keys %$act;
    my $n = 0;
    if (defined $cur) {
        my $info = Hue2Lox::scene_info()->{$cur};
        $n = $info->{n} if $info;
    }
    my $topic = "hue/grouped_light/$room/scene";
    return () if defined $st->{last}{$topic} && $st->{last}{$topic} eq $n;
    $st->{last}{$topic} = $n;
    return Hue2Lox::field_in($cfg, 'grouped_light', 'scene') ? ("$topic=$n") : ();
}

# Same for smart scenes (resource field "state": active / inactive)
sub smart_track {
    my ($st, $r) = @_;
    return undef unless ref $r eq 'HASH' && ($r->{type} // '') eq 'smart_scene';
    return undef unless defined $r->{state} && !ref $r->{state};
    my $info = Hue2Lox::smart_info()->{ $r->{id} // '' } or return undef;
    my $room = $info->{g};
    my $act  = $st->{smart_active}{$room} ||= {};
    if ($r->{state} eq 'active') { $act->{ $r->{id} } = ++$st->{scene_seq}; }
    else                         { delete $act->{ $r->{id} }; }
    return $room;
}

# "hue/grouped_light/<id>/smart_scene=<name|0>" and ".../smart_scene_no=<n>"
# when the active smart scene of a room changed
sub smart_line {
    my ($st, $room) = @_;
    return () unless Hue2Lox::is_exposed($cfg, 'grouped_light', $room);
    return () unless Hue2Lox::field_in($cfg, 'grouped_light', 'smart_scene_no');
    my $act = $st->{smart_active}{$room} || {};
    my ($cur) = sort { $act->{$b} <=> $act->{$a} } keys %$act;
    my $info = defined $cur ? Hue2Lox::smart_info()->{$cur} : undef;
    my ($n, $name) = $info ? ($info->{n}, $info->{name}) : (0, '0');
    my $topic = "hue/grouped_light/$room/smart_scene_no";
    return () if defined $st->{last}{$topic} && $st->{last}{$topic} eq $n;
    $st->{last}{$topic} = $n;
    return ("hue/grouped_light/$room/smart_scene=$name", "$topic=$n");
}

# Button presses and dial rotations. These are events, not states: every one
# is sent. Returns the lines and the topics of the analog event values, which
# the caller lets fall back to 0 so that two identical events in a row are
# still two changes for the Miniserver.
sub event_lines {
    my ($st, $r) = @_;
    my $e = Hue2Lox::event_info($r) or return ([], []);
    my $t = $r->{type};
    return ([], []) unless Hue2Lox::is_exposed($cfg, $t, $r->{id});
    my $base  = "hue/$t/$r->{id}";
    my $reset = $cfg->{event_reset_ms} > 0;
    my (@out, @arm);
    if ($e->{kind} eq 'button') {
        if (Hue2Lox::field_in($cfg, $t, 'event')) {
            push @out, "$base/event=$e->{code}";
            push @arm, "$base/event" if $reset;
        }
        push @out, "$base/$e->{event}" if Hue2Lox::field_in($cfg, $t, $e->{event});
        return (\@out, \@arm);
    }
    my $pos = ($st->{last}{"$base/pos"} // 0) + $e->{steps} * 100 / $cfg->{rotary_full_steps};
    $pos = $pos < 0 ? 0 : $pos > 100 ? 100 : $pos;
    $pos = sprintf('%.1f', $pos) + 0;
    $st->{last}{"$base/pos"} = $pos;
    if (Hue2Lox::field_in($cfg, $t, 'steps')) {
        push @out, "$base/steps=$e->{steps}";
        push @arm, "$base/steps" if $reset;
    }
    my $dir = $e->{steps} > 0 ? 'cw' : 'ccw';
    push @out, "$base/$dir"     if Hue2Lox::field_in($cfg, $t, $dir);
    push @out, "$base/pos=$pos" if Hue2Lox::field_in($cfg, $t, 'pos');
    return (\@out, \@arm);
}

sub run_timers {
    my ($st) = @_;
    return unless %{ $st->{timers} };
    my $now = Time::HiRes::time();
    my @due = grep { $st->{timers}{$_} <= $now } sort keys %{ $st->{timers} };
    return unless @due;
    delete @{ $st->{timers} }{@due};
    transmit($st, [ map { "$_=0" } @due ]);
    return;
}

sub housekeeping {
    my ($st) = @_;
    my $now = time;
    # Periodic full refresh, so a restarted Miniserver gets its values back
    if ($cfg->{resend_min} > 0 && $now - $st->{last_resend} >= $cfg->{resend_min} * 60) {
        $st->{last_resend} = $now;
        my @lines = map { "$_=$st->{last}{$_}" }
            grep { m{^hue/([^/]+)/[^/]+/([^/]+)$} && Hue2Lox::field_in($cfg, $1, $2) }
            sort keys %{ $st->{last} };
        transmit($st, \@lines);
        ldeb("[$st->{name}] periodic refresh: " . scalar(@lines) . " value(s)");
    }
    if ($st->{rediscover_at} && $now >= $st->{rediscover_at}) {
        $st->{rediscover_at} = 0;
        linf("[$st->{name}] devices changed on the bridge - refreshing the device list");
        system("$^X -I'$LBINC' '$lbpbindir/hue_grabber.pl' --no-udp >/dev/null 2>&1 </dev/null &");
    }
    return;
}

sub transmit {
    my ($st, $lines) = @_;
    return unless @$lines;
    if (!$st->{udp} && length $MS_IP && time >= $st->{udp_retry}) {
        $st->{udp} = Hue2Lox::udp_socket($MS_IP, $cfg->{ms_port});
        $st->{udp_retry} = time + 30;
    }
    Hue2Lox::udp_send($st->{udp}, $lines);
    return;
}
