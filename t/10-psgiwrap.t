use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/lib";
use TestHelper;
use JSON::MaybeXS ();

# Build a minimal-but-complete PSGI env.
sub env {
    my %override = @_;
    return {
        REQUEST_METHOD    => 'GET',
        SCRIPT_NAME       => '',
        PATH_INFO         => '/',
        REQUEST_URI       => '/',
        SERVER_NAME       => 'localhost',
        SERVER_PORT       => 8080,
        SERVER_PROTOCOL   => 'HTTP/1.1',
        HTTP_HOST         => 'localhost:8080',
        REMOTE_ADDR       => '127.0.0.1',
        'psgi.version'    => [ 1, 1 ],
        'psgi.url_scheme' => 'http',
        'psgi.input'      => undef,
        'psgi.errors'     => \*STDERR,
        %override,
    };
}

# Wrap a call-counting inner app, run one request, return (response, was_inner_called).
sub run_request {
    my %override = @_;
    my $inner_called = 0;
    my $inner = sub {
        $inner_called++;
        return [ 200, [ 'Content-Type' => 'text/plain' ], ['inner'] ];
    };
    my $wrapped = RT::Extension::HealthEndpoint->PSGIWrap($inner);
    my $res = $wrapped->( env(%override) );
    return ( $res, $inner_called );
}

subtest 'ping: 200, plaintext, inner app never called' => sub {
    my ( $res, $called ) = run_request( PATH_INFO => '/healthz/ping' );
    is( $res->[0], 200 );
    is( $res->[2][0], "pong\n" );
    is( $called, 0, 'matched path never reaches the wrapped app' );
    my %h = @{ $res->[1] };
    like( $h{'Cache-Control'}, qr/no-store/ );
};

subtest 'ping via HEAD: 200 with empty body' => sub {
    my ($res) = run_request( PATH_INFO => '/healthz/ping', REQUEST_METHOD => 'HEAD' );
    is( $res->[0], 200 );
    is( $res->[2][0], '' );
};

subtest 'wrong method on matched path: 405 + Allow, not passed through' => sub {
    my ( $res, $called ) = run_request( PATH_INFO => '/healthz/ping', REQUEST_METHOD => 'POST' );
    is( $res->[0], 405 );
    my %h = @{ $res->[1] };
    is( $h{Allow}, 'GET, HEAD' );
    is( $called, 0 );
};

subtest 'unmatched path passes through untouched' => sub {
    my ( $res, $called ) = run_request( PATH_INFO => '/NoAuth/Login.html' );
    is( $called, 1 );
    is( $res->[2][0], 'inner' );

    # Near-miss paths also pass through: exact match only.
    ( $res, $called ) = run_request( PATH_INFO => '/healthz/ping/' );
    is( $called, 1, 'trailing slash is not a match' );
};

subtest 'status: all ok -> 200 {status:ok}' => sub {
    local *RT::Extension::HealthEndpoint::_CheckDatabase = sub { 1 };
    local *RT::Extension::HealthEndpoint::_RedisEnabled  = sub { 1 };
    local *RT::Extension::HealthEndpoint::_CheckRedis    = sub { 1 };

    my ( $res, $called ) = run_request( PATH_INFO => '/healthz/status' );
    is( $res->[0], 200 );
    is( $called, 0 );
    my $p = JSON::MaybeXS::decode_json( $res->[2][0] );
    is( $p->{status}, 'ok' );
    is_deeply( $p->{checks}, { database => 'ok', redis => 'ok' } );
};

subtest 'status: redis fail -> 503 {status:fail}, db still ok' => sub {
    local *RT::Extension::HealthEndpoint::_CheckDatabase = sub { 1 };
    local *RT::Extension::HealthEndpoint::_RedisEnabled  = sub { 1 };
    local *RT::Extension::HealthEndpoint::_CheckRedis    = sub { 0 };

    my ($res) = run_request( PATH_INFO => '/healthz/status' );
    is( $res->[0], 503 );
    my $p = JSON::MaybeXS::decode_json( $res->[2][0] );
    is_deeply( $p->{checks}, { database => 'ok', redis => 'fail' } );
    unlike( $res->[2][0], qr/redis:6379|password|dsn/i, 'no internals leaked' );
};

subtest 'status: db fail -> 503' => sub {
    local *RT::Extension::HealthEndpoint::_CheckDatabase = sub { 0 };
    local *RT::Extension::HealthEndpoint::_RedisEnabled  = sub { 1 };
    local *RT::Extension::HealthEndpoint::_CheckRedis    = sub { 1 };

    my ($res) = run_request( PATH_INFO => '/healthz/status' );
    is( $res->[0], 503 );
    my $p = JSON::MaybeXS::decode_json( $res->[2][0] );
    is_deeply( $p->{checks}, { database => 'fail', redis => 'ok' } );
};

subtest 'status: redis disabled -> skipped, does not degrade' => sub {
    local *RT::Extension::HealthEndpoint::_CheckDatabase = sub { 1 };
    local *RT::Extension::HealthEndpoint::_RedisEnabled  = sub { 0 };
    my $redis_ran = 0;
    local *RT::Extension::HealthEndpoint::_CheckRedis = sub { $redis_ran++; 0 };

    my ($res) = run_request( PATH_INFO => '/healthz/status' );
    is( $res->[0], 200 );
    is( $redis_ran, 0, '_CheckRedis never invoked when gated off' );
    is( JSON::MaybeXS::decode_json( $res->[2][0] )->{checks}{redis}, 'skipped' );
};

subtest '_RedisEnabled gate logic (real, unstubbed)' => sub {
    TestHelper::config_unset('HealthEndpoint_CheckRedis');

    TestHelper::config_set( WebSessionClass => 'RT::Session::RedisTTL' );
    ok( RT::Extension::HealthEndpoint->_RedisEnabled, 'auto-detect on' );

    TestHelper::config_set( WebSessionClass => undef );
    ok( !RT::Extension::HealthEndpoint->_RedisEnabled, 'auto-detect off' );

    TestHelper::config_set( HealthEndpoint_CheckRedis => 1 );
    ok( RT::Extension::HealthEndpoint->_RedisEnabled, 'forced on overrides' );

    TestHelper::config_set( HealthEndpoint_CheckRedis => 0, WebSessionClass => 'RT::Session::RedisTTL' );
    ok( !RT::Extension::HealthEndpoint->_RedisEnabled, 'forced off overrides' );

    TestHelper::config_unset( 'HealthEndpoint_CheckRedis', 'WebSessionClass' );
};

# The subtests above stub out _CheckDatabase/_CheckRedis entirely, so the
# real bodies (RT::ConnectToDatabase, dbh->ping, Redis->new/ping/quit) are
# otherwise never exercised. These run the genuine implementations against
# the devkit's real db/redis services (reachable here — `make test` execs
# inside the running rt container) and against a deliberately unreachable
# target, so a typo in a config key or constructor arg would fail the suite.
subtest '_CheckDatabase (real, unstubbed): succeeds against the devkit database' => sub {
    ok( RT::Extension::HealthEndpoint->_CheckDatabase,
        'database check passes against the real, reachable devkit DB' );
};

subtest '_CheckDatabase (real, unstubbed): fails cleanly against an unreachable host' => sub {
    my $orig_host = RT->Config->Get('DatabaseHost');
    TestHelper::config_set( DatabaseHost => 'this-host-does-not-exist.invalid' );

    my $ok = eval { RT::Extension::HealthEndpoint->_CheckDatabase };
    is( $@, '', 'no exception escapes _CheckDatabase' );
    ok( !$ok, 'reports failure rather than dying' );

    TestHelper::config_set( DatabaseHost => $orig_host );
    ok( RT::Extension::HealthEndpoint->_CheckDatabase, 'reconnects cleanly once the host is restored' );
};

subtest '_CheckRedis (real, unstubbed): succeeds against the devkit Redis' => sub {
    ok( RT::Extension::HealthEndpoint->_CheckRedis,
        'redis check passes against the real, reachable devkit Redis' );
};

subtest '_CheckRedis (real, unstubbed): fails cleanly against an unreachable server' => sub {
    # %WebSessionProperties is a HASH-type config option: RT::Config->Set
    # wants a flat key/value list here (it builds {@_} internally), not a
    # hashref — that's why this bypasses the config_set() helper, which only
    # forwards a single scalar value per key.
    my %orig_props = RT->Config->Get('WebSessionProperties');
    RT->Config->Set( WebSessionProperties => ( %orig_props, server => '127.0.0.1:1' ) );

    my $ok = eval { RT::Extension::HealthEndpoint->_CheckRedis };
    is( $@, '', 'no exception escapes _CheckRedis' );
    ok( !$ok, 'reports failure rather than dying' );

    RT->Config->Set( WebSessionProperties => %orig_props );
    ok( RT::Extension::HealthEndpoint->_CheckRedis, 'reconnects cleanly once the server is restored' );
};

subtest 'custom paths from config' => sub {
    TestHelper::config_set( HealthEndpoint_PingPath => '/lb-ok' );
    my ( $res, $called ) = run_request( PATH_INFO => '/lb-ok' );
    is( $res->[0], 200 );
    is( $called, 0 );

    ( $res, $called ) = run_request( PATH_INFO => '/healthz/ping' );
    is( $called, 1, 'default path no longer matched once overridden' );

    TestHelper::config_unset('HealthEndpoint_PingPath');
};

done_testing;
