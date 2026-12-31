<?php

declare(strict_types=1);

namespace Examples\NamedUrls;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use AlfacodeTeam\PhpServicePlatform\Kernel\Routing\UrlGenerator;

/**
 * Builds links by route NAME, never by literal path. If a project later moves
 * `/invites/{id}/accept`, the name follows the route and these links keep
 * working; a hard-coded string would 404 with nothing failing at build time.
 */
final class InviteController
{
    /** Injected by the kernel: APP_URL is its base, APP_KEY its signing secret. */
    public function __construct(private readonly UrlGenerator $urls) {}

    /** A member page that links to itself, relative and absolute. */
    public function member(Request $request, string $id): Response
    {
        return Response::json([
            'self'     => $this->urls->route('members.show', ['id' => $id]),
            'absolute' => $this->urls->route('members.show', ['id' => $id], absolute: true),
        ]);
    }

    /**
     * Mints the link that would go in an invitation email. The HMAC signature
     * covers the path and the query (including `expires`), so the recipient can
     * read the link but cannot change the id or extend the deadline.
     */
    public function link(Request $request, string $id): Response
    {
        return Response::json([
            'url' => $this->urls->signedRoute('invites.accept', ['id' => $id], expiresIn: 3600),
        ]);
    }

    /** Accepts only a link this application signed, and only before it expires. */
    public function accept(Request $request, string $id): Response
    {
        // Path + query only: the host is not signed, so a proxy rewriting it
        // must not break verification.
        if (!$this->urls->hasValidSignature($request->getRequestUri())) {
            return Response::forbidden('Invalid or expired invitation link.');
        }

        return Response::json(['accepted' => (int) $id]);
    }
}
