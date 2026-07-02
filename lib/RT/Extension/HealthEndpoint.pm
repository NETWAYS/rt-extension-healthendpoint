package RT::Extension::HealthEndpoint;

use 5.10.1;
use strict;
use warnings;

our $VERSION = '0.1.0';

use JSON::MaybeXS ();

my @COMMON_HEADERS = ( 'Cache-Control' => 'no-cache, no-store' );

sub PSGIWrap {
    my ( $class, $app ) = @_;

    # Resolved once at server start, like RT::Extension::ReverseProxy's
    # _TrustedCIDRs. Site config changes require a restart anyway.
    my $ping_path   = RT->Config->Get('HealthEndpoint_PingPath')   // '/healthz/ping';
    my $status_path = RT->Config->Get('HealthEndpoint_StatusPath') // '/healthz/status';

    return sub {
        my $env  = shift;
        my $path = $env->{PATH_INFO} // '';

        # Exact match only. Matched paths NEVER call $app - that is the
        # whole point: no Mason means no RT::Interface::Web session tie.
        return $class->_PingResponse($env)   if $path eq $ping_path;
        return $class->_StatusResponse($env) if $path eq $status_path;

        return $app->($env);
    };
}

sub _MethodNotAllowed {
    my ( $class, $env ) = @_;
    my $method = $env->{REQUEST_METHOD} // '';
    return undef if $method eq 'GET' || $method eq 'HEAD';
    return [
        405,
        [ 'Content-Type' => 'text/plain; charset=utf-8', 'Allow' => 'GET, HEAD', @COMMON_HEADERS ],
        ["Method Not Allowed\n"],
    ];
}

sub _PingResponse {
    my ( $class, $env ) = @_;
    my $err = $class->_MethodNotAllowed($env);
    return $err if $err;

    # No I/O of any kind: reaching this line proves the worker is alive,
    # independent of database or Redis health.
    my $body = $env->{REQUEST_METHOD} eq 'HEAD' ? '' : "pong\n";
    return [ 200, [ 'Content-Type' => 'text/plain; charset=utf-8', @COMMON_HEADERS ], [$body] ];
}

sub _StatusResponse {
    my ( $class, $env ) = @_;
    my $err = $class->_MethodNotAllowed($env);
    return $err if $err;

    my %checks;
    $checks{database} = $class->_CheckDatabase ? 'ok' : 'fail';
    $checks{redis} = $class->_RedisEnabled
        ? ( $class->_CheckRedis ? 'ok' : 'fail' )
        : 'skipped';

    my $healthy = !grep { $_ eq 'fail' } values %checks;

    # Only this fixed token set ('ok'/'fail'/'skipped') ever reaches the
    # unauthenticated caller - exception text, hostnames and credentials
    # are logged server-side only (see the checks below).
    my $json = JSON::MaybeXS->new( canonical => 1 )
        ->encode( { status => ( $healthy ? 'ok' : 'fail' ), checks => \%checks } );

    my $body = $env->{REQUEST_METHOD} eq 'HEAD' ? '' : "$json\n";
    return [
        $healthy ? 200 : 503,
        [ 'Content-Type' => 'application/json; charset=utf-8', @COMMON_HEADERS ],
        [$body],
    ];
}

# RT::ConnectToDatabase() is RT's own idempotent connect-or-reconnect entry
# point - exactly what RT::Interface::Web::Handler's PSGI app calls per
# Mason request. dbh->ping is the explicit liveness round trip on top.
sub _CheckDatabase {
    my $class = shift;
    my $ok    = eval {
        RT::ConnectToDatabase();
        $RT::Handle && $RT::Handle->dbh && $RT::Handle->dbh->ping;
    };
    return 1 if $ok;
    RT->Logger->error( 'HealthEndpoint: database check failed: ' . ( $@ || 'ping returned false' ) );
    return 0;
}

# Tri-state gate: $HealthEndpoint_CheckRedis = 1 forces the check on, 0
# forces it off, undef (default) auto-detects from $WebSessionClass.
# Auto-detect is reliable because $WebSessionClass defaults to undef in RT
# core and is only ever set to a Redis class when the admin opts into Redis
# sessions.
sub _RedisEnabled {
    my $class  = shift;
    my $forced = RT->Config->Get('HealthEndpoint_CheckRedis');
    return $forced ? 1 : 0 if defined $forced;
    return ( RT->Config->Get('WebSessionClass') // '' ) =~ /redis/i ? 1 : 0;
}

# Read-only PING against the session Redis. Reuses the server already
# configured in %WebSessionProperties, so there is no duplicate endpoint
# config. Short client-side timeouts and no reconnect: a wedged Redis must
# fail fast rather than hang the probe (and the PSGI worker serving it).
sub _CheckRedis {
    my $class = shift;
    my $ok    = eval {
        require Redis;
        my %props = RT->Config->Get('WebSessionProperties');
        my $redis = Redis->new(
            ( $props{server} ? ( server => $props{server} ) : () ),
            cnx_timeout   => 2,
            read_timeout  => 2,
            write_timeout => 2,
            reconnect     => 0,
        );
        my $pong = $redis->ping;
        eval { $redis->quit };    # best-effort close; must not flip a successful ping to a failure
        $pong ? 1 : 0;
    };
    return 1 if $ok;
    RT->Logger->error( 'HealthEndpoint: redis check failed: ' . ( $@ || 'ping returned false' ) );
    return 0;
}

1;

__END__

=pod

=head1 NAME

RT::Extension::HealthEndpoint - Unauthenticated, session-free health-check endpoints for RT

=head1 DESCRIPTION

Provides two unauthenticated HTTP endpoints for external monitoring:

=over

=item * A fast liveness ping for load balancers - no I/O, proves the web
worker process is alive and responsive, independent of database or Redis
health.

=item * A slower, extended status check for monitoring systems like Icinga -
checks database connectivity and, if RT is configured to store web sessions
in Redis, Redis connectivity too.

=back

Both endpoints are guaranteed to never create a session record, in Redis or
any other session store.

=head1 RT VERSION

Works with RT 6.0.0 and later.

=head1 WHY NOT A /NoAuth/ MASON PAGE

The obvious way to add an unauthenticated page is a Mason component under
C<html/NoAuth/>, matched by C<$WebNoAuthRegex>. That does not work here.

C<RT::Interface::Web::HandleRequest> ties a web session (and sends a
C<Set-Cookie> header) for B<every> request that reaches Mason - including
C</NoAuth/> pages - before it even checks whether the page is a NoAuth page.
Without an already-valid session cookie (the normal case for every load
balancer or Icinga probe), this instantiates a brand new session, which is
written to the configured session store - a Redis C<SET> if C<$WebSessionClass>
points at a Redis backend - the moment the session is tied, regardless of
whether the page handler ever touches C<%session>. A load balancer or Icinga
probing every few seconds would flood the session store with a fresh key per
hit.

A Mason C<autohandler> C<Init> callback fires before session tying, but not
before RT's mandatory database-connect-or-503 gate - so even the ping
endpoint would depend on database health, defeating its purpose as a plain
liveness probe.

The only way to guarantee zero session interaction, for both endpoints, is to
intercept the request before Mason ever sees it - at the PSGI layer, via the
per-plugin C<PSGIWrap> hook (the same documented, version-stable mechanism
L<RT::Extension::ReverseProxy> uses). This extension's C<PSGIWrap> answers
matched paths directly with a PSGI response, without ever calling the wrapped
Mason/REST2/static application.

=head1 INSTALLATION

=over

=item C<perl -I. Makefile.PL>

The C<-I.> is required: modern Perl does not keep C<.> in C<@INC>, and
C<use inc::Module::Install> must find the bundled F<inc/> directory.

=item C<make>

=item C<make install>

May need root permissions.

=item Edit your F</opt/rt/etc/RT_SiteConfig.pm>

    Plugin('RT::Extension::HealthEndpoint');

=item Clear your Mason cache and restart the webserver

    rm -rf /opt/rt/var/mason_data/obj

=back

=head1 CONFIGURATION

All configuration is optional; sensible defaults apply. Changes require a
webserver restart to take effect (paths and the Redis-check mode are
resolved once when the PSGI app is built).

=head2 C<$HealthEndpoint_PingPath>

The exact C<PATH_INFO> for the liveness endpoint. Default: C</healthz/ping>.

=head2 C<$HealthEndpoint_StatusPath>

The exact C<PATH_INFO> for the extended status endpoint. Default:
C</healthz/status>.

=head2 C<$HealthEndpoint_CheckRedis>

Tri-state: C<undef> (default) auto-detects whether RT stores web sessions in
Redis by inspecting C<$WebSessionClass> and, if so, checks that Redis using
the connection details already configured in C<%WebSessionProperties>. Set to
C<0> to never check Redis, or C<1> to always check it (e.g. if Redis is used
for something other than sessions but you still want it monitored).

Only the C<server> key of C<%WebSessionProperties> is used to connect. If
your Redis requires a password or is reached via a unix socket, set that up
in C<%WebSessionProperties> as usual for RT's own session storage, but be
aware the health check will not pass it through and will report C<fail> for
an otherwise-healthy, auth-protected Redis.

=head1 RESPONSE FORMAT

B<Ping:> C<GET>/C<HEAD /healthz/ping> always returns C<200> with a plain-text
body of C<pong> (empty body for C<HEAD>). No request ever fails this
endpoint; it does not perform any I/O.

B<Status:> C<GET>/C<HEAD /healthz/status> returns JSON:

    {"checks":{"database":"ok","redis":"ok"},"status":"ok"}

C<status> is C<ok> only if every executed check is C<ok>; a C<skipped> check
(Redis not configured) never degrades the overall status. The HTTP status
code mirrors this: C<200> when C<status> is C<ok>, C<503> otherwise - the
standard signal for HTTP-based monitoring plugins (e.g. Icinga's
C<check_http>).

Only the fixed tokens C<ok>/C<fail>/C<skipped> ever appear in the response
body. Exception text, hostnames and credentials are never returned to the
caller; failure details are logged server-side via C<RT-E<gt>Logger-E<gt>error>
with a C<HealthEndpoint:> prefix.

Any HTTP method other than C<GET>/C<HEAD> on either path returns C<405> with
an C<Allow: GET, HEAD> header (never passed through to Mason, since that
would create the very session this extension exists to avoid).

=head1 SECURITY

Both endpoints are unauthenticated by design - that is their purpose. The
response body is deliberately minimal (fixed ok/fail/skipped tokens only),
comparable in information exposure to RT's own unauthenticated login page.
No IP allowlisting is provided; add one at the reverse proxy or firewall
layer if the endpoints should not be publicly reachable.

=head1 DEPENDENCIES

=over

=item L<JSON::MaybeXS>

=item L<Redis> (only loaded when the Redis check is active)

=back

=head1 AUTHOR

NETWAYS GmbH E<lt>support@netways.deE<gt>

=head1 LICENSE AND COPYRIGHT

This software is Copyright (c) 2026 by NETWAYS GmbH

This is free software, licensed under:

  The GNU General Public License, Version 2, June 1991

=cut
