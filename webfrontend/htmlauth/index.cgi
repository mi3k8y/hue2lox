#!/usr/bin/perl
# hue2lox - web interface
# Pages: bridges (bridges + settings), devices, wizard (Loxone templates), logs

use strict;
use warnings;
no warnings 'once';
use Encode ();
use CGI;
use JSON;
use LoxBerry::System;
use LoxBerry::Web;
use LoxBerry::Log;
use HTML::Template;

require "$lbpbindir/Hue2Lox.pm";

# STDOUT stays a byte stream: LoxBerry's own header and footer print UTF-8
# bytes, and an encoding layer would encode them a second time. Everything
# this script prints itself is encoded explicitly.

my $plugin  = LoxBerry::System::plugindata();
my $version = (ref $plugin eq 'HASH' && $plugin->{PLUGINDB_VERSION}) || $Hue2Lox::VERSION;

my $log = LoxBerry::Log->new(name => 'webui', addtime => 1);
Hue2Lox::init(
    datadir => $lbpdatadir,
    logger  => sub {
        my ($lvl, $msg) = @_;
        $msg = Hue2Lox::bytes($msg);
        $lvl eq 'err' ? LOGERR($msg) : $lvl eq 'warn' ? LOGWARN($msg) : LOGINF($msg);
    },
);

my $cgi    = CGI->new;
my $page   = $cgi->param('page')   // 'bridges';
my $action = $cgi->param('action') // '';
$page = 'bridges' unless $page =~ /^(?:bridges|devices|scenes|wizard|logs)$/;

my $cfg = Hue2Lox::load_config();
my (@notes, @warns, @errors);
my (%del_in, $del_plan);

# Text parameter: trimmed and decoded to characters
sub ptext {
    my ($name) = @_;
    my $v = $cgi->param($name);
    return '' unless defined $v;
    $v = eval { Encode::decode('UTF-8', $v, Encode::FB_CROAK) } // $v;
    $v =~ s/^\s+|\s+$//g;
    return $v;
}

sub pint {
    my ($name, $min, $max, $default) = @_;
    my $v = ptext($name);
    return $default unless $v =~ /^\d+$/;
    return $default if $v < $min || $v > $max;
    return int($v);
}

# All values of a multi-valued parameter (checkbox groups)
sub pmulti {
    my ($name) = @_;
    my @v = $cgi->can('multi_param') ? $cgi->multi_param($name) : $cgi->param($name);
    return grep { defined && length } @v;
}

# Field groups (resource types) that exist on the configured bridges
sub present_types {
    my ($cache) = @_;
    my %seen;
    $seen{ Hue2Lox::field_group($_->{rtype}) } = 1
        for Hue2Lox::flat_resources(grep { ref $_ eq 'HASH' } values %{ $cache->{bridges} });
    return \%seen;
}

# Form field name of a scene (names may contain any character)
sub scene_hex   { return unpack('H*', Encode::encode('UTF-8', $_[0])); }
sub scene_field { return 'n_' . scene_hex($_[0]); }
sub hex_key {
    my ($h) = @_;
    return undef unless defined $h && $h =~ /^(?:[0-9a-f]{2}){1,200}$/;
    return eval { Encode::decode('UTF-8', pack('H*', $h), Encode::FB_CROAK) };
}

sub nlights_text { my ($n) = @_; $n //= 0; return $n == 1 ? '1 light' : "$n lights"; }

# Fingerprint of a delete plan: the preview and the delete must match
sub plan_sig {
    my ($plan) = @_;
    require Digest::MD5;
    return Digest::MD5::md5_hex(join ',', sort map { $_->{rid} } @{ $plan->{items} || [] });
}

# Source the plugin would pick on its own (most lights), ignoring the user's choice
sub default_source {
    my ($cache, $key) = @_;
    local $cfg->{scene_sources} = {};
    return Hue2Lox::scene_source($cfg, $cache, $key);
}

sub target_text {
    my ($t) = @_;
    my $multi = @{ $cfg->{bridges} } > 1;
    return ($multi ? "$t->{bname}: " : '') . $t->{label} . " ($t->{kind}, " . nlights_text($t->{nlights}) . ")";
}

# The scene catalogue: one row per distinct scene name with its number and
# the rooms / zones that have a scene of that name.
sub scene_catalog {
    my ($cache) = @_;
    my $multi = @{ $cfg->{bridges} } > 1;
    my %row;
    for my $b (@{ $cfg->{bridges} }) {
        my $bc = $cache->{bridges}{ $b->{id} };
        next unless ref $bc eq 'HASH';
        for my $s (@{ $bc->{scenes} || [] }) {
            next unless $s->{rtype} eq 'scene';
            my $key = Hue2Lox::scene_key($s->{sname});
            next unless length $key;
            my $r = $row{$key} ||= { key => $key, name => $s->{sname}, rooms => {} };
            my $room = length($s->{group} // '') ? $s->{group} : '?';
            $r->{rooms}{ $multi ? "$b->{name}: $room" : $room } = 1;
        }
    }
    $_->{no} = $cfg->{scene_numbers}{ $_->{key} } // 0 for values %row;
    return [ sort { $a->{no} <=> $b->{no} || $a->{key} cmp $b->{key} } values %row ];
}

sub json_out {
    my ($data) = @_;
    print "Content-Type: application/json; charset=utf-8\nCache-Control: no-store\n\n";
    print JSON->new->utf8->canonical->encode($data);
    exit 0;
}

# ============================================================
# DAEMON CONTROL
# ============================================================
sub daemon_pid {
    open(my $fh, '<', Hue2Lox::pid_file()) or return 0;
    my $pid = <$fh>;
    close $fh;
    return 0 unless defined $pid && $pid =~ /^(\d+)/;
    return kill(0, $1) ? $1 : 0;
}

sub daemon_stop {
    if (my $pid = daemon_pid()) {
        kill 'TERM', $pid;
        for (1 .. 40) {
            last unless kill(0, $pid);
            select(undef, undef, undef, 0.1);
        }
    }
    # Anything left over (e.g. from a version without a pid file)
    system('pkill', '-f', 'hue_eventd\.pl');
    select(undef, undef, undef, 0.3);
    return;
}

sub daemon_start {
    (my $inc = $INC{'LoxBerry/System.pm'} // '') =~ s{/LoxBerry/System\.pm$}{};
    # The daemon detaches itself; this returns as soon as it has forked
    system("$^X -I'$inc' '$lbpbindir/hue_eventd.pl' >/dev/null 2>&1 </dev/null");
    for (1 .. 30) {
        return 1 if daemon_pid();
        select(undef, undef, undef, 0.1);
    }
    return 0;
}

sub daemon_restart {
    daemon_stop();
    return 1 unless $cfg->{daemon_enabled} && @{ $cfg->{bridges} };
    return daemon_start();
}

sub run_discovery {
    my $ms_ip = Hue2Lox::effective_ms_ip($cfg);
    my ($cache, $errs) = Hue2Lox::discover_all($cfg, send_udp => length $ms_ip ? 1 : 0, ms_ip => $ms_ip);
    push @errors, map { "Discovery failed - $_" } @$errs;
    return scalar(@$errs) ? 0 : 1;
}

# ============================================================
# AJAX ACTIONS
# ============================================================
if ($action eq 'register_bridge') {
    my $ip = ptext('bridge_ip');
    json_out({ ok => 0, error => 'Enter a valid bridge IP address first.' }) unless Hue2Lox::valid_host($ip);
    my ($key, $err) = Hue2Lox::register_app($ip);
    json_out({ ok => 0, error => $err }) unless $key;
    my ($pc) = Hue2Lox::bridge_public_config($ip);
    LOGINF("Application key registered on bridge $ip");
    json_out({ ok => 1, app_key => $key, name => (ref $pc eq 'HASH' ? $pc->{name} : '') // '' });
}

if ($action eq 'find_bridges') {
    # Signify's discovery service lists the bridges seen from this internet connection
    my $resp = Hue2Lox::ua(8)->get('https://discovery.meethue.com/');
    my $list = $resp->is_success ? eval { decode_json($resp->decoded_content(charset => 'none')) } : undef;
    json_out({ ok => 0, error => 'Discovery service not reachable (' . $resp->status_line . '). Enter the IP address manually.' })
        unless ref $list eq 'ARRAY';
    my %known = map { $_->{ip} => 1 } @{ $cfg->{bridges} };
    my @found = map { { ip => $_->{internalipaddress}, id => $_->{id} // '', known => $known{ $_->{internalipaddress} } ? 1 : 0 } }
        grep { ref $_ eq 'HASH' && Hue2Lox::valid_host($_->{internalipaddress}) } @$list;
    json_out({ ok => 1, bridges => \@found });
}

if ($action eq 'monitor') {
    my $index = Hue2Lox::load_index();
    my @rows;
    for my $row (reverse @{ Hue2Lox::monitor_tail(80) }) {
        my $text = eval { Encode::decode('UTF-8', $row->{text}, Encode::FB_CROAK) } // $row->{text};
        my $name = '';
        if ($text =~ m{([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})}) {
            $name = $index->{$1}{n} // '';
        }
        my @t = localtime($row->{t});
        push @rows, {
            time => sprintf('%02d:%02d:%02d', @t[2, 1, 0]),
            dir  => $row->{dir},
            text => $text,
            name => $name,
        };
    }
    json_out({ ok => 1, running => daemon_pid() ? 1 : 0, rows => \@rows });
}

# ============================================================
# TEMPLATE DOWNLOADS
# ============================================================
if ($action eq 'download_viu' || $action eq 'download_vo') {
    my $cache = Hue2Lox::load_cache();
    my $only  = ptext('bridge_id');
    my @bridges = map { $cache->{bridges}{ $_->{id} } }
        grep { (!length $only || $_->{id} eq $only) && ref $cache->{bridges}{ $_->{id} } eq 'HASH' }
        @{ $cfg->{bridges} };
    my $title = 'Hue';
    if (@bridges == 1 && @{ $cfg->{bridges} } > 1) {
        my $n = $bridges[0]{name} // '';
        $title = $n =~ /hue/i ? $n : "Hue $n";
    }

    my ($xml, $file);
    if ($action eq 'download_viu') {
        $xml  = Hue2Lox::viu_xml(cfg => $cfg, bridges => \@bridges, port => $cfg->{ms_port}, title => $title);
        $file = 'VIU_hue2lox.xml';
    }
    else {
        my $transport = ptext('transport') eq 'http' ? 'http' : 'udp';
        $xml = Hue2Lox::vo_xml(
            cfg       => $cfg,
            bridges   => \@bridges,
            title     => $title,
            transport => $transport,
            lb_ip     => lb_ip(),
            cmd_port  => $cfg->{cmd_port},
            lb_http   => lb_http(),
        );
        $file = "VO_hue2lox_$transport.xml";
    }
    binmode(STDOUT, ':raw');
    print "Content-Type: application/octet-stream\n";
    print "Content-Disposition: attachment; filename=\"$file\"\n\n";
    print "\xEF\xBB\xBF", Encode::encode('UTF-8', $xml);
    exit 0;
}

if ($action eq 'download_scenes') {
    my $csv = "Number;Scene;Rooms and zones\r\n";
    for my $r (@{ scene_catalog(Hue2Lox::load_cache()) }) {
        my @cols = ($r->{no}, $r->{name}, join(', ', sort keys %{ $r->{rooms} }));
        s/"/""/g for @cols;
        $csv .= join(';', map { qq{"$_"} } @cols) . "\r\n";
    }
    print "Content-Type: text/csv; charset=utf-8\n";
    print "Content-Disposition: attachment; filename=\"hue2lox_scene_numbers.csv\"\n\n";
    print "\xEF\xBB\xBF", Encode::encode('UTF-8', $csv);
    exit 0;
}

# ============================================================
# FORM ACTIONS
# ============================================================
if ($action eq 'save_settings') {
    my $ms = ptext('ms_ip');
    if (length $ms && !Hue2Lox::valid_host($ms)) {
        push @errors, 'Miniserver address is not valid - settings were not saved.';
    }
    else {
        $cfg->{ms_ip}             = $ms;
        $cfg->{ms_port}           = pint('ms_port',  1, 65535, $cfg->{ms_port});
        $cfg->{cmd_port}          = pint('cmd_port', 1, 65535, $cfg->{cmd_port});
        $cfg->{event_reset_ms}    = pint('event_reset_ms', 0, 10000, $cfg->{event_reset_ms});
        $cfg->{resend_min}        = pint('resend_min', 0, 1440, $cfg->{resend_min});
        $cfg->{rotary_full_steps} = pint('rotary_full_steps', 50, 20000, $cfg->{rotary_full_steps});
        if (Hue2Lox::save_config($cfg)) {
            daemon_restart();
            push @notes, 'Settings saved, event daemon restarted.';
            LOGINF("Settings saved");
        }
        else {
            push @errors, 'Could not write the configuration file.';
        }
    }
    $page = 'bridges';
}
elsif ($action eq 'add_bridge') {
    my $ip   = ptext('bridge_ip');
    my $key  = ptext('app_key');
    my $name = ptext('bridge_name');
    $page = 'bridges';
    if (!Hue2Lox::valid_host($ip)) {
        push @errors, 'Enter a valid bridge IP address.';
    }
    elsif (!Hue2Lox::valid_key($key)) {
        push @errors, 'The application key is missing or malformed. Press the link button on the bridge and click Register.';
    }
    elsif (grep { $_->{ip} eq $ip } @{ $cfg->{bridges} }) {
        push @errors, "A bridge with the address $ip is already configured.";
    }
    else {
        # Prove that address and key work before anything is saved
        my $probe = Hue2Lox::api({ ip => $ip, app_key => $key }, 'GET', '/clip/v2/resource/bridge', undef, 8);
        if (!$probe->{ok}) {
            push @errors, $probe->{code} == 403 || $probe->{code} == 401
                ? "The bridge at $ip rejected the application key."
                : "The bridge at $ip did not answer: $probe->{error}";
        }
        else {
            my ($pc) = Hue2Lox::bridge_public_config($ip);
            my $id = ref $pc eq 'HASH' && $pc->{bridgeid} ? lc $pc->{bridgeid} : '';
            $id =~ s/[^a-z0-9]//g;
            my %used = map { $_->{id} => 1 } @{ $cfg->{bridges} };
            if (!length $id || $used{$id}) {
                my $n = 1;
                $n++ while $used{"bridge$n"};
                $id = "bridge$n";
            }
            $name = (ref $pc eq 'HASH' && $pc->{name}) || $ip unless length $name;
            push @{ $cfg->{bridges} }, { id => $id, ip => $ip, app_key => $key, name => $name };
            Hue2Lox::save_config($cfg);
            LOGINF(Hue2Lox::bytes("Bridge added: $name ($ip)"));
            run_discovery();
            daemon_restart();
            push @notes, "Bridge \"$name\" added, devices discovered, event daemon restarted.";
        }
    }
}
elsif ($action eq 'update_bridge') {
    my $b    = Hue2Lox::find_bridge($cfg, ptext('bridge_id'));
    my $ip   = ptext('bridge_ip');
    my $name = ptext('bridge_name');
    $page = 'bridges';
    if (!$b) {
        push @errors, 'Unknown bridge.';
    }
    elsif (!Hue2Lox::valid_host($ip)) {
        push @errors, 'Enter a valid bridge IP address.';
    }
    else {
        $b->{ip}   = $ip;
        $b->{name} = $name if length $name;
        Hue2Lox::save_config($cfg);
        run_discovery();
        daemon_restart();
        push @notes, "Bridge \"$b->{name}\" updated.";
    }
}
elsif ($action eq 'remove_bridge') {
    my $bid = ptext('bridge_id');
    my $b   = Hue2Lox::find_bridge($cfg, $bid);
    $page = 'bridges';
    if ($b) {
        $cfg->{bridges} = [ grep { $_->{id} ne $bid } @{ $cfg->{bridges} } ];
        Hue2Lox::save_config($cfg);
        LOGINF(Hue2Lox::bytes("Bridge removed: $b->{name}"));
        run_discovery();
        daemon_restart();
        push @notes, "Bridge \"$b->{name}\" removed.";
    }
}
elsif ($action eq 'start_daemon') {
    $cfg->{daemon_enabled} = 1;
    Hue2Lox::save_config($cfg);
    daemon_stop();
    if (daemon_start()) { push @notes,  'Event daemon started.'; }
    else                { push @errors, 'The event daemon did not start - see the Logs tab.'; }
    $page = 'bridges';
}
elsif ($action eq 'stop_daemon') {
    $cfg->{daemon_enabled} = 0;
    Hue2Lox::save_config($cfg);
    daemon_stop();
    push @notes, 'Event daemon stopped. It stays off until you start it again.';
    $page = 'bridges';
}
elsif ($action eq 'save_expose') {
    my $cache = Hue2Lox::load_cache();
    my %sel   = map { lc $_ => 1 }
        grep { /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/ } pmulti('x');
    # Entries the form could not show (bridge not readable right now) keep their state
    if (ref $cfg->{expose} eq 'HASH') {
        $sel{$_} = 1 for grep { !exists $cache->{index}{$_} } keys %{ $cfg->{expose} };
    }
    $cfg->{expose} = \%sel;
    if (Hue2Lox::save_config($cfg)) {
        daemon_restart();
        push @notes, scalar(keys %sel) . ' entries selected. Only these are sent to the Miniserver and exported; the event daemon was restarted.';
        LOGINF('Selection saved: ' . scalar(keys %sel) . ' entries');
    }
    else {
        push @errors, 'Could not write the configuration file.';
    }
    $page = 'devices';
}
elsif ($action eq 'save_scene_numbers') {
    my $cache = Hue2Lox::load_cache();
    my (%new, %taken, @dups, @bad);
    for my $r (@{ scene_catalog($cache) }) {
        my $v = ptext(scene_field($r->{key}));
        if ($v !~ /^\d{1,4}$/ || $v < 1) { push @bad, $r->{name}; next; }
        push @dups, $v + 0 if $taken{ $v + 0 }++;
        $new{ $r->{key} } = $v + 0;
    }
    if (@bad) {
        push @errors, 'Not saved - a whole number from 1 to 9999 is needed for: ' . join(', ', @bad);
    }
    elsif (@dups) {
        my %d = map { $_ => 1 } @dups;
        push @errors, 'Not saved - used more than once: ' . join(', ', sort { $a <=> $b } keys %d);
    }
    else {
        # Names that exist on no bridge right now keep their number while it is free
        for my $key (keys %{ $cfg->{scene_numbers} }) {
            next if exists $new{$key};
            my $n = $cfg->{scene_numbers}{$key};
            next if $taken{$n}++;
            $new{$key} = $n;
        }
        $cfg->{scene_numbers} = \%new;
        # Source per scene: stored only where it differs from the automatic choice
        my %src = %{ $cfg->{scene_sources} };
        for my $r (@{ scene_catalog($cache) }) {
            my $v   = ptext('s_' . scene_hex($r->{key}));
            my $ok  = grep { $_->{rid} eq $v } @{ Hue2Lox::scene_instances($cfg, $cache, $r->{key}) };
            next unless $ok;
            my $def = default_source($cache, $r->{key});
            if ($def && $def->{rid} eq $v) { delete $src{ $r->{key} }; }
            else                           { $src{ $r->{key} } = $v; }
        }
        $cfg->{scene_sources} = \%src;
        if (Hue2Lox::save_config($cfg)) {
            Hue2Lox::renumber_cache($cfg);
            daemon_restart();
            push @notes, 'Scene numbers and sources saved, event daemon restarted.';
            LOGINF('Scene numbers saved');
        }
        else {
            push @errors, 'Could not write the configuration file.';
        }
    }
    $page = 'scenes';
}
elsif ($action eq 'copy_scene') {
    $page = 'scenes';
    my $cache = Hue2Lox::load_cache();
    my $key   = hex_key(ptext('k'));
    my $inst  = defined $key ? Hue2Lox::scene_instances($cfg, $cache, $key) : [];
    if (!@$inst) {
        push @errors, 'Unknown scene - re-read the devices and try again.';
    }
    else {
        my $want = ptext('src');
        my ($src) = grep { $_->{rid} eq $want } @$inst;
        $src ||= Hue2Lox::scene_source($cfg, $cache, $key);
        my $all  = Hue2Lox::scene_targets($cfg, $cache);
        my %have = map {; "$_->{b}|$_->{gid}" => 1 } @$inst;
        my %pick = map { $_ => 1 } grep { /^[A-Za-z0-9_\-]+\|[0-9a-f-]{36}$/ } pmulti('t');
        if (ptext('missing')) {
            $pick{"$_->{b}|$_->{owner}"} = 1 for grep { !$have{"$_->{b}|$_->{owner}"} } @$all;
        }
        my @targets = grep { $pick{"$_->{b}|$_->{owner}"} } @$all;
        if (!@targets) {
            push @errors, 'Nothing to copy to - tick at least one room or zone.';
        }
        else {
            LOGINF(Hue2Lox::bytes("Scene copy '$key' from $src->{group} to " . scalar(@targets) . ' target(s) requested'));
            my $res = Hue2Lox::copy_scene($cfg, $src, \@targets);
            my $name = $cache->{scene_names}{$key} // $key;
            for my $r (@$res) {
                my $line = "\"$name\" -> $r->{target}: $r->{msg}";
                if    ($r->{status} eq 'created') { push @notes,  "Copied $line"; }
                elsif ($r->{status} eq 'failed')  { push @errors, "Not copied $line"; }
                else                              { push @warns,  "Not copied $line"; }
            }
        }
    }
}
elsif ($action eq 'delete_preview' || $action eq 'delete_scenes') {
    $page   = 'scenes';
    %del_in = (keep   => ptext('keep'),
               bridge => (ptext('bridge') =~ /^([A-Za-z0-9_\-]+)$/ ? $1 : 'all'),
               groups => [ grep { /^[A-Za-z0-9_\-]+\|[0-9a-f-]{36}$/ } pmulti('g') ]);
    my $plan = Hue2Lox::delete_plan($cfg, %del_in);
    if ($plan->{error}) {
        push @errors, $plan->{error};
    }
    else {
        push @errors, "Bridge not readable: $_" for @{ $plan->{errors} };
        push @warns, 'No scene has number ' . join(', ', @{ $plan->{unknown} }) . ' - ignored.' if @{ $plan->{unknown} };
        my $n = scalar @{ $plan->{items} };
        if ($action eq 'delete_preview') {
            $del_plan = $plan;
        }
        elsif (@{ $plan->{errors} }) {
            push @errors, 'Nothing deleted: not every bridge could be read.';
            $del_plan = $plan;
        }
        elsif (ptext('sig') ne plan_sig($plan)) {
            push @errors, "Nothing deleted: the scenes to delete are not the ones of the preview (now $n) - check the new preview.";
            $del_plan = $plan;
        }
        elsif (!$n) {
            push @notes, 'Nothing to delete.';
        }
        else {
            LOGINF(Hue2Lox::bytes("Scene delete from the web UI: keep '$del_in{keep}', bridge $del_in{bridge}, $n scene(s)"));
            my $r = Hue2Lox::delete_scenes($cfg, $plan->{items});
            push @notes, "Deleted $r->{deleted} of $n scene(s). Scene numbers of the kept scenes are unchanged.";
            push @errors, "Not deleted: \"$_->{name}\" in $_->{group} on $_->{bname}: $_->{msg}" for @{ $r->{failed} };
        }
    }
}
elsif ($action eq 'copy_smart') {
    $page = 'scenes';
    my $cache = Hue2Lox::load_cache();
    my $key   = hex_key(ptext('k'));
    my @inst  = defined $key ? grep { $_->{key} eq $key } @{ Hue2Lox::smart_instances($cfg, $cache) } : ();
    if (!@inst) {
        push @errors, 'Unknown smart scene - re-read the devices and try again.';
    }
    else {
        my $want = ptext('src');
        my ($src) = grep { $_->{rid} eq $want } @inst;
        ($src) = sort { $b->{nlights} <=> $a->{nlights} } @inst unless $src;
        my $all  = Hue2Lox::scene_targets($cfg, $cache);
        my %have = map {; "$_->{b}|$_->{gid}" => 1 } @inst;
        my %pick = map { $_ => 1 } grep { /^[A-Za-z0-9_\-]+\|[0-9a-f-]{36}$/ } pmulti('t');
        if (ptext('missing')) {
            $pick{"$_->{b}|$_->{owner}"} = 1 for grep { !$have{"$_->{b}|$_->{owner}"} } @$all;
        }
        my @targets = grep { $pick{"$_->{b}|$_->{owner}"} } @$all;
        if (!@targets) {
            push @errors, 'Nothing to copy to - tick at least one room or zone.';
        }
        else {
            LOGINF(Hue2Lox::bytes("Smart scene copy '$src->{name}' from $src->{group} to " . scalar(@targets) . ' target(s) requested'));
            my $res = Hue2Lox::copy_smart_scene($cfg, $src, \@targets);
            for my $r (@$res) {
                my $line = "\"$src->{name}\" -> $r->{target}: $r->{msg}";
                if    ($r->{status} eq 'created') { push @notes,  "Copied $line"; }
                elsif ($r->{status} eq 'failed')  { push @errors, "Not copied $line"; }
                else                              { push @warns,  "Not copied $line"; }
            }
        }
    }
}
elsif ($action eq 'save_fields') {
    my $present = present_types(Hue2Lox::load_cache());
    my %fi = map { $_ => 1 } pmulti('fi');
    my %fo = map { $_ => 1 } pmulti('fo');
    my (%in, %out);
    for my $ft (@Hue2Lox::FIELD_TYPES) {
        my $t = $ft->[0];
        # Types that were not on the form keep what they had
        for my $f (@{ $Hue2Lox::INPUTS{$t} || [] }) {
            my $on = $present->{$t} ? $fi{"$t.$f->[0]"} : Hue2Lox::field_in($cfg, $t, $f->[0]);
            $in{"$t.$f->[0]"} = 1 if $on;
        }
        for my $o (@{ $Hue2Lox::OUTPUTS{$t} || [] }) {
            my $on = $present->{$t} ? $fo{"$t.$o->[0]"} : Hue2Lox::field_out($cfg, $t, $o->[0]);
            $out{"$t.$o->[0]"} = 1 if $on;
        }
    }
    $cfg->{fields_in}  = \%in;
    $cfg->{fields_out} = \%out;
    if (Hue2Lox::save_config($cfg)) {
        daemon_restart();
        push @notes, 'Field selection saved, event daemon restarted.';
        LOGINF('Field selection saved');
    }
    else {
        push @errors, 'Could not write the configuration file.';
    }
    $page = 'wizard';
}
elsif ($action eq 'discover') {
    push @notes, 'Devices re-read from all bridges and the current state sent to the Miniserver.'
        if run_discovery();
    $page = 'devices';
}

# ============================================================
# PAGE
# ============================================================
my $template = HTML::Template->new(
    filename          => "$lbptemplatedir/index.html",
    global_vars       => 1,
    loop_context_vars => 1,
    die_on_bad_params => 0,
    default_escape    => 'HTML',
);
my %L = LoxBerry::Web::readlanguage($template, "language.ini");

sub lb_ip {
    my $ip = $ENV{SERVER_ADDR} // '';
    $ip = '' if $ip !~ /^\d+\.\d+\.\d+\.\d+$/ || $ip =~ /^127\./;
    $ip ||= eval { LoxBerry::System::get_localip() } // '';
    $ip ||= eval { LoxBerry::System::lbhostname() } // 'loxberry';
    return $ip;
}

sub lb_http {
    my $port = eval { LoxBerry::System::lbwebserverport() } || 80;
    return 'http://' . lb_ip() . ($port == 80 ? '' : ":$port");
}

# After an upgrade the device cache may lack what this version needs
if (@{ $cfg->{bridges} } && !Hue2Lox::cache_current()) {
    my ($c, $errs) = Hue2Lox::discover_all($cfg);
    push @errors, map { "Discovery failed - $_" } @$errs;
}

my $ms_ip   = Hue2Lox::effective_ms_ip($cfg);
my $running = daemon_pid() ? 1 : 0;
my $cache   = Hue2Lox::load_cache();

$template->param(
    PLUGIN_VERSION  => $version,
    PAGE_BRIDGES    => $page eq 'bridges' ? 1 : 0,
    PAGE_DEVICES    => $page eq 'devices' ? 1 : 0,
    PAGE_SCENES     => $page eq 'scenes'  ? 1 : 0,
    PAGE_WIZARD     => $page eq 'wizard'  ? 1 : 0,
    PAGE_LOGS       => $page eq 'logs'    ? 1 : 0,
    NOTES           => [ map { { TEXT => $_ } } @notes ],
    WARNS           => [ map { { TEXT => $_ } } @warns ],
    ERRORS          => [ map { { TEXT => $_ } } @errors ],
    DAEMON_RUNNING  => $running,
    DAEMON_ENABLED  => $cfg->{daemon_enabled},
    BRIDGE_COUNT    => scalar @{ $cfg->{bridges} },
    MS_IP           => $cfg->{ms_ip},
    MS_IP_EFFECTIVE => $ms_ip,
    MS_PORT         => $cfg->{ms_port},
    CMD_PORT        => $cfg->{cmd_port},
    EVENT_RESET_MS  => $cfg->{event_reset_ms},
    RESEND_MIN      => $cfg->{resend_min},
    ROTARY_FULL     => $cfg->{rotary_full_steps},
    LB_IP           => lb_ip(),
    LB_HTTP         => lb_http(),
);

# ---- bridges ----------------------------------------------------------------
my @bridge_rows;
for my $b (@{ $cfg->{bridges} }) {
    my $bc = $cache->{bridges}{ $b->{id} };
    my ($status, $ok) = ('not discovered yet', 0);
    if (ref $bc eq 'HASH') {
        if ($bc->{ok}) {
            $ok = 1;
            my $n = 0;
            $n += scalar @{ $_->{services} || [] } for @{ $bc->{devices} || [] };
            $status = scalar(@{ $bc->{devices} || [] }) . " devices, $n services, "
                . scalar(@{ $bc->{scenes} || [] }) . ' scenes';
        }
        else {
            $status = 'last discovery failed: ' . ($bc->{error} // 'unknown error');
        }
    }
    push @bridge_rows, {
        B_ID     => $b->{id},
        B_NAME   => $b->{name},
        B_IP     => $b->{ip},
        B_KEY    => Hue2Lox::mask_key($b->{app_key}),
        B_STATUS => $status,
        B_OK     => $ok,
    };
}
$template->param(BRIDGES => \@bridge_rows);

# ---- devices ----------------------------------------------------------------
sub state_text {
    my ($s) = @_;
    my $st = $s->{state} || {};
    my $t  = $s->{rtype};
    my @p;
    if ($t eq 'light' || $t eq 'grouped_light') {
        push @p, defined $st->{on} ? ($st->{on} ? 'on' : 'off') : '?';
        push @p, sprintf('%.0f %%', $st->{bri}) if defined $st->{bri};
        push @p, "$st->{ctk} K" if defined $st->{ctk};
    }
    elsif ($t eq 'button' || $t eq 'relative_rotary') { push @p, 'events'; }
    else {
        my %fmt = (
            motion        => sub { $_[0] ? 'motion' : 'no motion' },
            temperature   => sub { sprintf('%.1f C', $_[0]) },
            lux           => sub { "$_[0] lx" },
            contact       => sub { $_[0] ? 'closed' : 'open' },
            tamper        => sub { $_[0] ? 'tampered' : 'ok' },
            battery       => sub { "$_[0] %" },
            battery_state => sub { ('normal', 'low', 'critical')[ $_[0] ] // '?' },
            online        => sub { $_[0] ? 'online' : 'offline' },
            active        => sub { ('inactive', 'active', 'dynamic')[ $_[0] ] // '?' },
        );
        for my $in (@{ $Hue2Lox::INPUTS{$t} || [] }) {
            my $f = $in->[0];
            push @p, $fmt{$f}->($st->{$f}) if defined $st->{$f} && $fmt{$f};
        }
    }
    return join(', ', @p);
}

if ($page eq 'devices') {
    my @sections;
    my ($total, $chosen) = (0, 0);
    for my $b (@{ $cfg->{bridges} }) {
        my $bc = $cache->{bridges}{ $b->{id} };
        next unless ref $bc eq 'HASH';
        my %rows;
        my $add = sub {
            my ($s, $device) = @_;
            my $t   = $s->{rtype};
            my $cat = Hue2Lox::category($t) or return;
            my $ctl = Hue2Lox::can_command($t);
            my $sel = Hue2Lox::is_exposed($cfg, $t, $s->{rid});
            $total++;
            $chosen++ if $sel;
            push @{ $rows{$cat} }, {
                R_RID    => $s->{rid},
                R_SEL    => $sel,
                R_NAME   => $s->{label},
                R_NO     => ($t eq 'scene' && $s->{no}) ? $s->{no} : 0,
                R_DEVICE => $device // '',
                R_TYPE   => $t,
                R_STATE  => state_text($s),
                R_TOPIC  => "hue/$t/$s->{rid}/",
                R_CMD    => $ctl ? "$t/$s->{rid}/" : '',
                R_FIELDS => join(', ', map { $_->[0] } @{ $Hue2Lox::INPUTS{$t} || [] }),
                R_ONOFF  => ($ctl && $t ne 'scene') ? 1 : 0,
                R_RECALL => $t eq 'scene' ? 1 : 0,
                R_BLINK  => ($t eq 'light' || $t eq 'grouped_light') ? 1 : 0,
            };
        };
        for my $d (@{ $bc->{devices} || [] }) {
            my $info = join(' - ', grep { length } $d->{product} // '', $d->{model} // '');
            $add->($_, $info) for @{ $d->{services} || [] };
        }
        $add->($_, $_->{kind} // '') for @{ $bc->{groups} || [] };
        $add->($_, '') for @{ $bc->{scenes} || [] };
        my @cats;
        for my $c (@Hue2Lox::CATEGORIES) {
            my $list = $rows{ $c->[0] } or next;
            my $picked = grep { $_->{R_SEL} } @$list;
            push @cats, {
                C_TITLE  => $c->[1],
                C_COUNT  => scalar @$list,
                C_PICKED => $picked,
                # Long lists nobody uses start folded (175 scenes...)
                C_FOLDED => (@$list > 30 && !$picked) ? 1 : 0,
                ROWS     => $list,
            };
        }
        my @t = localtime($bc->{fetched} // 0);
        push @sections, {
            S_NAME    => $b->{name},
            S_OK      => $bc->{ok} ? 1 : 0,
            S_ERROR   => $bc->{error} // '',
            S_FETCHED => $bc->{fetched}
                ? sprintf('%04d-%02d-%02d %02d:%02d', $t[5] + 1900, $t[4] + 1, @t[3, 2, 1]) : '',
            CATS      => \@cats,
        };
    }
    $template->param(
        SECTIONS  => \@sections,
        HAS_CACHE => scalar @sections ? 1 : 0,
        SEL_TOTAL => $total,
        SEL_COUNT => $chosen,
        SEL_SAVED => Hue2Lox::selection_saved($cfg),
    );
}

# ---- scene numbers ------------------------------------------------------------
if ($page eq 'scenes') {
    my $cat     = scene_catalog($cache);
    my $targets = Hue2Lox::scene_targets($cfg, $cache);
    my $idx     = 0;
    my $multi   = @{ $cfg->{bridges} } > 1;
    for my $r (@$cat) {
        my $inst = Hue2Lox::scene_instances($cfg, $cache, $r->{key});
        my $src  = Hue2Lox::scene_source($cfg, $cache, $r->{key});
        my $def  = default_source($cache, $r->{key});
        my %have = map {; "$_->{b}|$_->{gid}" => 1 } @$inst;
        $r->{idx}     = ++$idx;
        $r->{sources} = [ map { {
            SO_V   => $_->{rid},
            SO_T   => ($multi ? "$_->{bname}: " : '') . ($_->{group} // '?') . " (" . nlights_text($_->{nlights}) . ")"
                      . ($def && $def->{rid} eq $_->{rid} ? ' - default' : ''),
            SO_SEL => ($src && $src->{rid} eq $_->{rid}) ? 1 : 0,
        } } sort { $b->{nlights} <=> $a->{nlights} || lc($a->{group} // '') cmp lc($b->{group} // '') } @$inst ];
        $r->{targets} = [ map { {
            CT_V   => "$_->{b}|$_->{owner}",
            CT_T   => target_text($_),
            CT_HAS => $have{"$_->{b}|$_->{owner}"} ? 1 : 0,
        } } @$targets ];
        $r->{missing} = grep { !$_->{CT_HAS} } @{ $r->{targets} };
    }
    my ($example) = map { $_->{rid} } grep { $_->{has_scenes} }
        map { @{ $_->{groups} || [] } } grep { ref $_ eq 'HASH' } values %{ $cache->{bridges} };
    $template->param(
        SCN_ROWS => [ map { {
            SC_FIELD => scene_field($_->{key}),
            SC_HEX   => scene_hex($_->{key}),
            SC_IDX   => $_->{idx},
            SC_SOURCES => $_->{sources},
            SC_TARGETS => $_->{targets},
            SC_MISSING => $_->{missing},
            SC_NO    => $_->{no},
            SC_NAME  => $_->{name},
            SC_COUNT => scalar keys %{ $_->{rooms} },
            SC_ROOMS => join(', ', sort keys %{ $_->{rooms} }),
        } } @$cat ],
        SCN_COUNT   => scalar @$cat,
        SCN_EXAMPLE => $example // '<uuid>',
    );
}

# ---- smart scenes (on the scene numbers page) ---------------------------------
if ($page eq 'scenes') {
    my $targets = Hue2Lox::scene_targets($cfg, $cache);
    my $multi   = @{ $cfg->{bridges} } > 1;
    my $all     = Hue2Lox::smart_instances($cfg, $cache);
    my (%by_key, %others);
    for my $i (@$all) {
        push @{ $by_key{ $i->{key} } }, $i;
        push @{ $others{"$i->{b}|$i->{gid}"} }, $i->{name};
    }
    my $idx = 10000;
    my @rows;
    my $sn = $cfg->{smart_numbers} || {};
    for my $key (sort { ($sn->{$a} // 1e9) <=> ($sn->{$b} // 1e9) || lc($by_key{$a}[0]{name}) cmp lc($by_key{$b}[0]{name}) } keys %by_key) {
        my @inst = sort { $b->{nlights} <=> $a->{nlights} || lc($a->{group} // '') cmp lc($b->{group} // '') } @{ $by_key{$key} };
        my %have = map {; "$_->{b}|$_->{gid}" => 1 } @inst;
        my @t = map {
            my $k = "$_->{b}|$_->{owner}";
            my @o = $have{$k} ? () : @{ $others{$k} || [] };
            { CT_V => $k, CT_HAS => $have{$k} ? 1 : 0,
              CT_T => target_text($_) . (@o ? ' - has ' . join(', ', map { "\"$_\"" } @o) : '') }
        } @$targets;
        push @rows, {
            SM_IDX     => ++$idx,
            SM_HEX     => scene_hex($key),
            SM_NAME    => $inst[0]{name},
            SM_NO      => ($cfg->{smart_numbers} || {})->{$key} // '-',
            SM_COUNT   => scalar @inst,
            SM_ROOMS   => join(', ', sort map { ($multi ? "$_->{bname}: " : '') . ($_->{group} // '?') } @inst),
            SM_SOURCES => [ map { {
                SO_V => $_->{rid},
                SO_T => ($multi ? "$_->{bname}: " : '') . ($_->{group} // '?') . ' - ' . $_->{name}
                        . ' (' . nlights_text($_->{nlights}) . ')' . ($_->{rid} eq $inst[0]{rid} ? ' - default' : ''),
                SO_SEL => $_->{rid} eq $inst[0]{rid} ? 1 : 0,
            } } @inst ],
            SM_TARGETS => \@t,
            SM_MISSING => scalar(grep { !$_->{CT_HAS} } @t),
        };
    }
    $template->param(SMART_ROWS => \@rows);
}

# ---- bulk delete (on the scene numbers page) ----------------------------------
if ($page eq 'scenes') {
    my $multi = @{ $cfg->{bridges} } > 1;
    my $bsel  = $del_in{bridge} // 'all';
    my %gsel  = map { $_ => 1 } @{ $del_in{groups} || [] };
    my @rows;
    if ($del_plan) {
        my (%agg, @order);
        for my $it (@{ $del_plan->{items} }) {
            my $k = "$it->{b}|$it->{key}";
            unless ($agg{$k}) { $agg{$k} = { %$it, groups => [] }; push @order, $k; }
            push @{ $agg{$k}{groups} }, $it->{group};
        }
        @rows = map { {
            DR_NAME   => $agg{$_}{name},
            DR_NO     => $agg{$_}{no} || '-',
            DR_GROUPS => join(', ', sort { lc $a cmp lc $b } @{ $agg{$_}{groups} }),
            DR_BRIDGE => $agg{$_}{bname},
            DR_COUNT  => scalar @{ $agg{$_}{groups} },
        } } @order;
    }
    $template->param(
        DEL_KEEP    => $del_in{keep} // '',
        DEL_BRIDGES => [ { V => 'all', T => 'all bridges', SEL => $bsel eq 'all' ? 1 : 0 },
                         map { { V => $_->{id}, T => "$_->{name} (id $_->{id})", SEL => $bsel eq $_->{id} ? 1 : 0 } } @{ $cfg->{bridges} } ],
        DEL_GROUPS  => [ map { { V => "$_->{b}|$_->{owner}", T => target_text($_), SEL => $gsel{"$_->{b}|$_->{owner}"} ? 1 : 0 } }
                         @{ Hue2Lox::scene_targets($cfg, $cache) } ],
        DEL_PREVIEW => $del_plan ? 1 : 0,
        DEL_ROWS    => \@rows,
        DEL_TOTAL   => $del_plan ? scalar @{ $del_plan->{items} } : 0,
        DEL_KEPT    => $del_plan ? $del_plan->{stats}{kept} : 0,
        DEL_PROT    => $del_plan ? $del_plan->{stats}{used_smart} : 0,
        DEL_BTN     => $del_plan ? $del_plan->{stats}{used_button} : 0,
        DEL_OUTSIDE => $del_plan ? $del_plan->{stats}{outside} : 0,
        DEL_SCANNED => $del_plan ? $del_plan->{stats}{scanned} : 0,
        DEL_SIG     => $del_plan ? plan_sig($del_plan) : '',
        DEL_CANDEL  => ($del_plan && @{ $del_plan->{items} } && !@{ $del_plan->{errors} }) ? 1 : 0,
    );
}

# ---- wizard -----------------------------------------------------------------
if ($page eq 'wizard') {
    my @cached = grep { ref $_ eq 'HASH' } map { $cache->{bridges}{ $_->{id} } } @{ $cfg->{bridges} };
    my @opts   = map { { O_ID => $_->{id}, O_NAME => $_->{name} } }
        grep { ref $cache->{bridges}{ $_->{id} } eq 'HASH' } @{ $cfg->{bridges} };
    my ($n_in, $n_out, $n_res) = Hue2Lox::selection_counts($cfg, @cached);
    my $present = present_types($cache);
    my @types;
    for my $ft (@Hue2Lox::FIELD_TYPES) {
        my ($t, $label) = @$ft;
        next unless $present->{$t};
        push @types, {
            T_LABEL => $label,
            T_TYPE  => $t,
            T_IN    => [ map { {
                F_KEY => "$t.$_->[0]", F_NAME => $_->[0], F_TEXT => $_->[1],
                F_PULSE => $_->[2] eq 'p' ? 1 : 0,
                F_ON  => Hue2Lox::field_in($cfg, $t, $_->[0]),
            } } @{ $Hue2Lox::INPUTS{$t} || [] } ],
            T_OUT   => [ map { {
                F_KEY => "$t.$_->[0]", F_TEXT => $_->[1],
                F_ON  => Hue2Lox::field_out($cfg, $t, $_->[0]),
            } } @{ $Hue2Lox::OUTPUTS{$t} || [] } ],
        };
    }
    $template->param(
        WIZ_BRIDGES => \@opts,
        WIZ_MULTI   => @opts > 1 ? 1 : 0,
        WIZ_READY   => @opts ? 1 : 0,
        WIZ_TYPES   => \@types,
        WIZ_N_RES   => $n_res,
        WIZ_N_IN    => $n_in,
        WIZ_N_OUT   => $n_out,
    );
}

# ---- logs -------------------------------------------------------------------
if ($page eq 'logs') {
    my $loglist = LoxBerry::Web::loglist_html(package => 'hue2lox') // '';
    $loglist = eval { Encode::decode('UTF-8', $loglist, Encode::FB_CROAK) } // $loglist
        unless utf8::is_utf8($loglist);
    $template->param(LOGLIST => $loglist);
}

LoxBerry::Web::lbheader("hue2lox V$version", '', 'help.html');
print Encode::encode('UTF-8', $template->output());
LoxBerry::Web::lbfooter();
exit 0;
