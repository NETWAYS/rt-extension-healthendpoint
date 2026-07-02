use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/lib";
use TestHelper;

ok( $RT::Extension::HealthEndpoint::VERSION, 'module loaded with VERSION set' );
can_ok( 'RT::Extension::HealthEndpoint',
    qw(PSGIWrap _CheckDatabase _RedisEnabled _CheckRedis) );

done_testing;
