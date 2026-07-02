use inc::Module::Install;

RTx     'RT-Extension-HealthEndpoint';
license 'gpl_2';
repository 'https://github.com/NETWAYS/rt-extension-healthendpoint';
readme_from 'lib/RT/Extension/HealthEndpoint.pm';

requires_rt '6.0.0';

requires 'JSON::MaybeXS';
requires 'Redis';

WriteAll;
