<?php

declare(strict_types=1);

namespace Examples\RoutePolicy\Mail;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};

/** The plugin's controller. The project never edits it. */
final class MailController
{
    public function status(Request $request): Response
    {
        return Response::json(['mail' => 'ok']);
    }

    public function send(Request $request): Response
    {
        return Response::json(['queued' => true], 202);
    }

    /** Demo pages a plugin ships for its own showcase, not for production. */
    public function demo(Request $request): Response
    {
        return Response::json(['demo' => $request->path()]);
    }
}
