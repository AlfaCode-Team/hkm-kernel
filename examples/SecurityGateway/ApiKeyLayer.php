<?php

declare(strict_types=1);

namespace Examples\SecurityGateway;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\Request;
use AlfacodeTeam\PhpServicePlatform\Kernel\Security\Contracts\SecurityLayerContract;
use AlfacodeTeam\PhpServicePlatform\Kernel\Security\Identity;
use AlfacodeTeam\PhpServicePlatform\Kernel\Security\SecurityVerdict;

/**
 * Authenticates a request by its X-Api-Key header.
 *
 * A layer runs in the SecurityGateway, BEFORE the router has loaded any module,
 * so a request without a valid key costs one header read and nothing else.
 *
 * A layer must never throw: it answers with a SecurityVerdict, always.
 */
final class ApiKeyLayer implements SecurityLayerContract
{
    /** @param array<string, Identity> $keys api key => who that key is */
    public function __construct(private readonly array $keys) {}

    public function check(Request $request): SecurityVerdict
    {
        $presented = $request->header('X-Api-Key');

        if ($presented === null || $presented === '') {
            return SecurityVerdict::deny(401, 'API key missing.');
        }

        // hash_equals, not an array lookup: comparing secrets must not leak,
        // through timing, how much of a guess was right.
        foreach ($this->keys as $key => $identity) {
            if (hash_equals((string) $key, $presented)) {
                // The gateway attaches this identity to the request: later
                // layers, the module container and the controller all see it.
                return SecurityVerdict::allowWithIdentity($identity);
            }
        }

        return SecurityVerdict::deny(401, 'API key invalid.');
    }
}
