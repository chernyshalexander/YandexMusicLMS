package JSON::XS::VersionOneAndTwo;

=encoding utf8

=head1 NAME

JSON::XS::VersionOneAndTwo - the sniffer's file shim for the LMS-only JSON module

=head1 DESCRIPTION

The pure Ynison modules call C<JSON::XS::VersionOneAndTwo::encode_json> /
C<decode_json> by their fully qualified names; inside LMS the module exists,
outside it does not. This file shim backs the same two functions with core
JSON::PP (the same substitution the test harness installs in %INC).
Loaded via C<use lib ynison_sniffing/lib> before the Ynison modules.

=cut

use strict;
use warnings;

require JSON::PP;

sub encode_json { return JSON::PP::encode_json($_[0]) }
sub decode_json { return JSON::PP::decode_json($_[0]) }

1;
