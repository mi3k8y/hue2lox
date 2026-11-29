#!/usr/bin/perl
# hue2lox - HTTP control endpoint (public, no login - reachable from the LAN)
#
# Same commands as the UDP command port of the daemon, for Virtual Outputs
# that use HTTP and for testing from a browser. Each call starts a new Perl
# process, so UDP is the faster transport for dimming.
#
#   /plugins/hue2lox/ctrl.cgi?c=light/<uuid>/on=1
#   /plugins/hue2lox/ctrl.cgi?c=light/<uuid>/bri=60&tt=400
#   /plugins/hue2lox/ctrl.cgi?c=scene/<uuid>/recall=1
#   /plugins/hue2lox/ctrl.cgi?type=light&id=<uuid>&on=1        (long form)
#
# Answers "OK ..." or "ERROR: ..." as text/plain.

use strict;
use warnings;
use LoxBerry::System;

require "$lbpbindir/Hue2Lox.pm";
Hue2Lox::init(datadir => $lbpdatadir);

sub unescape {
    my ($s) = @_;
    $s =~ tr/+/ /;
    $s =~ s/%([0-9a-fA-F]{2})/chr(hex($1))/ge;
    return $s;
}

sub reply {
    my ($status, $text) = @_;
    print "Status: $status\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\n\r\n";
    print Hue2Lox::bytes($text), "\n";
    exit 0;
}

my $qs = $ENV{QUERY_STRING} // '';
my $line;
if ($qs =~ /(?:^|&)c=(.*)$/s) {
    # everything after c= is the command, including its own "&key=value" parts
    $line = unescape($1);
}
else {
    my (%q, @rest);
    for my $pair (split /&/, $qs) {
        my ($k, $v) = map { unescape($_ // '') } split(/=/, $pair, 2);
        next unless defined $k && length $k;
        if ($k eq 'type' || $k eq 'id') { $q{$k} = $v; }
        else                            { push @rest, "$k=" . ($v // ''); }
    }
    $line = join('/', $q{type} // 'light', $q{id} // '', join('&', @rest));
}

my $cmd = Hue2Lox::parse_command($line);
reply('400 Bad Request',
    'ERROR: not a valid command. Expected <type>/<uuid>/<key>=<value>[&<key>=<value>...]')
    unless $cmd;

my $cfg = Hue2Lox::load_config();
my $r   = Hue2Lox::execute($cfg, $cmd);
(my $shown = $line) =~ s/[^\x20-\x7e]/?/g;
Hue2Lox::monitor(RX => "http: $shown  -> $r->{msg}");
reply($r->{ok} ? '200 OK' : '502 Bad Gateway', ($r->{ok} ? '' : 'ERROR: ') . $r->{msg});
