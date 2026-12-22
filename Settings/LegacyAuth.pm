package Plugins::yandex::Settings::LegacyAuth;

=encoding utf8

=head1 NAME

Plugins::yandex::Settings::LegacyAuth - Legacy browser-based authorization page

=head1 DESCRIPTION

Second settings page (plugins/yandex/settings/legacyauth.html) hosting the legacy
Capture Token (bookmarklet) and Drag-and-Drop login methods. Keeping them off
the main settings page leaves that page without the javascript:-bookmarklet
code pattern, which antivirus heuristics (e.g. Kaspersky HEUR:Trojan.Script.Generic)
tend to flag; QR code and Device Code login stay on the main page.

Token callbacks (save_token) are handled by the shared
Plugins::yandex::Settings::_handle_save_token(), which the main settings page
uses as well, so requests from either page behave identically.

=cut

use strict;
use base qw(Slim::Web::Settings);

use Plugins::yandex::Settings;

use Scalar::Util qw(blessed);
use Slim::Utils::Log;
use Slim::Web::HTTP::CSRF;
use Slim::Web::Pages;

my $log = logger('plugin.yandex');

sub name {
    return 'PLUGIN_YANDEX_AUTH_LEGACY';
}

sub page {
    return 'plugins/yandex/settings/legacyauth.html';
}

sub new {
    my $class = shift;

    # Register the page handler only: no entry in the server settings list.
    # The page is reached via the link on the main settings page (basic.html);
    # the base class would also add it to the settings chooser via
    # Slim::Web::Pages->addPageLinks('setup', ...), which we skip here.
    if ($class->can('page') && $class->can('handler') && $class->page) {
        Slim::Web::Pages->addPageFunction($class->page, $class);
    }
}

sub prefs {
    # No own prefs - the page is a pure authorization helper.
    return ();
}

sub handler {
	my ($class, $client, $params, $callback, @args) = @_;

	if ($params->{save_token} && $params->{token}) {
		my $body = Plugins::yandex::Settings::_handle_save_token($class, $client, $params, $callback, @args);
		return $body if $body;
	}

	# Mint the anti-CSRF token for the legacy flows ourselves: the core only
	# fills pageAntiCSRFToken when the server-wide csrfProtectionLevel is on,
	# which it is not by default (see Slim::Web::HTTP params processing).
	my $response = $args[1];
	if (blessed($response) && $response->can('request') && $response->request) {
		$params->{yandex_auth_csrf} = Slim::Web::HTTP::CSRF->makePageToken($response->request);
	}

	return $class->SUPER::handler($client, $params);
}

1;
