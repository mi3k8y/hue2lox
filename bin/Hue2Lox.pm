package Hue2Lox;
# hue2lox - shared library
# Used by the event daemon, the discovery script and both CGIs, so that the
# data model, the UDP topic format and the command grammar exist in one place.
#
# State topics (LoxBerry -> Miniserver, UDP):
#     hue/<rtype>/<uuid>/<field>=<value>
# Event pulses (LoxBerry -> Miniserver, UDP, no value):
#     hue/<rtype>/<uuid>/<token>
# Commands (Miniserver -> LoxBerry, UDP or ctrl.cgi):
#     <rtype>/<uuid>/<key>=<value>[&<key>=<value>...]

use strict;
use warnings;
use JSON;
use LWP::UserAgent;
use HTTP::Request;
use IO::Socket::INET;
use File::Path qw(make_path);
use Fcntl qw(:flock);
use Encode ();
use Time::HiRes ();
use POSIX ();

our $VERSION = '0.7.0';
our $RUNDIR  = $ENV{HUE2LOX_RUNDIR} || '/dev/shm/hue2lox';
our $DATADIR = '';
our $LOGGER  = sub { };

my $UUID_RE = qr/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/;

my %DEFAULTS = (
    ms_ip             => '',
    ms_port           => 56071,
    cmd_port          => 56072,
    event_reset_ms    => 300,
    resend_min        => 30,
    rotary_full_steps => 1000,
    daemon_enabled    => 1,
);

# Button events as delivered by the bridge -> integer code for an analog input
our %BUTTON_CODE = (
    initial_press        => 1,
    repeat               => 2,
    short_release        => 3,
    long_release         => 4,
    double_short_release => 5,
    long_press           => 6,
);

# Resource types that hang below a "device" and are worth exposing
my %SERVICE_ORDER = (
    light               => 1,
    button              => 2,
    relative_rotary     => 3,
    motion              => 4,
    camera_motion       => 5,
    temperature         => 6,
    light_level         => 7,
    contact             => 8,
    tamper              => 9,
    device_power        => 10,
    zigbee_connectivity => 11,
    zgp_connectivity    => 12,
);

# Category of every exposed resource type (drives the UI and the XML export)
our %CATEGORY = (
    light                       => 'lights',
    grouped_light               => 'groups',
    scene                       => 'scenes',
    smart_scene                 => 'scenes',
    entertainment_configuration => 'scenes',
    button                      => 'controls',
    relative_rotary             => 'controls',
    motion                      => 'sensors',
    camera_motion               => 'sensors',
    grouped_motion              => 'sensors',
    temperature                 => 'sensors',
    light_level                 => 'sensors',
    grouped_light_level         => 'sensors',
    contact                     => 'sensors',
    tamper                      => 'sensors',
    device_power                => 'health',
    zigbee_connectivity         => 'health',
    zgp_connectivity            => 'health',
);

our @CATEGORIES = (
    [ lights   => 'Lights' ],
    [ groups   => 'Rooms, zones and grouped lights' ],
    [ scenes   => 'Scenes, smart scenes, entertainment areas' ],
    [ controls => 'Buttons and rotary dials' ],
    [ sensors  => 'Motion, temperature, light level, contact' ],
    [ health   => 'Battery and connectivity' ],
);

# Inputs offered per resource type: [ field, title suffix, kind ]
# kind: a = analog value, p = digital pulse (token without value)
our %INPUTS = (
    light => [
        [ on    => 'on',                 'a' ],
        [ bri   => 'brightness',         'a' ],
        [ level => 'level',              'a' ],
        [ ct    => 'color temp (mirek)', 'a' ],
        [ ctk   => 'color temp (K)',     'a' ],
        [ x     => 'color x',            'a' ],
        [ y     => 'color y',            'a' ],
    ],
    grouped_light => [
        [ on    => 'on',           'a' ],
        [ bri   => 'brightness',   'a' ],
        [ level => 'level',        'a' ],
        [ scene          => 'scene number',       'a' ],
        [ smart_scene_no => 'smart scene number', 'a' ],
    ],
    scene                       => [ [ active => 'active', 'a' ] ],
    smart_scene                 => [ [ active => 'active', 'a' ] ],
    entertainment_configuration => [ [ active => 'active', 'a' ] ],
    button => [
        [ event                => 'event code',     'a' ],
        [ initial_press        => 'pressed',        'p' ],
        [ short_release        => 'short press',    'p' ],
        [ long_press           => 'long press',     'p' ],
        [ long_release         => 'long release',   'p' ],
        [ repeat               => 'repeat (held)',  'p' ],
        [ double_short_release => 'double press',   'p' ],
    ],
    relative_rotary => [
        [ steps => 'steps (signed)',        'a' ],
        [ pos   => 'position 0-100',        'a' ],
        [ cw    => 'turned clockwise',      'p' ],
        [ ccw   => 'turned counter-clockw', 'p' ],
    ],
    motion              => [ [ motion      => 'motion',        'a' ] ],
    camera_motion       => [ [ motion      => 'motion',        'a' ] ],
    grouped_motion      => [ [ motion      => 'motion',        'a' ] ],
    temperature         => [ [ temperature => 'temperature',   'a' ] ],
    light_level         => [ [ lux         => 'lux',           'a' ] ],
    grouped_light_level => [ [ lux         => 'lux',           'a' ] ],
    contact             => [ [ contact     => 'contact',       'a' ] ],
    tamper              => [ [ tamper      => 'tamper',        'a' ] ],
    device_power        => [
        [ battery       => 'battery',       'a' ],
        [ battery_state => 'battery state', 'a' ],
    ],
    zigbee_connectivity => [ [ online => 'online', 'a' ] ],
    zgp_connectivity    => [ [ online => 'online', 'a' ] ],
);

# Commands offered per controllable resource type:
# [ key, title suffix, command when on, command when off, analog ]
our %OUTPUTS = (
    light => [
        [ onoff => 'on/off',         'on=1',      'on=0', 0 ],
        [ bri   => 'brightness',     'bri=<v.1>', '',     1 ],
        [ dim   => 'dim relative',   'dim=<v.1>', '',     1 ],
        [ ctk   => 'color temp (K)', 'ctk=<v>',   '',     1 ],
        [ rgb   => 'Loxone color',   'rgb=<v>',   '',     1 ],
    ],
    scene => [
        [ recall  => 'recall',         'recall=1', '', 0 ],
        [ dynamic => 'recall dynamic', 'recall=2', '', 0 ],
    ],
    smart_scene                 => [ [ onoff => 'on/off', 'on=1', 'on=0', 0 ] ],
    entertainment_configuration => [ [ onoff => 'on/off', 'on=1', 'on=0', 0 ] ],
);
$OUTPUTS{grouped_light} = [
    @{ $OUTPUTS{light} },
    [ scene      => 'scene number',      'scene=<v>',      '', 1 ],
    [ scene_copy => 'copy scene number', 'scene_copy=<v>', '', 1 ],
    [ smart_scene => 'smart scene number', 'smart_scene=<v>', '', 1 ],
];

# Resource types that share the field settings of another type
my %FIELD_GROUP = (
    camera_motion       => 'motion',
    grouped_motion      => 'motion',
    grouped_light_level => 'light_level',
    zgp_connectivity    => 'zigbee_connectivity',
);

# Types as shown on the field selection, in display order
our @FIELD_TYPES = (
    [ grouped_light               => 'Room / zone / home' ],
    [ light                       => 'Light' ],
    [ scene                       => 'Scene' ],
    [ smart_scene                 => 'Smart scene' ],
    [ entertainment_configuration => 'Entertainment area' ],
    [ button                      => 'Button' ],
    [ relative_rotary             => 'Rotary dial' ],
    [ motion                      => 'Motion' ],
    [ temperature                 => 'Temperature' ],
    [ light_level                 => 'Light level' ],
    [ contact                     => 'Contact' ],
    [ tamper                      => 'Tamper' ],
    [ device_power                => 'Battery' ],
    [ zigbee_connectivity         => 'Connectivity' ],
);

# What is selected until the user saves a selection of his own
my %DEFAULT_EXPOSE  = (groups => 1, controls => 1);
my %DEFAULT_IN_OFF  = map { $_ => 1 } qw(
    light.ct light.ctk light.x light.y
    button.initial_press button.repeat button.double_short_release
);
my %DEFAULT_OUT_OFF = map { $_ => 1 } qw(
    light.dim light.ctk light.rgb
    grouped_light.dim grouped_light.ctk grouped_light.rgb
    scene.dynamic
    grouped_light.scene_copy
);

my %CMD_TYPES = map { $_ => 1 }
    qw(light grouped_light scene smart_scene entertainment_configuration);

# ============================================================
# INIT / LOGGING
# ============================================================
sub init {
    my (%o) = @_;
    $DATADIR = $o{datadir} if defined $o{datadir};
    $LOGGER  = $o{logger}  if ref $o{logger} eq 'CODE';
    return 1;
}

sub _log { my ($lvl, $msg) = @_; eval { $LOGGER->($lvl, $msg) }; return; }

# Log files and the monitor file are byte streams: encode once, here
sub bytes {
    my ($s) = @_;
    $s = '' unless defined $s;
    utf8::encode($s) if utf8::is_utf8($s);
    return $s;
}

# ---- selection: which resources and which of their fields are in use --------
# Only selected resources are sent to the Miniserver and exported into the
# Loxone templates. Commands are accepted for every resource regardless.
sub field_group { return $FIELD_GROUP{ $_[0] // '' } // ($_[0] // ''); }

sub selection_saved { return ref $_[0]{expose} eq 'HASH' ? 1 : 0; }

sub is_exposed {
    my ($cfg, $rtype, $rid) = @_;
    my $h = $cfg->{expose};
    return $h->{ $rid // '' } ? 1 : 0 if ref $h eq 'HASH';
    return $DEFAULT_EXPOSE{ $CATEGORY{ $rtype // '' } // '' } ? 1 : 0;
}

sub field_in {
    my ($cfg, $rtype, $field) = @_;
    my $key = field_group($rtype) . ".$field";
    my $h   = $cfg->{fields_in};
    return $h->{$key} ? 1 : 0 if ref $h eq 'HASH';
    return $DEFAULT_IN_OFF{$key} ? 0 : 1;
}

sub field_out {
    my ($cfg, $rtype, $key) = @_;
    my $h = $cfg->{fields_out};
    return $h->{"$rtype.$key"} ? 1 : 0 if ref $h eq 'HASH';
    return $DEFAULT_OUT_OFF{"$rtype.$key"} ? 0 : 1;
}

sub rundir   { return $RUNDIR; }
sub category { return $CATEGORY{ $_[0] // '' }; }

sub config_file { return "$DATADIR/config.json"; }
sub cache_file  { return "$DATADIR/devices_cache.json"; }
sub pid_file    { return "$RUNDIR/eventd.pid"; }
sub lock_file   { return "$RUNDIR/eventd.lock"; }
sub monitor_file{ return "$RUNDIR/monitor.log"; }

sub ensure_rundir {
    make_path($RUNDIR) unless -d $RUNDIR;
    return -d $RUNDIR ? 1 : 0;
}

# ============================================================
# JSON FILES
# ============================================================
sub read_json {
    my ($f) = @_;
    return undef unless defined $f && -f $f;
    open(my $fh, '<:raw', $f) or return undef;
    local $/;
    my $raw = <$fh>;
    close $fh;
    return undef unless defined $raw && length $raw;
    return eval { decode_json($raw) };
}

# Atomic write: a reader never sees a half-written file
sub write_json {
    my ($f, $d, $mode) = @_;
    my $tmp = "$f.tmp$$";
    open(my $fh, '>:raw', $tmp) or do { _log(err => "Cannot write $tmp: $!"); return 0; };
    print $fh JSON->new->utf8->pretty->canonical->encode($d);
    close $fh;
    chmod($mode, $tmp) if defined $mode;
    unless (rename($tmp, $f)) {
        _log(err => "Cannot rename $tmp -> $f: $!");
        unlink $tmp;
        return 0;
    }
    return 1;
}

# ============================================================
# CONFIG
# ============================================================
sub load_config {
    my $cfg = read_json(config_file());
    $cfg = {} unless ref $cfg eq 'HASH';
    $cfg->{bridges} = [] unless ref $cfg->{bridges} eq 'ARRAY';
    $cfg->{bridges} = [ grep { ref $_ eq 'HASH' && $_->{ip} } @{ $cfg->{bridges} } ];
    my $n = 0;
    for my $b (@{ $cfg->{bridges} }) {
        $n++;
        $b->{id}      = "bridge$n" unless defined $b->{id} && length $b->{id};
        $b->{name}    = $b->{ip}   unless defined $b->{name} && length $b->{name};
        $b->{app_key} = ''         unless defined $b->{app_key};
    }
    for my $k (keys %DEFAULTS) {
        $cfg->{$k} = $DEFAULTS{$k} unless defined $cfg->{$k};
    }
    for my $k (qw(ms_port cmd_port event_reset_ms resend_min rotary_full_steps)) {
        $cfg->{$k} = $DEFAULTS{$k} unless $cfg->{$k} =~ /^\d+$/;
        $cfg->{$k} = int($cfg->{$k});
    }
    $cfg->{ms_port}  = $DEFAULTS{ms_port}  if $cfg->{ms_port}  < 1 || $cfg->{ms_port}  > 65535;
    $cfg->{cmd_port} = $DEFAULTS{cmd_port} if $cfg->{cmd_port} < 1 || $cfg->{cmd_port} > 65535;
    $cfg->{rotary_full_steps} = $DEFAULTS{rotary_full_steps} if $cfg->{rotary_full_steps} < 1;
    $cfg->{daemon_enabled} = $cfg->{daemon_enabled} ? 1 : 0;
    for my $k (qw(expose fields_in fields_out)) {
        delete $cfg->{$k} unless ref $cfg->{$k} eq 'HASH';
    }
    $cfg->{scene_numbers} = {} unless ref $cfg->{scene_numbers} eq 'HASH';
    $cfg->{scene_sources} = {} unless ref $cfg->{scene_sources} eq 'HASH';
    # Field sets saved before scene numbers existed: switch the new field on
    if (($cfg->{schema} // 1) < 2) {
        $cfg->{fields_in}{'grouped_light.scene'}  = 1 if ref $cfg->{fields_in} eq 'HASH';
        $cfg->{fields_out}{'grouped_light.scene'} = 1 if ref $cfg->{fields_out} eq 'HASH';
        $cfg->{schema} = 2;
    }
    return $cfg;
}

sub save_config {
    my ($cfg) = @_;
    make_path($DATADIR) unless -d $DATADIR;
    return write_json(config_file(), $cfg, 0600);
}

# Miniserver address: explicit setting first, else Miniserver 1 from LoxBerry
sub effective_ms_ip {
    my ($cfg) = @_;
    return $cfg->{ms_ip} if defined $cfg->{ms_ip} && length $cfg->{ms_ip};
    my %ms = eval { LoxBerry::System::get_miniservers() };
    return '' unless %ms && ref $ms{1} eq 'HASH';
    return $ms{1}{IPAddress} // '';
}

sub find_bridge {
    my ($cfg, $bid) = @_;
    return undef unless defined $bid;
    for my $b (@{ $cfg->{bridges} }) {
        return $b if $b->{id} eq $bid;
    }
    return undef;
}

sub valid_host {
    my ($h) = @_;
    return defined $h && $h =~ /^[A-Za-z0-9][A-Za-z0-9.\-]*(?::\d{1,5})?$/ ? 1 : 0;
}

sub valid_key {
    my ($k) = @_;
    return defined $k && $k =~ /^[A-Za-z0-9_\-]{16,128}$/ ? 1 : 0;
}

sub mask_key {
    my ($k) = @_;
    return '(not set)' unless defined $k && length $k;
    my $len = length $k;
    return '*' x $len if $len <= 8;
    return substr($k, 0, 4) . ('*' x 8) . substr($k, -4);
}

# ============================================================
# HUE REST
# ============================================================
my %UA;

sub ua {
    my ($timeout) = @_;
    $timeout ||= 8;
    $UA{$timeout} //= LWP::UserAgent->new(
        agent      => "hue2lox/$VERSION",
        timeout    => $timeout,
        keep_alive => 4,
        ssl_opts   => { verify_hostname => 0, SSL_verify_mode => 0 },
    );
    return $UA{$timeout};
}

# A forked child must not reuse (or shut down) TLS connections it inherited
# from its parent, so park them where they are never touched again.
my @PARKED;

sub detach_connections {
    push @PARKED, values %UA;
    %UA = ();
    return;
}

# Returns { ok, code, status, data, error }
sub api {
    my ($bridge, $method, $path, $body, $timeout) = @_;
    my $req = HTTP::Request->new($method => "https://$bridge->{ip}$path");
    $req->header('hue-application-key' => $bridge->{app_key})
        if defined $bridge->{app_key} && length $bridge->{app_key};
    $req->header('Accept' => 'application/json');
    if (defined $body) {
        $req->header('Content-Type' => 'application/json');
        $req->content(encode_json($body));
    }
    my $resp = ua($timeout)->request($req);
    my $raw  = $resp->decoded_content(charset => 'none');
    my $data = (defined $raw && length $raw) ? eval { decode_json($raw) } : undef;
    my $r = {
        ok     => $resp->is_success ? 1 : 0,
        code   => $resp->code,
        status => $resp->status_line,
        data   => $data,
    };
    unless ($r->{ok}) {
        my $detail = '';
        if (ref $data eq 'HASH' && ref $data->{errors} eq 'ARRAY' && @{ $data->{errors} }) {
            $detail = $data->{errors}[0]{description} // '';
        }
        $r->{error} = $r->{status} . (length $detail ? " ($detail)" : '');
    }
    return $r;
}

# Unauthenticated bridge info: name, bridgeid, software version
sub bridge_public_config {
    my ($ip) = @_;
    my $r = api({ ip => $ip }, 'GET', '/api/0/config', undef, 6);
    return (undef, $r->{error} // 'no data') unless $r->{ok} && ref $r->{data} eq 'HASH';
    return ($r->{data}, undef);
}

# Link-button registration. Returns (app_key, undef) or (undef, error text).
sub register_app {
    my ($ip) = @_;
    my $r = api({ ip => $ip }, 'POST', '/api',
        { devicetype => 'hue2lox#loxberry', generateclientkey => JSON::true }, 10);
    return (undef, $r->{error} // 'request failed') unless $r->{ok};
    my $first = ref $r->{data} eq 'ARRAY' ? $r->{data}[0] : undef;
    return (undef, 'unexpected bridge response') unless ref $first eq 'HASH';
    if (ref $first->{success} eq 'HASH' && $first->{success}{username}) {
        return ($first->{success}{username}, undef);
    }
    if (ref $first->{error} eq 'HASH') {
        return (undef, $first->{error}{description} // 'bridge refused the request');
    }
    return (undef, 'unexpected bridge response');
}

# All resources of a bridge in one request. Returns (arrayref, undef) or (undef, error).
sub fetch_resources {
    my ($bridge) = @_;
    my $r = api($bridge, 'GET', '/clip/v2/resource', undef, 20);
    return (undef, $r->{error} // 'request failed') unless $r->{ok};
    return (undef, 'bridge returned no resource list')
        unless ref $r->{data} eq 'HASH' && ref $r->{data}{data} eq 'ARRAY';
    return ($r->{data}{data}, undef);
}

# ============================================================
# RESOURCE -> STATE FIELDS
# ============================================================
sub _r1 { return sprintf('%.1f', $_[0]) + 0; }
sub _r2 { return sprintf('%.2f', $_[0]) + 0; }
sub _r4 { return sprintf('%.4f', $_[0]) + 0; }

# Returns a list of [ field, value ] for everything that is a *state*.
# Works on full resources and on the partial resources of SSE updates alike:
# a field is only reported when the bridge actually delivered it.
sub state_pairs {
    my ($r) = @_;
    return () unless ref $r eq 'HASH';
    my $t = $r->{type} // '';
    my @p;

    if ($t eq 'light' || $t eq 'grouped_light') {
        if (ref $r->{on} eq 'HASH' && exists $r->{on}{on}) {
            push @p, [ on => $r->{on}{on} ? 1 : 0 ];
        }
        if (ref $r->{dimming} eq 'HASH' && defined $r->{dimming}{brightness}) {
            push @p, [ bri => _r2($r->{dimming}{brightness}) ];
        }
        my $ct = $r->{color_temperature};
        if (ref $ct eq 'HASH' && defined $ct->{mirek} && $ct->{mirek} > 0) {
            push @p, [ ct  => int($ct->{mirek}) ];
            push @p, [ ctk => int(1000000 / $ct->{mirek} + 0.5) ];
        }
        my $c = $r->{color};
        if (ref $c eq 'HASH' && ref $c->{xy} eq 'HASH'
            && defined $c->{xy}{x} && defined $c->{xy}{y}) {
            push @p, [ x => _r4($c->{xy}{x}) ], [ y => _r4($c->{xy}{y}) ];
        }
    }
    elsif ($t eq 'motion' || $t eq 'camera_motion' || $t eq 'grouped_motion') {
        my $m = $r->{motion};
        if (ref $m eq 'HASH') {
            if (ref $m->{motion_report} eq 'HASH' && exists $m->{motion_report}{motion}) {
                push @p, [ motion => $m->{motion_report}{motion} ? 1 : 0 ];
            }
            elsif (exists $m->{motion}) {
                push @p, [ motion => $m->{motion} ? 1 : 0 ];
            }
        }
    }
    elsif ($t eq 'temperature') {
        my $m = $r->{temperature};
        if (ref $m eq 'HASH') {
            my $v = ref $m->{temperature_report} eq 'HASH'
                ? $m->{temperature_report}{temperature} : undef;
            $v = $m->{temperature} unless defined $v;
            push @p, [ temperature => _r2($v) ] if defined $v;
        }
    }
    elsif ($t eq 'light_level' || $t eq 'grouped_light_level') {
        my $m = $r->{light};
        if (ref $m eq 'HASH') {
            my $v = ref $m->{light_level_report} eq 'HASH'
                ? $m->{light_level_report}{light_level} : undef;
            $v = $m->{light_level} unless defined $v;
            # The bridge reports 10000 * log10(lux) + 1
            push @p, [ lux => _r1(10 ** (($v - 1) / 10000)) ] if defined $v;
        }
    }
    elsif ($t eq 'contact') {
        my $m = $r->{contact_report};
        if (ref $m eq 'HASH' && defined $m->{state}) {
            push @p, [ contact => $m->{state} eq 'contact' ? 1 : 0 ];
        }
    }
    elsif ($t eq 'tamper') {
        if (ref $r->{tamper_reports} eq 'ARRAY') {
            my $tampered = grep { ref $_ eq 'HASH' && ($_->{state} // '') eq 'tampered' }
                @{ $r->{tamper_reports} };
            push @p, [ tamper => $tampered ? 1 : 0 ];
        }
    }
    elsif ($t eq 'device_power') {
        my $m = $r->{power_state};
        if (ref $m eq 'HASH') {
            push @p, [ battery => int($m->{battery_level}) ] if defined $m->{battery_level};
            if (defined $m->{battery_state}) {
                my %s = (normal => 0, low => 1, critical => 2);
                push @p, [ battery_state => $s{ $m->{battery_state} } // 0 ];
            }
        }
    }
    elsif ($t eq 'zigbee_connectivity' || $t eq 'zgp_connectivity') {
        push @p, [ online => $r->{status} eq 'connected' ? 1 : 0 ]
            if defined $r->{status} && !ref $r->{status};
    }
    elsif ($t eq 'scene') {
        if (ref $r->{status} eq 'HASH' && defined $r->{status}{active}) {
            my %s = (inactive => 0, static => 1, dynamic_palette => 2);
            push @p, [ active => $s{ $r->{status}{active} } // 0 ];
        }
    }
    elsif ($t eq 'smart_scene') {
        push @p, [ active => $r->{state} eq 'active' ? 1 : 0 ]
            if defined $r->{state} && !ref $r->{state};
    }
    elsif ($t eq 'entertainment_configuration') {
        push @p, [ active => $r->{status} eq 'active' ? 1 : 0 ]
            if defined $r->{status} && !ref $r->{status};
    }
    return @p;
}

# Event of a button / rotary resource, or undef when the resource carries none.
#   button:          { kind => 'button', event => 'short_release', code => 3 }
#   relative_rotary: { kind => 'rotary', steps => -45, action => 'repeat' }
sub event_info {
    my ($r) = @_;
    return undef unless ref $r eq 'HASH';
    my $t = $r->{type} // '';
    if ($t eq 'button' && ref $r->{button} eq 'HASH') {
        my $b  = $r->{button};
        my $ev = ref $b->{button_report} eq 'HASH' ? $b->{button_report}{event} : undef;
        $ev = $b->{last_event} unless defined $ev;
        return undef unless defined $ev && !ref $ev && $ev =~ /^[a-z_]+$/;
        return { kind => 'button', event => $ev, code => $BUTTON_CODE{$ev} // 0 };
    }
    if ($t eq 'relative_rotary' && ref $r->{relative_rotary} eq 'HASH') {
        my $rr = $r->{relative_rotary};
        my $e  = ref $rr->{rotary_report} eq 'HASH' ? $rr->{rotary_report} : $rr->{last_event};
        return undef unless ref $e eq 'HASH' && ref $e->{rotation} eq 'HASH';
        my $steps = int($e->{rotation}{steps} // 0);
        my $dir   = $e->{rotation}{direction} // '';
        return undef unless $steps > 0;
        $steps = -$steps if $dir eq 'counter_clock_wise';
        return { kind => 'rotary', steps => $steps, action => $e->{action} // '' };
    }
    return undef;
}

# List of "hue/..=.." lines for the selected ones of a set of *full* resources
sub full_state_lines {
    my ($resources, $cfg) = @_;
    my @lines;
    for my $r (@$resources) {
        next unless ref $r eq 'HASH' && $r->{id} && $CATEGORY{ $r->{type} // '' };
        my $t = $r->{type};
        next unless is_exposed($cfg, $t, $r->{id});
        my $base = "hue/$t/$r->{id}";
        my %v;
        for my $p (state_pairs($r)) {
            push @lines, "$base/$p->[0]=$p->[1]" if field_in($cfg, $t, $p->[0]);
            $v{ $p->[0] } = $p->[1];
        }
        if (($t eq 'light' || $t eq 'grouped_light') && defined $v{on} && field_in($cfg, $t, 'level')) {
            push @lines, "$base/level=" . ($v{on} ? ($v{bri} // 100) : 0);
        }
    }
    return @lines;
}

# ============================================================
# DEVICE MODEL
# ============================================================
sub _service_label {
    my ($r, $dname) = @_;
    my $t = $r->{type};
    if ($t eq 'light') {
        my $n = ref $r->{metadata} eq 'HASH' ? $r->{metadata}{name} : undef;
        return defined $n && length $n ? $n : $dname;
    }
    if ($t eq 'button') {
        my $c = ref $r->{metadata} eq 'HASH' ? $r->{metadata}{control_id} : undef;
        return defined $c ? "$dname button $c" : "$dname button";
    }
    return "$dname dial" if $t eq 'relative_rotary';
    return $dname;
}

# Turns the flat resource list of one bridge into devices / groups / scenes
# with resolved, human readable names.
sub build_model {
    my ($resources) = @_;
    my (%by_id, %by_type);
    for my $r (@$resources) {
        next unless ref $r eq 'HASH' && defined $r->{id} && defined $r->{type};
        $by_id{ $r->{id} } = $r;
        push @{ $by_type{ $r->{type} } }, $r;
    }
    my $name_of = sub {
        my ($r) = @_;
        return undef unless ref $r eq 'HASH' && ref $r->{metadata} eq 'HASH';
        return $r->{metadata}{name};
    };
    my $owner_name = sub {
        my ($ref, $fallback) = @_;
        return $fallback unless ref $ref eq 'HASH';
        return 'Home' if ($ref->{rtype} // '') eq 'bridge_home';
        my $n = $name_of->($by_id{ $ref->{rid} // '' });
        return defined $n && length $n ? $n : $fallback;
    };
    my %index;

    # ---- devices and their services --------------------------------------
    my @devices;
    for my $d (@{ $by_type{device} || [] }) {
        my $dname = $name_of->($d);
        $dname = 'Device' unless defined $dname && length $dname;
        my @services;
        for my $s (@{ ref $d->{services} eq 'ARRAY' ? $d->{services} : [] }) {
            next unless ref $s eq 'HASH';
            my $r = $by_id{ $s->{rid} // '' } or next;
            next unless $SERVICE_ORDER{ $r->{type} };
            my $label = _service_label($r, $dname);
            my %state = map { $_->[0] => $_->[1] } state_pairs($r);
            if ($r->{type} eq 'light' && defined $state{on}) {
                $state{level} = $state{on} ? ($state{bri} // 100) : 0;
            }
            my $ctl = ref $r->{metadata} eq 'HASH' ? $r->{metadata}{control_id} : undef;
            push @services, {
                rid   => $r->{id},
                rtype => $r->{type},
                label => $label,
                state => \%state,
                (defined $ctl ? (control_id => int($ctl)) : ()),
                (ref $r->{color} eq 'HASH' ? (has_color => 1) : ()),
                (ref $r->{color_temperature} eq 'HASH' ? (has_ct => 1) : ()),
            };
            $index{ $r->{id} } = { t => $r->{type}, n => $label };
        }
        next unless @services;
        @services = sort {
            $SERVICE_ORDER{ $a->{rtype} } <=> $SERVICE_ORDER{ $b->{rtype} }
                || ($a->{control_id} // 0) <=> ($b->{control_id} // 0)
                || $a->{label} cmp $b->{label}
        } @services;
        my $pd = ref $d->{product_data} eq 'HASH' ? $d->{product_data} : {};
        push @devices, {
            id       => $d->{id},
            name     => $dname,
            product  => $pd->{product_name} // '',
            model    => $pd->{model_id}     // '',
            services => \@services,
        };
    }
    @devices = sort { lc $a->{name} cmp lc $b->{name} || $a->{id} cmp $b->{id} } @devices;

    # ---- lights of every room and zone -----------------------------------
    my %lights_of;    # room / zone id -> number of lights
    for my $grp (@{ $by_type{room} || [] }, @{ $by_type{zone} || [] }) {
        $lights_of{ $grp->{id} } = scalar group_light_ids($grp, \%by_id);
    }

    # ---- rooms / zones / home: grouped services --------------------------
    my @groups;
    for my $t (qw(grouped_light grouped_motion grouped_light_level)) {
        for my $g (@{ $by_type{$t} || [] }) {
            my $owner = $g->{owner};
            my $kind  = ref $owner eq 'HASH' ? ($owner->{rtype} // '') : '';
            $kind = 'home' if $kind eq 'bridge_home';
            my $gname = $owner_name->($owner, 'Group');
            my %state = map { $_->[0] => $_->[1] } state_pairs($g);
            if ($t eq 'grouped_light' && defined $state{on}) {
                $state{level} = $state{on} ? ($state{bri} // 100) : 0;
            }
            push @groups, {
                rid   => $g->{id},
                rtype => $t,
                label => $gname,
                kind  => $kind,
                owner => (ref $owner eq 'HASH' ? $owner->{rid} : undef) // '',
                nlights => $lights_of{ ref $owner eq 'HASH' ? ($owner->{rid} // '') : '' } // 0,
                state => \%state,
            };
            $index{ $g->{id} } = { t => $t, n => $gname };
        }
    }
    my %kind_order = (home => 0, room => 1, zone => 2);
    @groups = sort {
        ($kind_order{ $a->{kind} } // 9) <=> ($kind_order{ $b->{kind} } // 9)
            || lc $a->{label} cmp lc $b->{label}
            || $a->{rtype} cmp $b->{rtype}
    } @groups;

    # ---- scenes, smart scenes, entertainment areas ------------------------
    my @scenes;
    for my $t (qw(scene smart_scene entertainment_configuration)) {
        for my $s (@{ $by_type{$t} || [] }) {
            my $sname = $name_of->($s);
            $sname = 'Scene' unless defined $sname && length $sname;
            my $gname = $t eq 'entertainment_configuration'
                ? 'Entertainment' : $owner_name->($s->{group}, '');
            my $label = length $gname ? "$gname / $sname" : $sname;
            my %state = map { $_->[0] => $_->[1] } state_pairs($s);
            push @scenes, {
                rid   => $s->{id},
                rtype => $t,
                label => $label,
                group => $gname,
                sname => $sname,
                gid   => (ref $s->{group} eq 'HASH' ? $s->{group}{rid} : undef) // '',
                gtype => (ref $s->{group} eq 'HASH' ? $s->{group}{rtype} : undef) // '',
                nlights => $lights_of{ ref $s->{group} eq 'HASH' ? ($s->{group}{rid} // '') : '' } // 0,
                state => \%state,
            };
            $index{ $s->{id} } = { t => $t, n => $label };
        }
    }
    @scenes = sort { lc $a->{label} cmp lc $b->{label} || $a->{rtype} cmp $b->{rtype} } @scenes;

    return { devices => \@devices, groups => \@groups, scenes => \@scenes, index => \%index };
}

# Bumped whenever the cache gains fields that older versions did not write
our $CACHE_VERSION = 4;

# False when there is no cache or it was written by an older plugin version:
# the caller should then run a discovery.
sub cache_current {
    my $c = read_json(cache_file());
    return (ref $c eq 'HASH' && ($c->{v} // 1) >= $CACHE_VERSION) ? 1 : 0;
}

sub load_cache {
    my $c = read_json(cache_file());
    $c = {} unless ref $c eq 'HASH';
    for my $k (qw(bridges index scene_info scene_by_no scene_names smart_info smart_by_no smart_names)) {
        $c->{$k} = {} unless ref $c->{$k} eq 'HASH';
    }
    return $c;
}

# The cache as last written, re-read only when the file changes. Long-running
# processes use this, so a new discovery reaches them without a restart.
my ($CACHED, $CACHED_MTIME);

sub cached {
    my $mtime = (stat(cache_file()))[9] // 0;
    if (!$CACHED || $mtime != ($CACHED_MTIME // -1)) {
        $CACHED       = load_cache();
        $CACHED_MTIME = $mtime;
    }
    return $CACHED;
}

# rid -> { b => bridge id, t => rtype, n => name }
sub load_index { return cached()->{index}; }

# scene rid -> { g => grouped_light rid of its room/zone, n => number, b => bridge id }
sub scene_info { return cached()->{scene_info}; }
sub smart_info { return cached()->{smart_info} || {}; }

# ============================================================
# SCENE NUMBERS
# ============================================================
# Loxone works with numbers, not with scene names. Every distinct scene name
# gets one number that means the same scene in every room and on every
# bridge:  grouped_light/<uuid>/scene=<n>  recalls scene n of that room, and
# hue/grouped_light/<uuid>/scene=<n>  reports which one is active (0 = none).
sub scene_key {
    my ($name) = @_;
    $name = '' unless defined $name;
    $name =~ s/^\s+|\s+$//g;
    $name =~ s/\s+/ /g;
    return lc $name;
}

# Assigns numbers to scene names that have none yet (numbers once given never
# change by themselves) and resolves them per room into the cache.
# Returns 1 when numbers were assigned, i.e. the config has to be saved.
sub apply_scene_numbers {
    my ($cfg, $cache) = @_;
    $cfg->{scene_numbers} = {} unless ref $cfg->{scene_numbers} eq 'HASH';
    my $nums = $cfg->{scene_numbers};
    my (%count, %display);
    for my $bc (values %{ $cache->{bridges} }) {
        for my $s (@{ $bc->{scenes} || [] }) {
            next unless $s->{rtype} eq 'scene';
            my $key = scene_key($s->{sname});
            next unless length $key;
            $count{$key}++;
            $display{$key} //= $s->{sname};
        }
    }
    # New names: the ones used in most rooms get the lowest free numbers
    my %used    = map { $_ => 1 } values %$nums;
    my $next    = 1;
    my $changed = 0;
    for my $key (sort { $count{$b} <=> $count{$a} || $a cmp $b } grep { !$nums->{$_} } keys %count) {
        $next++ while $used{$next};
        $nums->{$key} = $next;
        $used{$next}  = 1;
        $changed      = 1;
    }
    # Smart scenes get numbers of their own, by name ("Natural light 2"
    # counts as "Natural light"), in the same way
    $cfg->{smart_numbers} = {} unless ref $cfg->{smart_numbers} eq 'HASH';
    my $snums = $cfg->{smart_numbers};
    my (%scount, %sdisplay);
    for my $bc (values %{ $cache->{bridges} }) {
        for my $s (@{ $bc->{scenes} || [] }) {
            next unless $s->{rtype} eq 'smart_scene';
            my $key = smart_key($s->{sname});
            next unless length $key;
            $scount{$key}++;
            $sdisplay{$key} //= $s->{sname};
        }
    }
    my %sused = map { $_ => 1 } values %$snums;
    my $snext = 1;
    for my $key (sort { $scount{$b} <=> $scount{$a} || $a cmp $b } grep { !$snums->{$_} } keys %scount) {
        $snext++ while $sused{$snext};
        $snums->{$key} = $snext;
        $sused{$snext} = 1;
        $changed       = 1;
    }
    my (%info, %by_no, %sinfo, %sby_no);
    for my $bid (sort keys %{ $cache->{bridges} }) {
        my $bc = $cache->{bridges}{$bid};
        my %gl = map { $_->{owner} => $_->{rid} }
            grep { $_->{rtype} eq 'grouped_light' && length($_->{owner} // '') } @{ $bc->{groups} || [] };
        my %has;
        for my $s (sort { $a->{rid} cmp $b->{rid} } @{ $bc->{scenes} || [] }) {
            next unless $s->{rtype} eq 'scene';
            my $n = $nums->{ scene_key($s->{sname}) } or next;
            $s->{no} = $n + 0;
            my $gl = $gl{ $s->{gid} // '' } or next;
            $s->{gl} = $gl;
            $info{ $s->{rid} } = { g => $gl, n => $n + 0, b => $bid };
            $by_no{$gl}{ $n + 0 } //= $s->{rid};
            $has{$gl} = 1;
        }
        my %has_smart;
        for my $s (sort { $a->{rid} cmp $b->{rid} } @{ $bc->{scenes} || [] }) {
            next unless $s->{rtype} eq 'smart_scene';
            my $key = smart_key($s->{sname});
            my $n   = $snums->{$key} or next;
            $s->{no} = $n + 0;
            my $gl = $gl{ $s->{gid} // '' } or next;
            $s->{gl} = $gl;
            $sinfo{ $s->{rid} } = { g => $gl, n => $n + 0, b => $bid, name => $s->{sname}, key => $key };
            $sby_no{$gl}{ $n + 0 } //= $s->{rid};
            $has_smart{$gl} = 1;
        }
        for my $g (@{ $bc->{groups} || [] }) {
            next unless $g->{rtype} eq 'grouped_light';
            $g->{has_scenes} = $has{ $g->{rid} } ? 1 : 0;
            $g->{has_smart}  = $has_smart{ $g->{rid} } ? 1 : 0;
        }
    }
    $cache->{scene_info}  = \%info;
    $cache->{scene_by_no} = \%by_no;
    $cache->{scene_names} = \%display;
    $cache->{smart_info}  = \%sinfo;
    $cache->{smart_by_no} = \%sby_no;
    $cache->{smart_names} = \%sdisplay;
    return $changed;
}

# Number of the scene that is active in each room, from a cached bridge:
# grouped_light rid -> number (0 = none)
sub active_scene_numbers {
    my ($bc) = @_;
    my %cur = map { $_->{rid} => 0 } grep { $_->{has_scenes} } @{ $bc->{groups} || [] };
    for my $s (@{ $bc->{scenes} || [] }) {
        next unless $s->{gl} && $s->{no} && ($s->{state}{active} // 0) > 0;
        $cur{ $s->{gl} } = $s->{no};
    }
    return \%cur;
}

# Re-resolves the numbers in the existing cache (after the user edited them)
sub renumber_cache {
    my ($cfg) = @_;
    my $cache = load_cache();
    apply_scene_numbers($cfg, $cache);
    return write_json(cache_file(), $cache, 0644);
}

# Queries every bridge, rebuilds the device cache and optionally pushes the
# complete state to the Miniserver. Returns (cache, [errors]).
sub discover_all {
    my ($cfg, %opt) = @_;
    ensure_rundir();
    my $lock;
    if (open($lock, '>>', "$RUNDIR/discover.lock")) {
        flock($lock, LOCK_EX);
    }
    my $old   = load_cache();
    my %cache = (v => $CACHE_VERSION, generated => time, bridges => {}, index => {});
    my (@errors, %pending);
    my $udp = $opt{send_udp} ? udp_socket($opt{ms_ip}, $cfg->{ms_port}) : undef;

    for my $b (@{ $cfg->{bridges} }) {
        my $bid = $b->{id};
        my ($res, $err) = fetch_resources($b);
        unless ($res) {
            push @errors, "$b->{name} ($b->{ip}): $err";
            _log(err => "Discovery failed for $b->{name} ($b->{ip}): $err");
            # Keep what we knew, so a bridge that is briefly offline does not
            # wipe its devices from the UI and from the command index.
            if (ref $old->{bridges}{$bid} eq 'HASH') {
                $cache{bridges}{$bid} = { %{ $old->{bridges}{$bid} }, ok => 0, error => $err };
                for my $rid (keys %{ $old->{index} }) {
                    $cache{index}{$rid} = $old->{index}{$rid}
                        if ($old->{index}{$rid}{b} // '') eq $bid;
                }
            }
            else {
                $cache{bridges}{$bid} = {
                    name => $b->{name}, ip => $b->{ip}, ok => 0, error => $err,
                    devices => [], groups => [], scenes => [],
                };
            }
            next;
        }
        my $m = build_model($res);
        $cache{bridges}{$bid} = {
            name    => $b->{name},
            ip      => $b->{ip},
            ok      => 1,
            fetched => time,
            devices => $m->{devices},
            groups  => $m->{groups},
            scenes  => $m->{scenes},
        };
        for my $rid (keys %{ $m->{index} }) {
            $cache{index}{$rid} = { %{ $m->{index}{$rid} }, b => $bid };
        }
        _log(inf => sprintf('%s: %d device(s), %d group service(s), %d scene(s)',
            $b->{name}, scalar @{ $m->{devices} }, scalar @{ $m->{groups} },
            scalar @{ $m->{scenes} }));
        $pending{$bid} = [ full_state_lines($res, $cfg) ] if $udp;
    }
    save_config($cfg) if apply_scene_numbers($cfg, \%cache);
    for my $b (@{ $cfg->{bridges} }) {
        my $lines = $pending{ $b->{id} } or next;
        my $cur   = active_scene_numbers($cache{bridges}{ $b->{id} });
        for my $gl (sort keys %$cur) {
            push @$lines, "hue/grouped_light/$gl/scene=$cur->{$gl}"
                if is_exposed($cfg, 'grouped_light', $gl) && field_in($cfg, 'grouped_light', 'scene');
        }
        my $n = udp_send($udp, $lines);
        _log(inf => "$b->{name}: " . scalar(@$lines) . " value(s) in $n datagram(s) sent");
    }
    make_path($DATADIR) unless -d $DATADIR;
    write_json(cache_file(), \%cache, 0644);
    close $lock if $lock;
    return (\%cache, \@errors);
}

# ============================================================
# UDP
# ============================================================
sub udp_socket {
    my ($ip, $port) = @_;
    return undef unless defined $ip && length $ip && $port;
    return IO::Socket::INET->new(PeerAddr => $ip, PeerPort => $port, Proto => 'udp');
}

# Sends lines batched into datagrams of at most ~500 bytes; the Miniserver
# searches every command recognition in the whole datagram.
# Returns the number of datagrams.
sub udp_send {
    my ($sock, $lines, $no_monitor) = @_;
    return 0 unless ref $lines eq 'ARRAY' && @$lines;
    monitor(TX => $lines) unless $no_monitor;
    return 0 unless $sock;
    my ($buf, $n) = ('', 0);
    for my $l (map { bytes($_) } @$lines) {
        if (length($buf) && length($buf) + length($l) + 1 > 500) {
            $sock->send($buf);
            $n++;
            $buf = '';
        }
        $buf .= "$l\n";
    }
    if (length $buf) {
        $sock->send($buf);
        $n++;
    }
    return $n;
}

# ============================================================
# LIVE MONITOR (ring file in RAM, shown in the web UI)
# ============================================================
sub monitor {
    my ($dir, $lines) = @_;
    return unless ensure_rundir();
    $lines = [$lines] unless ref $lines eq 'ARRAY';
    my $f = monitor_file();
    if ((-s $f // 0) > 262144) {
        if (open(my $in, '<:raw', $f)) {
            seek($in, -65536, 2);
            local $/;
            my $tail = <$in>;
            close $in;
            $tail =~ s/^[^\n]*\n//;
            if (open(my $out, '>:raw', "$f.tmp$$")) {
                print $out $tail;
                close $out;
                rename("$f.tmp$$", $f);
            }
        }
    }
    open(my $fh, '>>:raw', $f) or return;
    my $now = time;
    print $fh join('', map { "$now\t$dir\t" . bytes($_) . "\n" } @$lines);
    close $fh;
    return;
}

sub monitor_tail {
    my ($max) = @_;
    $max ||= 60;
    my $f = monitor_file();
    return [] unless -f $f;
    open(my $fh, '<:raw', $f) or return [];
    my $size = -s $f;
    seek($fh, -32768, 2) if $size > 32768;
    my @rows = <$fh>;
    close $fh;
    shift @rows if $size > 32768;
    splice(@rows, 0, @rows - $max) if @rows > $max;
    my @out;
    for my $row (@rows) {
        chomp $row;
        my ($t, $dir, $text) = split /\t/, $row, 3;
        next unless defined $text;
        push @out, { t => $t + 0, dir => $dir, text => $text };
    }
    return \@out;
}

# ============================================================
# COMMANDS
# ============================================================
# "light/<uuid>/on=1&bri=60&tt=400"  ->  { rtype, rid, kv => { .. }, bridge }
sub parse_command {
    my ($line) = @_;
    return undef unless defined $line;
    $line =~ s/^\s+|\s+$//g;
    return undef unless length $line;
    $line =~ s{^(?:hue|set)/}{}i;
    # bridge/<bridge id|all>/scene_delete_except=1,2,3,101-108[&dry_run=1]
    if ($line =~ m{^bridge/([A-Za-z0-9_\-]+)/(\S.*)$}i) {
        my ($bid, $rest) = (lc $1, $2);
        my (%kv, $spec);
        for my $part (split /&/, $rest) {
            my ($k, $v) = split /=/, $part, 2;
            $k = lc($k // '');
            $k =~ s/^\s+|\s+$//g;
            next unless length $k;
            if ($k eq 'scene_delete_except') {
                $v //= '';
                $v =~ s/\s+//g;
                return undef unless $v =~ /^[0-9]+(?:-[0-9]+)?(?:,[0-9]+(?:-[0-9]+)?)*$/;
                $spec = $v;
            }
            elsif ($k eq 'dry_run') {
                $kv{dry_run} = (!defined $v || $v =~ /^(?:1|true|yes|on)$/i) ? 1 : 0;
            }
            else { return undef; }
        }
        return undef unless defined $spec;
        $kv{scene_delete_except} = $spec;
        $kv{dry_run} //= 0;
        return { rtype => 'bridge', rid => $bid, kv => \%kv, bridge => undef };
    }
    my ($rtype, $rid, $rest) = $line =~ m{^([a-z_]+)/($UUID_RE)/(\S.*)$};
    return undef unless defined $rest && $CMD_TYPES{$rtype};
    my (%kv, $bridge);
    # smart_scene=<name or number>: the only text value; a name may contain
    # spaces and %-escapes, it ends at the next "&"
    if ($rtype eq 'grouped_light' && $rest =~ s/(?:^|&)\s*smart_scene=([^&]*)//i) {
        my $v = $1;
        $v =~ s/%([0-9A-Fa-f]{2})/chr(hex $1)/ge;
        $v = _utf8_text($v);
        $v =~ s/^\s+|\s+$//g;
        if ($v =~ /^\d+(?:[.,]\d+)?$/) { $v =~ tr/,/./; $kv{smart_scene} = int($v + 0.5); }
        elsif (length $v)              { return undef if length($v) > 64; $kv{smart_scene_name} = $v; }
        else                           { $kv{smart_scene} = 0; }
        $rest =~ s/^&+//;
        $rest = '' unless $rest =~ /\S/;
    }
    for my $part (split /[&;\s]+/, $rest) {
        next unless length $part;
        my ($k, $v) = split /=/, $part, 2;
        $k = lc $k;
        return undef unless $k =~ /^[a-z_]+$/;
        if ($k eq 'bridge') {
            return undef unless defined $v && $v =~ /^[A-Za-z0-9_\-]+$/;
            $bridge = $v;
            next;
        }
        $v = 1 unless defined $v && length $v;
        $v =~ tr/,/./;
        return undef unless $v =~ /^-?\d+(?:\.\d+)?$/;
        $kv{$k} = $v + 0;
    }
    return undef unless %kv;
    return { rtype => $rtype, rid => lc $rid, kv => \%kv, bridge => $bridge };
}

# Keys that start something, as opposed to keys that set a level
my %TRIGGER = map { $_ => 1 } qw(scene scene_copy smart_scene smart_scene_name recall dynamic alert);
my %COLOUR  = (ct => 'ct', ctk => 'ctk', x => 'xy', y => 'xy');

# May a newer command for the same resource be put into the same request as
# the older one? Only if one request has the same effect as both in a row.
sub _mergeable {
    my ($old, $new) = @_;
    return 1 if join(' ', sort keys %$old) eq join(' ', sort keys %$new);
    my %colour;
    for my $kv ($old, $new) {
        for my $k (keys %$kv) {
            return 0 if $k !~ /^(?:on|bri|tt|ct|ctk|x|y)$/;      # scenes, rgb, dim, ...
            return 0 if ($k eq 'on' || $k eq 'bri') && $kv->{$k} <= 0;    # switches off
            $colour{ $COLOUR{$k} } = 1 if $COLOUR{$k};
        }
    }
    return keys %colour > 1 ? 0 : 1;
}

# Does the newer command set everything the older one set? Relative steps
# are never superseded, and neither is a trigger by the 0 of its pulse.
sub _superseded {
    my ($old, $new) = @_;
    for my $k (keys %$old) {
        return 0 if !exists $new->{$k} || $k eq 'dim';
        return 0 if $TRIGGER{$k} && $old->{$k} && !$new->{$k};
    }
    return 1;
}

# Adds a command to the queue of the daemon. A command that supersedes a
# waiting one for the same resource replaces it; the order in which the
# Miniserver sent the commands is kept, so the last one always wins.
sub queue_command {
    my ($queue, $c) = @_;
    my $kv  = $c->{kv};
    my $set = join(' ', sort keys %$kv);
    my @own = grep { $queue->[$_]{rtype} eq $c->{rtype} && $queue->[$_]{rid} eq $c->{rid} } 0 .. $#$queue;
    my @same = grep { join(' ', sort keys %{ $queue->[$_]{kv} }) eq $set } @own;

    # A trigger sent as a pulse (value, then 0 right after): the 0 must not
    # cancel the trigger that is still waiting
    if (@same) {
        my $m = $queue->[ $same[-1] ]{kv};
        if (grep { $TRIGGER{$_} && !$kv->{$_} && $m->{$_} } keys %$kv) {
            for my $k (keys %$kv) { $m->{$k} = $kv->{$k} unless $TRIGGER{$k} && !$kv->{$k}; }
            return;
        }
    }

    my %new = (%$c, kv => {%$kv});
    if (@own && _mergeable($queue->[ $own[-1] ]{kv}, $kv)) {
        my ($old) = splice(@$queue, $own[-1], 1);
        $new{kv} = { %{ $old->{kv} }, %$kv };
        $new{kv}{dim} += $old->{kv}{dim} if exists $kv->{dim} && exists $old->{kv}{dim};    # relative steps add up
        $new{bridge} //= $old->{bridge};
    }
    @$queue = grep {
        $_->{rtype} ne $c->{rtype} || $_->{rid} ne $c->{rid} || !_superseded($_->{kv}, $new{kv})
    } @$queue;
    push @$queue, \%new;
    return;
}

# Bytes from UDP or a URL are UTF-8; characters stay as they are
sub _utf8_text {
    my ($v) = @_;
    return $v if utf8::is_utf8($v) || $v !~ /[\x80-\xff]/;
    my $d = eval { Encode::decode('UTF-8', $v, Encode::FB_CROAK()) };
    return defined $d ? $d : $v;
}

sub _clamp {
    my ($v, $lo, $hi) = @_;
    return $v < $lo ? $lo : $v > $hi ? $hi : $v;
}

# Loxone lighting controller value -> Hue payload.
#   RGB:           R + G*1000 + B*1000000, each 0..100 %
#   Tunable white: 200000000 + brightness*10000 + kelvin
sub lox_color_payload {
    my ($v) = @_;
    $v = int($v + 0.5);
    my $off = { on => { on => JSON::false } };
    return $off if $v <= 0;
    if ($v >= 200000000) {
        my $rest = $v - 200000000;
        my $bri  = int($rest / 10000);
        my $k    = $rest % 10000;
        return $off if $bri <= 0;
        my %p = (on => { on => JSON::true }, dimming => { brightness => _clamp($bri, 1, 100) + 0 });
        $p{color_temperature} = { mirek => _clamp(int(1000000 / $k + 0.5), 153, 500) } if $k > 0;
        return \%p;
    }
    my @c = map { _clamp($_, 0, 100) } ($v % 1000, int($v / 1000) % 1000, int($v / 1000000) % 1000);
    my ($max) = sort { $b <=> $a } @c;
    return $off if $max <= 0;
    # sRGB (scaled to full brightness) -> linear -> CIE xy
    my ($lr, $lg, $lb) = map {
        my $n = $_ / $max;
        $n > 0.04045 ? (($n + 0.055) / 1.055) ** 2.4 : $n / 12.92;
    } @c;
    my $X = $lr * 0.4124564 + $lg * 0.3575761 + $lb * 0.1804375;
    my $Y = $lr * 0.2126729 + $lg * 0.7151522 + $lb * 0.0721750;
    my $Z = $lr * 0.0193339 + $lg * 0.1191920 + $lb * 0.9503041;
    my $sum = $X + $Y + $Z;
    return {
        on      => { on => JSON::true },
        dimming => { brightness => $max + 0 },
        color   => { xy => { x => _r4($X / $sum), y => _r4($Y / $sum) } },
    };
}

# Returns (\@payloads, undef) or (undef, error). An empty payload list means
# "valid command, nothing to do" (e.g. the OFF edge of a scene output).
sub build_payloads {
    my ($cmd) = @_;
    my %k = %{ $cmd->{kv} };
    my $t = $cmd->{rtype};

    if ($t eq 'light' || $t eq 'grouped_light') {
        my %p;
        %p = %{ lox_color_payload($k{rgb}) } if exists $k{rgb};
        if (exists $k{bri}) {
            if ($k{bri} <= 0) {
                $p{on} = { on => JSON::false };
            }
            else {
                # Loxone dimmer semantics: a level above 0 means "on"
                $p{on}      = { on => JSON::true };
                $p{dimming} = { brightness => _clamp($k{bri}, 1, 100) + 0 };
            }
        }
        $p{on} = { on => $k{on} ? JSON::true : JSON::false } if exists $k{on};
        $p{color_temperature} = { mirek => _clamp(int($k{ct} + 0.5), 153, 500) }
            if exists $k{ct} && $k{ct} > 0;
        $p{color_temperature} = { mirek => _clamp(int(1000000 / $k{ctk} + 0.5), 153, 500) }
            if exists $k{ctk} && $k{ctk} > 0;
        if (exists $k{x} && exists $k{y}) {
            $p{color} = { xy => { x => _clamp($k{x}, 0, 1) + 0, y => _clamp($k{y}, 0, 1) + 0 } };
        }
        if (exists $k{dim}) {
            my $d = $k{dim};
            $p{dimming_delta} = $d == 0
                ? { action => 'stop' }
                : { action => $d > 0 ? 'up' : 'down', brightness_delta => _clamp(abs($d), 0, 100) + 0 };
        }
        $p{alert}    = { action => 'breathe' } if $k{alert};
        $p{dynamics} = { duration => int($k{tt} < 0 ? 0 : $k{tt}) } if exists $k{tt};
        return (undef, 'no usable parameter (on, bri, dim, ct, ctk, x+y, rgb, alert, tt)')
            unless grep { $_ ne 'dynamics' } keys %p;
        return ([ \%p ], undef);
    }

    if ($t eq 'scene') {
        my $mode = exists $k{recall} ? $k{recall} : $k{dynamic} ? 2 : exists $k{on} ? $k{on} : undef;
        my @out;
        push @out, { speed => _clamp($k{speed}, 0, 1) + 0 } if exists $k{speed};
        if (defined $mode && $mode > 0) {
            my %recall = (action => $mode >= 2 ? 'dynamic_palette' : 'active');
            $recall{duration} = int($k{tt}) if exists $k{tt} && $k{tt} >= 0;
            $recall{dimming}  = { brightness => _clamp($k{bri}, 1, 100) + 0 }
                if exists $k{bri} && $k{bri} > 0;
            push @out, { recall => \%recall };
        }
        return (undef, 'no usable parameter (recall, dynamic, speed, bri, tt)')
            unless @out || defined $mode;
        return (\@out, undef);
    }

    if ($t eq 'smart_scene') {
        my $v = exists $k{on} ? $k{on} : exists $k{recall} ? $k{recall} : undef;
        return (undef, 'no usable parameter (on)') unless defined $v;
        return ([ { recall => { action => $v ? 'activate' : 'deactivate' } } ], undef);
    }

    if ($t eq 'entertainment_configuration') {
        return (undef, 'no usable parameter (on)') unless exists $k{on};
        return ([ { action => $k{on} ? 'start' : 'stop' } ], undef);
    }

    return (undef, "unsupported resource type $t");
}

# Smart scenes of the room or zone of a grouped_light: [ { rid, name, key, n } ]
sub smart_of_room {
    my ($gl) = @_;
    my $info = smart_info();
    return [ sort { $a->{n} <=> $b->{n} || $a->{rid} cmp $b->{rid} }
             map { { rid => $_, %{ $info->{$_} } } } grep { ($info->{$_}{g} // '') eq $gl } keys %$info ];
}

sub smart_command {
    my ($cfg, $cmd) = @_;
    my $gl   = $cmd->{rid};
    my $list = smart_of_room($gl);
    my %pass = (bridge => $cmd->{bridge});
    if (!exists $cmd->{kv}{smart_scene_name} && ($cmd->{kv}{smart_scene} // 0) <= 0) {
        return { ok => 1, msg => 'smart_scene 0 - this room or zone has no smart scene' } unless @$list;
        my @r = map { execute($cfg, { rtype => 'smart_scene', rid => $_->{rid}, kv => { on => 0 }, %pass }) } @$list;
        return { ok => (grep { $_->{ok} } @r) ? 1 : 0,
                 msg => 'smart_scene 0 - stopped ' . join(', ', map { "'$_->{name}'" } @$list) };
    }
    my $hit;
    if (exists $cmd->{kv}{smart_scene_name}) {
        my $want = $cmd->{kv}{smart_scene_name};
        my $key  = smart_key($want);
        ($hit) = grep { lc($_->{name}) eq lc($want) } @$list;   # exact name first ("Natural light 2")
        ($hit) = grep { $_->{key} eq $key } @$list unless $hit;
        return { ok => 0, msg => "this room or zone has no smart scene named '$want'"
                 . (@$list ? ' (it has: ' . join(', ', map { "'$_->{name}'" } @$list) . ')' : '') } unless $hit;
    }
    else {
        my $n = $cmd->{kv}{smart_scene};
        ($hit) = grep { $_->{n} == $n } @$list;
        return { ok => 0, msg => "this room or zone has no smart scene number $n" } unless $hit;
    }
    my $r = execute($cfg, { rtype => 'smart_scene', rid => $hit->{rid}, kv => { on => 1 }, %pass });
    return { ok => 0, msg => "smart scene '$hit->{name}': $r->{msg}" } unless $r->{ok};
    my $msg = "smart scene $hit->{n}: '$hit->{name}' activated";
    if (exists $cmd->{kv}{bri}) {
        my %kv = (bri => $cmd->{kv}{bri});
        $kv{tt} = $cmd->{kv}{tt} if exists $cmd->{kv}{tt};
        my $b = execute($cfg, { rtype => 'grouped_light', rid => $gl, kv => \%kv, %pass });
        $msg .= $b->{ok} ? ", brightness $cmd->{kv}{bri} %" : ", brightness not set: $b->{msg}";
    }
    return { ok => 1, msg => $msg };
}

# Executes a parsed command. Returns { ok, msg }.
sub execute {
    my ($cfg, $cmd) = @_;
    my $note = '';
    # bridge/<id|all>/scene_delete_except=<list>[&dry_run=1]: bulk delete
    return delete_command($cfg, $cmd) if $cmd->{rtype} eq 'bridge';
    # grouped_light/<uuid>/scene_copy=<n>: create scene number n in that room
    # or zone, copied from the source chosen for that scene
    if ($cmd->{rtype} eq 'grouped_light' && exists $cmd->{kv}{scene_copy}) {
        return copy_by_number($cfg, $cmd->{rid}, int($cmd->{kv}{scene_copy} + 0.5));
    }
    # grouped_light/<uuid>/smart_scene=<name|n>[&bri=]: activate a smart scene
    # of that room or zone (0 = stop the smart scenes of that room)
    if ($cmd->{rtype} eq 'grouped_light' && (exists $cmd->{kv}{smart_scene} || exists $cmd->{kv}{smart_scene_name})) {
        return smart_command($cfg, $cmd);
    }
    # grouped_light/<uuid>/scene=<n>: recall scene number n of that room or zone
    if ($cmd->{rtype} eq 'grouped_light' && exists $cmd->{kv}{scene}) {
        my $n = int($cmd->{kv}{scene} + 0.5);
        return { ok => 1, msg => 'scene 0 - nothing to do' } if $n <= 0;
        my $map  = cached()->{scene_by_no}{ $cmd->{rid} };
        my $srid = $map ? $map->{$n} : undef;
        return { ok => 0, msg => "this room or zone has no scene number $n" } unless $srid;
        my %kv = (recall => $cmd->{kv}{dynamic} ? 2 : 1);
        for my $k (qw(bri tt speed)) {
            $kv{$k} = $cmd->{kv}{$k} if exists $cmd->{kv}{$k};
        }
        $note = " - scene $n: " . (load_index()->{$srid}{n} // $srid);
        $cmd  = { rtype => 'scene', rid => $srid, kv => \%kv, bridge => $cmd->{bridge} };
    }
    my ($payloads, $err) = build_payloads($cmd);
    return { ok => 0, msg => $err } unless $payloads;
    return { ok => 1, msg => 'nothing to do' } unless @$payloads;

    # Which bridge owns the resource?
    my @candidates;
    if (defined $cmd->{bridge}) {
        my $b = find_bridge($cfg, $cmd->{bridge});
        return { ok => 0, msg => "unknown bridge '$cmd->{bridge}'" } unless $b;
        @candidates = ($b);
    }
    else {
        my $hit = load_index()->{ $cmd->{rid} };
        my $b   = $hit ? find_bridge($cfg, $hit->{b}) : undef;
        @candidates = $b ? ($b) : @{ $cfg->{bridges} };
    }
    return { ok => 0, msg => 'no bridge configured' } unless @candidates;

    my $path = "/clip/v2/resource/$cmd->{rtype}/$cmd->{rid}";
    my $last = 'failed';
    for my $b (@candidates) {
        my $all_ok = 1;
        for my $p (@$payloads) {
            my $r = api($b, 'PUT', $path, $p, 8);
            unless ($r->{ok}) {
                $all_ok = 0;
                $last   = "$b->{name}: " . ($r->{error} // $r->{status});
                last;
            }
        }
        return { ok => 1, msg => "OK ($b->{name})$note" } if $all_ok;
    }
    return { ok => 0, msg => $last };
}

# ============================================================
# SCENE COPY
# ============================================================
# Light ids of a room or zone. Rooms list devices, zones list lights (and
# possibly devices); both are resolved to the light services.
sub group_light_ids {
    my ($grp, $by_id) = @_;
    my (@ids, %seen);
    for my $c (@{ ref $grp->{children} eq 'ARRAY' ? $grp->{children} : [] }) {
        next unless ref $c eq 'HASH';
        my $rt = $c->{rtype} // '';
        if ($rt eq 'light') {
            push @ids, $c->{rid} unless $seen{ $c->{rid} }++;
        }
        elsif ($rt eq 'device') {
            my $d = $by_id->{ $c->{rid} // '' } or next;
            for my $sv (@{ ref $d->{services} eq 'ARRAY' ? $d->{services} : [] }) {
                next unless ref $sv eq 'HASH' && ($sv->{rtype} // '') eq 'light';
                push @ids, $sv->{rid} unless $seen{ $sv->{rid} }++;
            }
        }
    }
    return @ids;
}

# Every room and zone of every bridge: possible copy targets.
# [ { b, bname, owner, kind, label, gl, nlights } ]
sub scene_targets {
    my ($cfg, $cache) = @_;
    my @t;
    for my $b (@{ $cfg->{bridges} }) {
        my $bc = $cache->{bridges}{ $b->{id} };
        next unless ref $bc eq 'HASH';
        for my $g (@{ $bc->{groups} || [] }) {
            next unless $g->{rtype} eq 'grouped_light' && ($g->{kind} eq 'room' || $g->{kind} eq 'zone');
            next unless length($g->{owner} // '');
            push @t, { b => $b->{id}, bname => $b->{name}, owner => $g->{owner}, kind => $g->{kind},
                       label => $g->{label}, gl => $g->{rid}, nlights => $g->{nlights} // 0 };
        }
    }
    return \@t;
}

# Every scene of that name: [ { b, bname, rid, gid, gtype, group, nlights } ]
sub scene_instances {
    my ($cfg, $cache, $key) = @_;
    my @i;
    for my $b (@{ $cfg->{bridges} }) {
        my $bc = $cache->{bridges}{ $b->{id} };
        next unless ref $bc eq 'HASH';
        for my $sc (@{ $bc->{scenes} || [] }) {
            next unless $sc->{rtype} eq 'scene' && scene_key($sc->{sname}) eq $key;
            push @i, { b => $b->{id}, bname => $b->{name}, rid => $sc->{rid}, gid => $sc->{gid}, name => $sc->{sname},
                       gtype => $sc->{gtype}, group => $sc->{group}, nlights => $sc->{nlights} // 0 };
        }
    }
    return \@i;
}

# The source of a scene name: the one the user picked, else the instance
# whose room or zone has the most lights.
sub scene_source {
    my ($cfg, $cache, $key) = @_;
    my $inst = scene_instances($cfg, $cache, $key);
    return undef unless @$inst;
    my $want = $cfg->{scene_sources}{$key} // '';
    for my $i (@$inst) { return $i if $i->{rid} eq $want; }
    my ($best) = sort { $b->{nlights} <=> $a->{nlights} || lc($a->{group} // '') cmp lc($b->{group} // '')
                        || $a->{rid} cmp $b->{rid} } @$inst;
    return $best;
}

# ---- colour helpers -------------------------------------------------------
sub _clamp_mirek {
    my ($m, $light) = @_;
    my $sch = ref $light->{color_temperature} eq 'HASH' ? $light->{color_temperature}{mirek_schema} : undef;
    my ($lo, $hi) = ref $sch eq 'HASH' ? ($sch->{mirek_minimum} // 153, $sch->{mirek_maximum} // 500) : (153, 500);
    $m = int($m + 0.5);
    return $m < $lo ? $lo : $m > $hi ? $hi : $m;
}

# CIE xy -> mirek (McCamy's approximation)
sub xy_to_mirek {
    my ($x, $y) = @_;
    return 370 if abs(0.1858 - $y) < 1e-6;
    my $n   = ($x - 0.3320) / (0.1858 - $y);
    my $cct = 449 * $n**3 + 3525 * $n**2 + 6823.3 * $n + 5520.33;
    return 370 if $cct <= 0;
    my $m = 1000000 / $cct;
    return $m < 153 ? 153 : $m > 500 ? 500 : int($m + 0.5);
}

# mirek -> CIE xy on the Planckian locus (Kim et al. approximation)
sub mirek_to_xy {
    my ($m) = @_;
    $m = 153 if !$m || $m < 153;
    $m = 500 if $m > 500;
    my $t = 1000000 / $m;
    my $x = $t <= 4000
        ? -0.2661239e9 / $t**3 - 0.2343589e6 / $t**2 + 0.8776956e3 / $t + 0.179910
        : -3.0258469e9 / $t**3 + 2.1070379e6 / $t**2 + 0.2226347e3 / $t + 0.240390;
    my $y = $t <= 2222 ? -1.1063814 * $x**3 - 1.34811020 * $x**2 + 2.18555832 * $x - 0.20219683
          : $t <= 4000 ? -0.9549476 * $x**3 - 1.37418593 * $x**2 + 2.09137015 * $x - 0.16748867
          :               3.0817580 * $x**3 - 5.87338670 * $x**2 + 3.75112997 * $x - 0.37001483;
    return (_r4($x), _r4($y));
}

# The "looks" of a scene: what each of its lights shows, in source order.
# Falls back to the palette when the scene has no usable light actions.
sub scene_looks {
    my ($scene) = @_;
    my @looks;
    for my $a (@{ ref $scene->{actions} eq 'ARRAY' ? $scene->{actions} : [] }) {
        next unless ref $a eq 'HASH' && ref $a->{action} eq 'HASH';
        my $src = $a->{action};
        my %l;
        for my $k (qw(on dimming color color_temperature gradient)) {
            $l{$k} = $src->{$k} if ref $src->{$k} eq 'HASH';
        }
        next unless %l;
        delete $l{color_temperature}
            if ref $l{color_temperature} eq 'HASH' && !defined $l{color_temperature}{mirek};
        push @looks, \%l;
    }
    return \@looks if @looks;
    my $p = ref $scene->{palette} eq 'HASH' ? $scene->{palette} : {};
    for my $c (@{ ref $p->{color} eq 'ARRAY' ? $p->{color} : [] }) {
        next unless ref $c eq 'HASH' && ref $c->{color} eq 'HASH';
        push @looks, { on => { on => JSON::true }, color => $c->{color},
                       (ref $c->{dimming} eq 'HASH' ? (dimming => $c->{dimming}) : ()) };
    }
    for my $c (@{ ref $p->{color_temperature} eq 'ARRAY' ? $p->{color_temperature} : [] }) {
        next unless ref $c eq 'HASH' && ref $c->{color_temperature} eq 'HASH';
        push @looks, { on => { on => JSON::true }, color_temperature => { mirek => $c->{color_temperature}{mirek} },
                       (ref $c->{dimming} eq 'HASH' ? (dimming => $c->{dimming}) : ()) };
    }
    for my $d (@{ ref $p->{dimming} eq 'ARRAY' ? $p->{dimming} : [] }) {
        push @looks, { on => { on => JSON::true }, dimming => $d } if ref $d eq 'HASH';
    }
    return \@looks;
}

# One look, adapted to what a particular light can do
sub adapt_look {
    my ($look, $light) = @_;
    my $has_color = ref $light->{color} eq 'HASH';
    my $has_ct    = ref $light->{color_temperature} eq 'HASH';
    my $grad      = ref $light->{gradient} eq 'HASH' ? $light->{gradient} : undef;
    my %a = (on => ref $look->{on} eq 'HASH' ? { on => $look->{on}{on} ? JSON::true : JSON::false } : { on => JSON::true });
    if (ref $look->{dimming} eq 'HASH' && defined $look->{dimming}{brightness} && ref $light->{dimming} eq 'HASH') {
        $a{dimming} = { brightness => $look->{dimming}{brightness} + 0 };
    }
    my ($xy, $mirek);
    if (ref $look->{gradient} eq 'HASH' && ref $look->{gradient}{points} eq 'ARRAY' && @{ $look->{gradient}{points} }) {
        my @pts = grep { ref $_ eq 'HASH' && ref $_->{color} eq 'HASH' && ref $_->{color}{xy} eq 'HASH' }
            @{ $look->{gradient}{points} };
        if ($grad && @pts >= 2) {
            my $cap = $grad->{points_capable} || 5;
            splice(@pts, $cap) if @pts > $cap;
            $a{gradient} = { points => [ map { { color => { xy => { x => $_->{color}{xy}{x} + 0, y => $_->{color}{xy}{y} + 0 } } } } @pts ] };
            my $mode = $look->{gradient}{mode};
            $a{gradient}{mode} = $mode
                if defined $mode && ref $grad->{mode_values} eq 'ARRAY' && grep { $_ eq $mode } @{ $grad->{mode_values} };
            return \%a;
        }
        $xy = $pts[0]{color}{xy} if @pts;
    }
    $xy = $look->{color}{xy} if !$xy && ref $look->{color} eq 'HASH' && ref $look->{color}{xy} eq 'HASH';
    $mirek = $look->{color_temperature}{mirek} if ref $look->{color_temperature} eq 'HASH';
    if ($xy) {
        if    ($has_color) { $a{color} = { xy => { x => $xy->{x} + 0, y => $xy->{y} + 0 } }; }
        elsif ($has_ct)    { $a{color_temperature} = { mirek => _clamp_mirek(xy_to_mirek($xy->{x}, $xy->{y}), $light) }; }
    }
    elsif (defined $mirek) {
        if ($has_ct) { $a{color_temperature} = { mirek => _clamp_mirek($mirek, $light) }; }
        elsif ($has_color) {
            my ($x, $y) = mirek_to_xy($mirek);
            $a{color} = { xy => { x => $x, y => $y } };
        }
    }
    return \%a;
}

# The body of a new scene: the source's palette, speed and auto-dynamic, and
# its looks spread over the target's lights (round robin, lights by name).
sub copied_scene_body {
    my ($scene, $name, $grp, $lights) = @_;
    my $looks = scene_looks($scene);
    my @actions;
    my $i = 0;
    for my $l (@$lights) {
        my $look = @$looks ? $looks->[ $i++ % @$looks ] : { on => { on => JSON::true } };
        push @actions, { target => { rid => $l->{id}, rtype => 'light' }, action => adapt_look($look, $l) };
    }
    my %meta = (name => $name);
    $meta{image} = { rid => $scene->{metadata}{image}{rid}, rtype => 'public_image' }
        if ref $scene->{metadata} eq 'HASH' && ref $scene->{metadata}{image} eq 'HASH' && $scene->{metadata}{image}{rid};
    my %body = (
        type     => 'scene',
        metadata => \%meta,
        group    => { rid => $grp->{id}, rtype => $grp->{type} },
        actions  => \@actions,
    );
    if (ref $scene->{palette} eq 'HASH') {
        my %pal;
        for my $k (qw(color dimming color_temperature effects)) {
            $pal{$k} = $scene->{palette}{$k} if ref $scene->{palette}{$k} eq 'ARRAY';
        }
        $body{palette} = \%pal if grep { @{ $pal{$_} } } keys %pal;
    }
    $body{speed}        = $scene->{speed} + 0 if defined $scene->{speed};
    $body{auto_dynamic} = $scene->{auto_dynamic} ? JSON::true : JSON::false if defined $scene->{auto_dynamic};
    return \%body;
}

# Copies a scene into rooms / zones.
#   src     => { b, rid } (an entry of scene_instances)
#   targets => [ { b, owner } ]
# Returns [ { target, status => created|exists|failed|skipped, msg, rid } ].
# A scene with the same name that already exists in a target is never
# overwritten, only reported.
sub copy_scene {
    my ($cfg, $src, $targets, %opt) = @_;
    my $sb = find_bridge($cfg, $src->{b});
    return [ { target => '-', status => 'failed', msg => 'source bridge is not configured' } ] unless $sb;
    my $r = api($sb, 'GET', "/clip/v2/resource/scene/$src->{rid}", undef, 10);
    my $scene = ($r->{ok} && ref $r->{data} eq 'HASH' && ref $r->{data}{data} eq 'ARRAY') ? $r->{data}{data}[0] : undef;
    return [ { target => '-', status => 'failed', msg => 'source scene not readable: ' . ($r->{error} // 'not found') } ]
        unless ref $scene eq 'HASH';
    my $name = ref $scene->{metadata} eq 'HASH' ? ($scene->{metadata}{name} // '') : '';
    my $key  = scene_key($name);
    my %res_of;    # bridge id -> { by_id, by_type } (read fresh, once per bridge)
    my @out;
    my $created = 0;
    for my $t (@$targets) {
        my $br = find_bridge($cfg, $t->{b});
        unless ($br) { push @out, { target => $t->{owner}, status => 'failed', msg => 'bridge is not configured' }; next; }
        unless ($res_of{ $br->{id} }) {
            my ($res, $err) = fetch_resources($br);
            unless ($res) { push @out, { target => $t->{owner}, status => 'failed', msg => "$br->{name}: $err" }; next; }
            my (%by_id, %by_type);
            for my $x (@$res) {
                next unless ref $x eq 'HASH' && $x->{id};
                $by_id{ $x->{id} } = $x;
                push @{ $by_type{ $x->{type} // '' } }, $x;
            }
            $res_of{ $br->{id} } = { by_id => \%by_id, by_type => \%by_type };
        }
        my $R   = $res_of{ $br->{id} };
        my $grp = $R->{by_id}{ $t->{owner} };
        unless (ref $grp eq 'HASH' && ($grp->{type} eq 'room' || $grp->{type} eq 'zone')) {
            push @out, { target => $t->{owner}, status => 'failed', msg => 'room or zone not found on the bridge' };
            next;
        }
        my $gname = ref $grp->{metadata} eq 'HASH' ? ($grp->{metadata}{name} // $grp->{id}) : $grp->{id};
        my $label = (@{ $cfg->{bridges} } > 1 ? "$br->{name}: " : '') . $gname;
        if ($src->{b} eq $br->{id} && ($scene->{group}{rid} // '') eq $grp->{id}) {
            push @out, { target => $label, status => 'skipped', msg => 'this is the source' };
            next;
        }
        my ($dup) = grep { ref $_->{group} eq 'HASH' && ($_->{group}{rid} // '') eq $grp->{id}
                           && scene_key(ref $_->{metadata} eq 'HASH' ? $_->{metadata}{name} : '') eq $key }
            @{ $R->{by_type}{scene} || [] };
        if ($dup) {
            push @out, { target => $label, status => 'exists', rid => $dup->{id},
                         msg => "already has a scene named '$name' - left unchanged" };
            next;
        }
        my @lights = sort { lc($a->{metadata}{name} // '') cmp lc($b->{metadata}{name} // '') || $a->{id} cmp $b->{id} }
            grep { ref $_ eq 'HASH' && ($_->{type} // '') eq 'light' }
            map { $R->{by_id}{$_} } group_light_ids($grp, $R->{by_id});
        unless (@lights) { push @out, { target => $label, status => 'failed', msg => 'has no lights' }; next; }
        my $body = copied_scene_body($scene, $name, $grp, \@lights);
        my $c = api($br, 'POST', '/clip/v2/resource/scene', $body, 15);
        my $rid = ($c->{ok} && ref $c->{data} eq 'HASH' && ref $c->{data}{data} eq 'ARRAY') ? $c->{data}{data}[0]{rid} : undef;
        if ($rid) {
            $created++;
            push @{ $R->{by_type}{scene} }, { id => $rid, type => 'scene', group => { rid => $grp->{id} }, metadata => { name => $name } };
            push @out, { target => $label, status => 'created', rid => $rid,
                         msg => scalar(@lights) . ' light(s), '
                                . (@{ scene_looks($scene) } ? scalar(@{ scene_looks($scene) }) . ' look(s) spread over them' : 'switched on only (the source has no colours)') };
        }
        else {
            push @out, { target => $label, status => 'failed', msg => storage_error($c) // $c->{error} // 'bridge refused the scene' };
        }
    }
    my $from = (@{ $cfg->{bridges} } > 1 ? "$sb->{name}: " : '') . ($src->{group} // '?');
    for my $o (@out) {
        _log($o->{status} eq 'failed' ? 'err' : $o->{status} eq 'exists' ? 'warn' : 'inf',
             "Scene copy '$name' from $from to $o->{target}: $o->{status} - $o->{msg}");
    }
    # New scenes need numbers and a place in the cache before Loxone can use them
    discover_all($cfg) if $created && !$opt{no_discover};
    return \@out;
}

# Loxone command scene_copy=<n> on the grouped_light of a room or zone
sub copy_by_number {
    my ($cfg, $gl, $n) = @_;
    return { ok => 1, msg => 'scene_copy 0 - nothing to do' } if $n <= 0;
    # The daemon holds the config it started with; scene numbers and the
    # chosen copy sources may have been assigned or edited since.
    my $fresh = eval { load_config() };
    $cfg = $fresh if ref $fresh eq 'HASH' && ref $fresh->{bridges} eq 'ARRAY';
    my $cache = cached();
    my ($key) = grep { ($cfg->{scene_numbers}{$_} // 0) == $n } keys %{ $cfg->{scene_numbers} };
    return { ok => 0, msg => "there is no scene number $n" } unless defined $key;
    my $tgt;
    for my $t (@{ scene_targets($cfg, $cache) }) { $tgt = $t if $t->{gl} eq $gl; }
    return { ok => 0, msg => 'scene_copy works on the grouped light of a room or zone' } unless $tgt;
    my ($have) = grep { $_->{b} eq $tgt->{b} && ($_->{gid} // '') eq $tgt->{owner} } @{ scene_instances($cfg, $cache, $key) };
    return { ok => 1, msg => "scene $n ($key): $tgt->{label} already has a scene named '$have->{name}' - left unchanged" } if $have;
    my $src = scene_source($cfg, $cache, $key);
    return { ok => 0, msg => "scene number $n exists on no bridge - nothing to copy from" } unless $src;
    my $res = copy_scene($cfg, $src, [$tgt])->[0];
    my $what = "scene $n ($key) from " . ($src->{group} // '?') . " to $tgt->{label}";
    return { ok => 1, msg => "$what: created - $res->{msg}" } if $res->{status} eq 'created';
    return { ok => 1, msg => "$what: $res->{msg}" }           if $res->{status} =~ /^(exists|skipped)$/;
    return { ok => 0, msg => "$what failed: $res->{msg}" };
}

# ------------------------------------------------------------
# Smart scenes (e.g. "Natural light"): a smart scene is a week plan of
# timeslots, each pointing to a scene of its own room or zone. Copying one
# therefore copies the referenced scenes first (or reuses a scene of the
# same name already in the target) and then creates the smart scene with
# the same timeslots pointing to the target's scenes.
# ------------------------------------------------------------

# Name key for smart scenes; "Natural light 2" counts as "Natural light"
sub smart_key {
    my ($name) = @_;
    my $k = scene_key($name);
    $k =~ s/\s+\d+$//;
    return $k;
}

# Every smart scene: [ { b, bname, rid, gid, gtype, group, name, key, nlights } ]
sub smart_instances {
    my ($cfg, $cache) = @_;
    my @i;
    for my $b (@{ $cfg->{bridges} }) {
        my $bc = $cache->{bridges}{ $b->{id} };
        next unless ref $bc eq 'HASH';
        for my $sc (@{ $bc->{scenes} || [] }) {
            next unless $sc->{rtype} eq 'smart_scene';
            push @i, { b => $b->{id}, bname => $b->{name}, rid => $sc->{rid}, gid => $sc->{gid},
                       gtype => $sc->{gtype}, group => $sc->{group}, name => $sc->{sname},
                       key => smart_key($sc->{sname}), nlights => $sc->{nlights} // 0 };
        }
    }
    return \@i;
}

sub _scene_rids_of_smart {
    my ($ss) = @_;
    my (@r, %seen);
    for my $w (@{ ref $ss->{week_timeslots} eq 'ARRAY' ? $ss->{week_timeslots} : [] }) {
        for my $t (@{ ref $w->{timeslots} eq 'ARRAY' ? $w->{timeslots} : [] }) {
            my $rid = ref $t->{target} eq 'HASH' ? $t->{target}{rid} : undef;
            push @r, $rid if $rid && ($t->{target}{rtype} // 'scene') eq 'scene' && !$seen{$rid}++;
        }
    }
    return @r;
}

# Copies a smart scene into rooms / zones.
#   src     => { b, rid, group } (an entry of smart_instances)
#   targets => [ { b, owner } ]
# Returns [ { target, status => created|exists|failed, msg, rid } ].
sub copy_smart_scene {
    my ($cfg, $src, $targets, %opt) = @_;
    my $sb = find_bridge($cfg, $src->{b});
    return [ { target => '-', status => 'failed', msg => 'source bridge is not configured' } ] unless $sb;
    my $r = api($sb, 'GET', "/clip/v2/resource/smart_scene/$src->{rid}", undef, 10);
    my $ss = ($r->{ok} && ref $r->{data} eq 'HASH' && ref $r->{data}{data} eq 'ARRAY') ? $r->{data}{data}[0] : undef;
    return [ { target => '-', status => 'failed', msg => 'source smart scene not readable: ' . ($r->{error} // 'not found') } ]
        unless ref $ss eq 'HASH';
    my $name = ref $ss->{metadata} eq 'HASH' ? ($ss->{metadata}{name} // '') : '';
    my $key  = smart_key($name);
    my @srids = _scene_rids_of_smart($ss);
    return [ { target => '-', status => 'failed', msg => "'$name' has no timeslots with scenes" } ] unless @srids;
    my $multi = @{ $cfg->{bridges} } > 1;

    # 1. which targets still need it (one fresh read per bridge)
    my (%res_of, @todo, @out);
    my @slot;    # index in @out for every entry of @todo
    for my $t (@$targets) {
        my $br = find_bridge($cfg, $t->{b});
        unless ($br) { push @out, { target => $t->{owner}, status => 'failed', msg => 'bridge is not configured' }; next; }
        unless ($res_of{ $br->{id} }) {
            my ($res, $err) = fetch_resources($br);
            unless ($res) { push @out, { target => $t->{owner}, status => 'failed', msg => "$br->{name}: $err" }; next; }
            my (%by_id, %by_type);
            for my $x (@$res) {
                next unless ref $x eq 'HASH' && $x->{id};
                $by_id{ $x->{id} } = $x;
                push @{ $by_type{ $x->{type} // '' } }, $x;
            }
            $res_of{ $br->{id} } = { by_id => \%by_id, by_type => \%by_type };
        }
        my $R   = $res_of{ $br->{id} };
        my $grp = $R->{by_id}{ $t->{owner} };
        unless (ref $grp eq 'HASH' && ($grp->{type} eq 'room' || $grp->{type} eq 'zone')) {
            push @out, { target => $t->{owner}, status => 'failed', msg => 'room or zone not found on the bridge' };
            next;
        }
        my $gname = ref $grp->{metadata} eq 'HASH' ? ($grp->{metadata}{name} // $grp->{id}) : $grp->{id};
        my $label = ($multi ? "$br->{name}: " : '') . $gname;
        my ($dup) = grep { ref $_->{group} eq 'HASH' && ($_->{group}{rid} // '') eq $grp->{id}
                           && smart_key(ref $_->{metadata} eq 'HASH' ? $_->{metadata}{name} : '') eq $key }
            @{ $R->{by_type}{smart_scene} || [] };
        if ($dup) {
            push @out, { target => $label, status => 'exists', rid => $dup->{id},
                         msg => "already has '" . ($dup->{metadata}{name} // $name) . "' - left unchanged" };
            next;
        }
        push @out, { target => $label, status => 'pending', grp => $grp, br => $br };
        push @todo, { b => $br->{id}, owner => $grp->{id} };
        push @slot, $#out;
    }

    # 2. the scenes the timeslots point to, each copied once into all targets
    my %map;    # out index -> { source scene rid -> target scene rid }
    my %why;    # out index -> reason a scene is missing
    if (@todo) {
        for my $srid (@srids) {
            my $sr = api($sb, 'GET', "/clip/v2/resource/scene/$srid", undef, 10);
            my $sc = ($sr->{ok} && ref $sr->{data} eq 'HASH' && ref $sr->{data}{data} eq 'ARRAY') ? $sr->{data}{data}[0] : undef;
            unless (ref $sc eq 'HASH') { $why{$_} = "scene $srid of the source not readable" for @slot; next; }
            my $res = copy_scene($cfg, { b => $src->{b}, rid => $srid, group => $src->{group} }, \@todo, no_discover => 1);
            for my $i (0 .. $#todo) {
                my $o = $res->[$i] || {};
                if (($o->{status} // '') =~ /^(?:created|exists)$/ && $o->{rid}) { $map{ $slot[$i] }{$srid} = $o->{rid}; }
                else { $why{ $slot[$i] } //= "scene '" . ($sc->{metadata}{name} // $srid) . "': " . ($o->{msg} // 'not copied'); }
            }
        }
    }

    # 3. the smart scene itself
    my $created = 0;
    for my $i (@slot) {
        my $o = $out[$i];
        my ($grp, $br) = delete @$o{qw(grp br)};
        if ($why{$i}) { @$o{qw(status msg)} = ('failed', $why{$i}); next; }
        my @weeks;
        for my $w (@{ $ss->{week_timeslots} || [] }) {
            my @ts;
            for my $t (@{ ref $w->{timeslots} eq 'ARRAY' ? $w->{timeslots} : [] }) {
                my $rid = ref $t->{target} eq 'HASH' ? $t->{target}{rid} : undef;
                next unless $rid && $map{$i}{$rid};
                push @ts, { start_time => $t->{start_time}, target => { rid => $map{$i}{$rid}, rtype => 'scene' } };
            }
            next unless @ts;
            my %wk = (timeslots => \@ts);
            $wk{recurrence} = $w->{recurrence} if ref $w->{recurrence} eq 'ARRAY';
            push @weeks, \%wk;
        }
        my %meta = (name => $name);
        $meta{image} = { rid => $ss->{metadata}{image}{rid}, rtype => 'public_image' }
            if ref $ss->{metadata}{image} eq 'HASH' && $ss->{metadata}{image}{rid};
        my %body = (type => 'smart_scene', metadata => \%meta,
                    group => { rid => $grp->{id}, rtype => $grp->{type} }, week_timeslots => \@weeks);
        $body{transition_duration} = $ss->{transition_duration} + 0 if defined $ss->{transition_duration};
        my $c = api($br, 'POST', '/clip/v2/resource/smart_scene', \%body, 15);
        my $rid = ($c->{ok} && ref $c->{data} eq 'HASH' && ref $c->{data}{data} eq 'ARRAY') ? $c->{data}{data}[0]{rid} : undef;
        if ($rid) {
            $created++;
            @$o{qw(status rid msg)} = ('created', $rid, scalar(@srids) . ' scene(s) linked, '
                . scalar(map { @{ $_->{timeslots} } } @weeks) . ' timeslot(s)');
        }
        else { @$o{qw(status msg)} = ('failed', storage_error($c) // $c->{error} // 'bridge refused the smart scene'); }
    }
    my $from = ($multi ? "$sb->{name}: " : '') . ($src->{group} // '?');
    for my $o (@out) {
        _log($o->{status} eq 'failed' ? 'err' : $o->{status} eq 'exists' ? 'warn' : 'inf',
             "Smart scene copy '$name' from $from to $o->{target}: $o->{status} - $o->{msg}");
    }
    discover_all($cfg) if !$opt{no_discover};
    return \@out;
}

# ------------------------------------------------------------
# Bulk delete of scenes ("keep list"): every scene whose name is not on the
# keep list is a candidate. Scenes referenced by a smart scene, a switch
# (Tap Dial, dimmer) or an automation are never deleted, smart scenes
# themselves are never touched.
# ------------------------------------------------------------

# Readable text for HTTP 507 from the bridge (scene storage full)
sub storage_error {
    my ($r) = @_;
    return undef unless ref $r eq 'HASH' && ($r->{code} // 0) == 507;
    return 'bridge scene storage full - delete unused scenes (Scene numbers tab, "Delete scenes")';
}

# "1,2,3,101-108,Read" -> ({ scene key => 1 }, [ numbers without a scene ])
sub parse_keep_spec {
    my ($cfg, $spec) = @_;
    my %key_of;
    my $nums = ref $cfg->{scene_numbers} eq 'HASH' ? $cfg->{scene_numbers} : {};
    $key_of{ $nums->{$_} + 0 } = $_ for keys %$nums;
    my (%keep, @unknown);
    for my $tok (split /\s*[,;\n]\s*/, $spec // '') {
        $tok =~ s/^\s+|\s+$//g;
        next unless length $tok;
        if ($tok =~ /^(\d+)\s*-\s*(\d+)$/) {
            my ($lo, $hi) = $1 <= $2 ? ($1, $2) : ($2, $1);
            return (undef, [], "range $tok is too large") if $hi - $lo > 10000;
            for my $n ($lo .. $hi) { $keep{ $key_of{$n} } = 1 if $key_of{$n}; }
        }
        elsif ($tok =~ /^\d+$/) {
            if ($key_of{ $tok + 0 }) { $keep{ $key_of{ $tok + 0 } } = 1; }
            else                     { push @unknown, $tok; }
        }
        else {
            my $k = scene_key($tok);
            $keep{$k} = 1 if length $k;
        }
    }
    return (\%keep, \@unknown, undef);
}

# Scenes something on the bridge still points to: smart scenes (timeslots),
# switches and automations configured in the Hue app (behavior_instance,
# any {rid, rtype: scene} in their configuration) and v1 rules of older
# switches (body {scene: <v1 id>}). Returns { scene id => 'smart'|'button' }.
sub scene_refs {
    my ($b, $res) = @_;
    my %ref;
    for my $ss (grep { ref $_ eq 'HASH' && ($_->{type} // '') eq 'smart_scene' } @$res) {
        $ref{$_} //= 'smart' for _scene_rids_of_smart($ss);
    }
    my $walk;
    $walk = sub {
        my ($x) = @_;
        if (ref $x eq 'HASH') {
            $ref{ $x->{rid} } //= 'button' if ($x->{rtype} // '') eq 'scene' && $x->{rid};
            $walk->($_) for values %$x;
        }
        elsif (ref $x eq 'ARRAY') { $walk->($_) for @$x; }
    };
    $walk->($_->{configuration}) for grep { ref $_ eq 'HASH' && ($_->{type} // '') eq 'behavior_instance' } @$res;
    undef $walk;
    my %by_v1 = map { ($_->{id_v1} // '') => $_->{id} } grep { ref $_ eq 'HASH' && ($_->{type} // '') eq 'scene' } @$res;
    if (length($b->{app_key} // '')) {
        my $r = api($b, 'GET', "/api/$b->{app_key}/rules", undef, 10);
        if (ref $r->{data} eq 'HASH') {
            for my $ru (grep { ref $_ eq 'HASH' } values %{ $r->{data} }) {
                for my $a (@{ ref $ru->{actions} eq 'ARRAY' ? $ru->{actions} : [] }) {
                    my $v1 = ref $a->{body} eq 'HASH' ? $a->{body}{scene} : undef;
                    my $id = defined $v1 ? $by_v1{"/scenes/$v1"} : undef;
                    $ref{$id} //= 'button' if $id;
                }
            }
        }
    }
    return \%ref;
}

# Builds the delete plan from fresh bridge data.
#   keep   => keep list text
#   bridge => '' / 'all' / bridge id
#   groups => [ "bridge id|room or zone id", ... ] (empty = everywhere)
# Returns { items => [...], stats => {...}, errors => [...], unknown => [...] }
#      or { error => text }.
sub delete_plan {
    my ($cfg, %o) = @_;
    my ($keep, $unknown, $err) = parse_keep_spec($cfg, $o{keep});
    return { error => $err } if $err;
    return { error => 'the keep list is empty - refusing to delete every scene' } unless %$keep;
    my $want = lc($o{bridge} // '');
    $want = '' if $want eq 'all';
    my @bridges = grep { !length $want || lc($_->{id}) eq $want } @{ $cfg->{bridges} };
    return { error => "unknown bridge '$o{bridge}'" } unless @bridges;
    my %gsel = map { $_ => 1 } @{ $o{groups} || [] };
    my (@items, @errors);
    my %st = (scanned => 0, kept => 0, protected => 0, outside => 0, used_smart => 0, used_button => 0);
    for my $b (@bridges) {
        my ($res, $e) = fetch_resources($b);
        unless ($res) { push @errors, "$b->{name}: $e"; next; }
        my %by_id = map { $_->{id} => $_ } grep { ref $_ eq 'HASH' && $_->{id} } @$res;
        my %prot = %{ scene_refs($b, $res) };
        for my $s (grep { ref $_ eq 'HASH' && ($_->{type} // '') eq 'scene' } @$res) {
            $st{scanned}++;
            my $name = ref $s->{metadata} eq 'HASH' ? ($s->{metadata}{name} // '') : '';
            my $key  = scene_key($name);
            my $gid  = ref $s->{group} eq 'HASH' ? ($s->{group}{rid} // '') : '';
            if (%gsel && !$gsel{"$b->{id}|$gid"}) { $st{outside}++;   next; }
            if ($keep->{$key})                     { $st{kept}++;      next; }
            if ($prot{ $s->{id} })                 { $st{protected}++; $st{ 'used_' . $prot{ $s->{id} } }++; next; }
            my $g = $by_id{$gid};
            push @items, {
                b => $b->{id}, bname => $b->{name}, rid => $s->{id}, name => $name, key => $key,
                no => ($cfg->{scene_numbers}{$key} // 0) + 0, gid => $gid,
                group => (ref $g eq 'HASH' && ref $g->{metadata} eq 'HASH' ? $g->{metadata}{name} : undef) // $gid,
                gtype => ref $g eq 'HASH' ? ($g->{type} // '') : '',
            };
        }
    }
    @items = sort { $a->{bname} cmp $b->{bname} || ($a->{no} || 1e9) <=> ($b->{no} || 1e9)
                    || lc $a->{name} cmp lc $b->{name} || lc $a->{group} cmp lc $b->{group} } @items;
    return { items => \@items, stats => \%st, errors => \@errors, unknown => $unknown, keep => [ sort keys %$keep ] };
}

# Deletes the scenes of a plan, one request at a time with a pause in
# between (the bridge rate-limits). Returns { deleted, failed => [...] }.
sub delete_scenes {
    my ($cfg, $items, %opt) = @_;
    my $pause = $opt{pause} // 0.3;
    my %br = map { $_->{id} => $_ } @{ $cfg->{bridges} };
    my ($done, @failed) = (0);
    _log('inf', 'Scene delete: ' . scalar(@$items) . ' scene(s) to delete');
    for my $i (0 .. $#$items) {
        my $it = $items->[$i];
        my $b  = $br{ $it->{b} };
        my $what = "'$it->{name}'" . ($it->{no} ? " (#$it->{no})" : '') . " in $it->{group} on $it->{bname}";
        my $r = $b ? api($b, 'DELETE', "/clip/v2/resource/scene/$it->{rid}", undef, 10)
                   : { ok => 0, error => 'bridge is not configured' };
        if ($r->{ok} || ($r->{code} // 0) == 404) {
            $done++;
            _log('deb', "Scene delete: $what - deleted" . ($r->{ok} ? '' : ' (was already gone)'));
        }
        else {
            push @failed, { %$it, msg => $r->{error} // 'failed' };
            _log('err', "Scene delete: $what - failed: " . ($r->{error} // 'failed'));
        }
        Time::HiRes::sleep($pause) if $pause > 0 && $i < $#$items;
    }
    _log(@failed ? 'warn' : 'inf', "Scene delete finished: $done deleted, " . scalar(@failed) . ' failed');
    discover_all($cfg) unless $opt{no_discover};
    return { deleted => $done, failed => \@failed };
}

# Runs $code in a detached grandchild (so the daemon or a CGI request does
# not wait for it and no zombie is left behind).
sub _background {
    my ($code) = @_;
    my $pid = fork;
    return 0 unless defined $pid;
    if ($pid) { waitpid($pid, 0); return 1; }
    POSIX::setsid();
    my $pid2 = fork;
    POSIX::_exit(0) if !defined $pid2 || $pid2;
    open STDIN,  '<', '/dev/null';
    open STDOUT, '>', '/dev/null';
    open STDERR, '>', '/dev/null';
    eval { $code->(); 1 } or _log('err', "Background job failed: $@");
    POSIX::_exit(0);
}

# bridge/<id|all>/scene_delete_except=<list>[&dry_run=1]
sub delete_command {
    my ($cfg, $cmd) = @_;
    my $fresh = eval { load_config() };
    $cfg = $fresh if ref $fresh eq 'HASH' && ref $fresh->{bridges} eq 'ARRAY';
    my $spec = $cmd->{kv}{scene_delete_except};
    my $plan = delete_plan($cfg, keep => $spec, bridge => $cmd->{rid});
    return { ok => 0, msg => $plan->{error} } if $plan->{error};
    my $n    = scalar @{ $plan->{items} };
    my $st   = $plan->{stats};
    my $info = "keep $spec: $n to delete, $st->{kept} kept, $st->{used_smart} used by smart scenes, $st->{used_button} used by switches/automations"
             . (@{ $plan->{unknown} } ? ', unknown numbers ' . join(',', @{ $plan->{unknown} }) : '')
             . (@{ $plan->{errors} } ? ', errors: ' . join('; ', @{ $plan->{errors} }) : '');
    if ($cmd->{kv}{dry_run}) {
        _log('inf', "Scene delete (dry run) $info");
        _log('inf', "Scene delete (dry run): would delete '$_->{name}'" . ($_->{no} ? " (#$_->{no})" : '')
                    . " in $_->{group} on $_->{bname}") for @{ $plan->{items} };
        return { ok => 1, msg => "dry run - $info (list in the log)" };
    }
    return { ok => 0, msg => "not deleting - $info" } if @{ $plan->{errors} };
    return { ok => 1, msg => "nothing to delete - $info" } unless $n;
    _log('inf', "Scene delete requested by command: $info");
    my $items = $plan->{items};
    return { ok => 0, msg => 'could not start the delete job' } unless _background(sub { delete_scenes($cfg, $items) });
    return { ok => 1, msg => "deleting $n scene(s) in the background - $info" };
}

# ============================================================
# LOXONE TEMPLATES
# ============================================================
sub xml_escape {
    my ($s) = @_;
    $s = '' unless defined $s;
    $s =~ s/&/&amp;/g;
    $s =~ s/</&lt;/g;
    $s =~ s/>/&gt;/g;
    $s =~ s/"/&quot;/g;
    $s =~ s/[\x00-\x1f]/ /g;
    return $s;
}

# All exposed resources of the given cached bridges as one flat list
sub flat_resources {
    my (@bridges) = @_;
    my @all;
    for my $bc (@bridges) {
        for my $d (@{ $bc->{devices} || [] }) {
            push @all, @{ $d->{services} || [] };
        }
        push @all, @{ $bc->{groups} || [] }, @{ $bc->{scenes} || [] };
    }
    return @all;
}

# Does this input field / output command exist for this particular entry?
sub _in_applies {
    my ($s, $field) = @_;
    my $t = $s->{rtype};
    return 0 if $t eq 'light' && ($field eq 'x' || $field eq 'y') && !$s->{has_color};
    return 0 if $t eq 'light' && ($field eq 'ct' || $field eq 'ctk') && !$s->{has_ct};
    return 0 if $field eq 'scene' && !$s->{has_scenes};
    return 0 if $field eq 'smart_scene_no' && !$s->{has_smart};
    return 1;
}

sub _out_applies {
    my ($s, $key) = @_;
    my $t = $s->{rtype};
    return 0 if $t eq 'light' && $key eq 'ctk' && !$s->{has_ct};
    return 0 if $t eq 'light' && $key eq 'rgb' && !$s->{has_ct} && !$s->{has_color};
    return 0 if $key eq 'scene' && !$s->{has_scenes};
    return 0 if $key eq 'smart_scene' && !$s->{has_smart};
    return 0 if $key eq 'scene_copy' && ($s->{kind} // '') !~ /^(?:room|zone)$/;
    return 1;
}

# Virtual UDP Input template: every selected resource with its selected fields.
#   cfg => config, bridges => [ cached bridges ], port => UDP port,
#   title => text, sender => optional sender address filter
# One template holds all bridges: resource ids are unique across bridges and
# the Miniserver should listen on the port only once.
sub viu_xml {
    my (%o) = @_;
    my $cfg = $o{cfg} || {};
    my $xml = qq{<?xml version="1.0" encoding="utf-8"?>\n};
    $xml .= sprintf(qq{<VirtualInUdp Title="%s" Comment="hue2lox" Address="%s" Port="%d">\n},
        xml_escape($o{title} // 'Hue'), xml_escape($o{sender} // ''), $o{port});
    for my $s (flat_resources(@{ $o{bridges} || [] })) {
        my $t = $s->{rtype};
        next unless is_exposed($cfg, $t, $s->{rid});
        for my $in (@{ $INPUTS{$t} || [] }) {
            my ($field, $suffix, $kind) = @$in;
            next unless field_in($cfg, $t, $field) && _in_applies($s, $field);
            my $check = "hue/$t/$s->{rid}/$field" . ($kind eq 'a' ? '=\\v' : '');
            $xml .= sprintf(
                qq{\t<VirtualInUdpCmd Title="%s" Comment="" Address="" Check="%s" Signed="true" Analog="%s" SourceValLow="0" DestValLow="0" SourceValHigh="100" DestValHigh="100" DefVal="0" MinVal="-2147483647" MaxVal="2147483647"/>\n},
                xml_escape("$s->{label} $suffix"), xml_escape($check),
                $kind eq 'a' ? 'true' : 'false');
        }
    }
    $xml .= "</VirtualInUdp>\n";
    return $xml;
}

# Virtual Output template: every selected controllable resource with its
# selected commands.
#   transport => 'udp' (to the daemon, lb_ip + cmd_port) or 'http' (ctrl.cgi, lb_http)
sub vo_xml {
    my (%o) = @_;
    my $cfg  = $o{cfg} || {};
    my $http = ($o{transport} // 'udp') eq 'http';
    my $addr = $http ? $o{lb_http} : "/dev/udp/$o{lb_ip}/$o{cmd_port}";
    my $pre  = $http ? '/plugins/hue2lox/ctrl.cgi?c=' : '';
    my $xml  = qq{<?xml version="1.0" encoding="utf-8"?>\n};
    $xml .= sprintf(qq{<VirtualOut Title="%s" Comment="hue2lox" Address="%s" CmdInit="" CloseAfterSend="true" CmdSep="">\n},
        xml_escape($o{title} // 'Hue'), xml_escape($addr));
    for my $s (flat_resources(@{ $o{bridges} || [] })) {
        my $t = $s->{rtype};
        next unless $CMD_TYPES{$t} && is_exposed($cfg, $t, $s->{rid});
        my $base = "$t/$s->{rid}";
        for my $out (@{ $OUTPUTS{$t} || [] }) {
            my ($key, $suffix, $on, $off, $analog) = @$out;
            next unless field_out($cfg, $t, $key) && _out_applies($s, $key);
            $xml .= sprintf(
                qq{\t<VirtualOutCmd Title="%s" Comment="" CmdOnMethod="GET" CmdOn="%s" CmdOnHTTP="" CmdOnPost="" CmdOffMethod="GET" CmdOff="%s" CmdOffHTTP="" CmdOffPost="" Analog="%s" Repeat="0" RepeatRate="0"/>\n},
                xml_escape("$s->{label} $suffix"), xml_escape("$pre$base/$on"),
                xml_escape(length $off ? "$pre$base/$off" : ''), $analog ? 'true' : 'false');
        }
    }
    $xml .= "</VirtualOut>\n";
    return $xml;
}

# Number of entries the templates would contain: (inputs, outputs, resources)
sub selection_counts {
    my ($cfg, @bridges) = @_;
    my ($in, $out, $res) = (0, 0, 0);
    for my $s (flat_resources(@bridges)) {
        my $t = $s->{rtype};
        next unless is_exposed($cfg, $t, $s->{rid});
        $res++;
        $in  += grep { field_in($cfg, $t, $_->[0]) && _in_applies($s, $_->[0]) } @{ $INPUTS{$t} || [] };
        next unless $CMD_TYPES{$t};
        $out += grep { field_out($cfg, $t, $_->[0]) && _out_applies($s, $_->[0]) } @{ $OUTPUTS{$t} || [] };
    }
    return ($in, $out, $res);
}

sub can_command { return $CMD_TYPES{ $_[0] // '' } ? 1 : 0; }

1;
