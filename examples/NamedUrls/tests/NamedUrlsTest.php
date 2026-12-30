<?php

declare(strict_types=1);

namespace Examples\NamedUrls\Tests;

use AlfacodeTeam\PhpServicePlatform\Kernel\Routing\UrlGenerator;
use Examples\NamedUrls\Provider;
use Examples\Support\ExampleTestCase;

/**
 * Named routes and signed URLs, end to end: a controller mints a link, another
 * route verifies it.
 */
final class NamedUrlsTest extends ExampleTestCase
{
    private const SECRET = 'example-signing-key-0123456789ab';

    protected function setUp(): void
    {
        parent::setUp();

        $this->setEnv('APP_URL', 'https://shop.example.test');
        $this->setEnv('APP_KEY', self::SECRET);
        $this->boot(modules: [Provider::class]);
    }

    /** A generator over the names this boot compiled, for direct use. */
    private function urls(): UrlGenerator
    {
        return new UrlGenerator($this->manifest('route-manifest.php'), 'https://shop.example.test', self::SECRET);
    }

    // ── Names ────────────────────────────────────────────────────────────────

    public function test_a_controller_builds_relative_and_absolute_urls_by_name(): void
    {
        $this->get('/members/7')->assertOk()->assertExactJson([
            'self'     => '/members/7',
            'absolute' => 'https://shop.example.test/members/7',
        ]);
    }

    /** Parameters with no placeholder become the query string. */
    public function test_extra_parameters_become_the_query_string(): void
    {
        self::assertSame('/members/7?tab=orders', $this->urls()->route('members.show', ['id' => 7, 'tab' => 'orders']));
    }

    /** `{id:num}` is checked here too: a URL the router could never match is refused. */
    public function test_a_value_of_the_wrong_type_is_refused_when_building(): void
    {
        $this->expectException(\InvalidArgumentException::class);

        $this->urls()->route('members.show', ['id' => 'abc']);
    }

    public function test_an_unknown_name_is_refused(): void
    {
        $this->expectException(\InvalidArgumentException::class);
        $this->expectExceptionMessageMatches('/Unknown route name \[members\.list\]/');

        $this->urls()->route('members.list');
    }

    // ── Signed links over HTTP ───────────────────────────────────────────────

    public function test_a_signed_link_minted_by_one_route_is_accepted_by_another(): void
    {
        $url = $this->get('/invites/7/link')->assertOk()->json()['url'];

        self::assertStringStartsWith('/invites/7/accept?expires=', $url);
        self::assertStringContainsString('&signature=', $url);

        $this->get($url)->assertOk()->assertExactJson(['accepted' => 7]);
    }

    public function test_an_unsigned_link_is_refused(): void
    {
        $this->get('/invites/7/accept')->assertForbidden();
    }

    /** Pointing a valid signature at another id breaks it. */
    public function test_a_tampered_link_is_refused(): void
    {
        $url = $this->get('/invites/7/link')->json()['url'];

        $this->get(str_replace('/invites/7/', '/invites/8/', $url))->assertForbidden();
    }

    /** `expires` is inside the signature, so pushing the deadline out breaks it. */
    public function test_an_extended_deadline_is_refused(): void
    {
        $url = $this->get('/invites/7/link')->json()['url'];

        $extended = (string) preg_replace_callback(
            '/expires=(\d+)/',
            static fn(array $m): string => 'expires=' . ((int) $m[1] + 86400),
            $url,
        );

        $this->get($extended)->assertForbidden();
    }

    // ── Expiry and keys, without waiting ─────────────────────────────────────

    /**
     * A negative lifetime gives a link that expired a minute ago: the deadline
     * case is checked without sleeping.
     */
    public function test_an_expired_link_is_refused(): void
    {
        $url = $this->urls()->signedRoute('invites.accept', ['id' => 7], expiresIn: -60);

        self::assertFalse($this->urls()->hasValidSignature($url));
        $this->get($url)->assertForbidden();
    }

    /** A link signed with another key (another app, a leaked old key) is refused. */
    public function test_a_link_signed_with_another_key_is_refused(): void
    {
        $foreign = new UrlGenerator($this->manifest('route-manifest.php'), '', 'some-other-key-0123456789abcdef');
        $url     = $foreign->signedRoute('invites.accept', ['id' => 7]);

        self::assertFalse($this->urls()->hasValidSignature($url));
        $this->get($url)->assertForbidden();
    }

    /** An absolute signed link carries the host, but only path + query are signed. */
    public function test_an_absolute_signed_link_verifies_by_its_path(): void
    {
        $url = $this->urls()->signedRoute('invites.accept', ['id' => 7], absolute: true);

        self::assertStringStartsWith('https://shop.example.test/invites/7/accept?signature=', $url);

        $path = (string) substr($url, strlen('https://shop.example.test'));
        self::assertTrue($this->urls()->hasValidSignature($path));
    }
}
