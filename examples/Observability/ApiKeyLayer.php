<?php

declare(strict_types=1);

namespace Examples\Observability;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\Request;
use AlfacodeTeam\PhpServicePlatform\Kernel\Security\Contracts\SecurityLayerContract;
use AlfacodeTeam\PhpServicePlatform\Kernel\Security\SecurityVerdict;

/** A minimal gateway layer: no X-Api-Key header, no entry. */
final class ApiKeyLayer implements SecurityLayerContract
{
    public function check(Request $request): SecurityVerdict
    {
        return $request->header('X-Api-Key') === 'let-me-in'
            ? SecurityVerdict::allow($request)
            : SecurityVerdict::deny(401, 'missing or wrong API key');
    }
}
