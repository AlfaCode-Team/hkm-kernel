<?php

declare(strict_types=1);

namespace Examples\Csrf\Tests;

use AlfacodeTeam\Ground\Fakes\FrozenClock;
use AlfacodeTeam\PhpServicePlatform\Kernel\Http\Request;
use AlfacodeTeam\PhpServicePlatform\Kernel\Security\Layers\CsrfTokenLayer;
use Examples\Csrf\Provider;
use Examples\Support\ExampleTestCase;
use Tests\Feature\Support\TestResponse;

final class CsrfTest extends ExampleTestCase
{
    /** The usual setup: secret from APP_KEY (the bench sets one), webhooks exempt. */
    private function bootDefault(): void
    {
        $this->boot(modules: [Provider::class], security: [
            new CsrfTokenLayer(exemptPaths: ['/forms/webhooks']),
        ]);
    }

    private function deniedWith(string $message, TestResponse $response): void
    {
        $response->assertForbidden()->assertErrorCode('security.denied');
        self::assertSame($message, $response->json()['error']['message']);
    }

    public function test_a_safe_method_needs_no_token(): void
    {
        $this->bootDefault();

        $this->get('/forms/token')->assertOk();
    }

    public function test_a_post_without_a_token_is_403(): void
    {
        $this->bootDefault();

        $this->deniedWith('CSRF token missing.', $this->post('/forms/comments', ['body' => 'hi']));
    }

    public function test_a_token_from_the_page_passes_in_the_header(): void
    {
        $this->bootDefault();
        $token = $this->get('/forms/token')->json()['token'];

        $this->post('/forms/comments', ['body' => 'hi'], ['HTTP_X_CSRF_TOKEN' => $token])
            ->assertCreated()
            ->assertExactJson(['saved' => 'hi']);
    }

    /** A plain HTML form cannot set headers, so the hidden field works too. */
    public function test_a_token_passes_in_the_form_field(): void
    {
        $this->bootDefault();
        $token = $this->get('/forms/token')->json()['token'];

        $this->post('/forms/comments', ['body' => 'hi', '_csrf_token' => $token])->assertCreated();
    }

    public function test_a_forged_token_is_403(): void
    {
        $this->bootDefault();
        // Right shape, signed with a key the attacker guessed.
        $forged = CsrfTokenLayer::make('attacker-guess');

        $this->deniedWith('CSRF token invalid or expired.',
            $this->post('/forms/comments', ['body' => 'hi'], ['HTTP_X_CSRF_TOKEN' => $forged]));
    }

    public function test_an_exempt_path_needs_no_token(): void
    {
        $this->bootDefault();

        $this->post('/forms/webhooks/stripe', ['id' => 'evt_1'])->assertOk();
    }

    /** An injected clock turns "wait 12 hours" into one call — no sleeping. */
    public function test_a_token_expires_after_its_lifetime(): void
    {
        $clock = new FrozenClock('2026-01-01 09:00:00');
        $layer = new CsrfTokenLayer(lifetime: 3600, clock: $clock);
        $this->boot(modules: [Provider::class], security: [$layer]);

        $token   = $layer->issue(Request::create('/forms/comments'));
        $headers = ['HTTP_X_CSRF_TOKEN' => $token];

        $clock->travel('+30 minutes');
        $this->post('/forms/comments', ['body' => 'still fresh'], $headers)->assertCreated();

        $clock->travel('+2 hours');
        $this->deniedWith('CSRF token invalid or expired.', $this->post('/forms/comments', ['body' => 'stale'], $headers));
    }

    /** With bindCookie, a token is pinned to one session: a stolen token is useless elsewhere. */
    public function test_a_token_bound_to_a_session_fails_for_another_session(): void
    {
        $layer = new CsrfTokenLayer(bindCookie: 'session');
        $this->boot(modules: [Provider::class], security: [$layer]);

        $token = $layer->issue(Request::create('/', server: ['HTTP_COOKIE' => 'session=alice-session']));

        $this->post('/forms/comments', ['body' => 'hi'], [
            'HTTP_X_CSRF_TOKEN' => $token,
            'HTTP_COOKIE'       => 'session=alice-session',
        ])->assertCreated();

        $this->deniedWith('CSRF token invalid or expired.', $this->post('/forms/comments', ['body' => 'hi'], [
            'HTTP_X_CSRF_TOKEN' => $token,
            'HTTP_COOKIE'       => 'session=mallory-session',
        ]));
    }
}
