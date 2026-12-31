<?php

declare(strict_types=1);

namespace Examples\Csrf;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use AlfacodeTeam\PhpServicePlatform\Kernel\Security\Layers\CsrfTokenLayer;

final class FormController
{
    /**
     * Delivery is the project's job: hand the page a token (JSON here; a meta
     * tag or hidden field in a server-rendered form).
     *
     * make() signs with the same APP_KEY the layer verifies with. Nothing is
     * stored server-side: the token proves itself.
     */
    public function token(Request $request): Response
    {
        return Response::json(['token' => CsrfTokenLayer::make((string) env('APP_KEY'))]);
    }

    /** Reached only with a valid token: the gateway checked it before routing. */
    public function comment(Request $request): Response
    {
        return Response::json(['saved' => (string) $request->input('body', '')], 201);
    }

    /** Exempt from CSRF: a webhook is machine-to-machine and has its own signature. */
    public function webhook(Request $request): Response
    {
        return Response::json(['received' => true]);
    }
}
