#!/usr/bin/perl
# hue2lox - discovery
# Reads every resource from every configured bridge, rebuilds the device
# cache (devices_cache.json) used by the web UI, the XML export and the
# command routing, and pushes the complete current state to the Miniserver.
#
# Usage: hue_grabber.pl [--no-udp]

use strict;
use warnings;
use LoxBerry::System;
use LoxBerry::Log;

require "$lbpbindir/Hue2Lox.pm";

my $NO_UDP = grep { $_ eq '--no-udp' } @ARGV;

my $log = LoxBerry::Log->new(name => 'discovery', addtime => 1);
LOGSTART("hue2lox discovery");

Hue2Lox::init(
    datadir => $lbpdatadir,
    logger  => sub {
        my ($lvl, $msg) = @_;
        $msg = Hue2Lox::bytes($msg);
        $lvl eq 'err' ? LOGERR($msg) : $lvl eq 'warn' ? LOGWARN($msg) : LOGINF($msg);
    },
);

my $cfg = Hue2Lox::load_config();
unless (@{ $cfg->{bridges} }) {
    LOGWARN("No bridges configured.");
    LOGEND;
    exit 0;
}

my $ms_ip = Hue2Lox::effective_ms_ip($cfg);
my ($cache, $errors) = Hue2Lox::discover_all(
    $cfg,
    send_udp => (!$NO_UDP && length $ms_ip) ? 1 : 0,
    ms_ip    => $ms_ip,
);

if (@$errors) { LOGERR(scalar(@$errors) . " bridge(s) could not be read."); }
else          { LOGOK("Device cache updated."); }
LOGEND;
exit(@$errors ? 1 : 0);
