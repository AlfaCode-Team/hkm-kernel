<?php

declare(strict_types=1);

namespace Examples\Support;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\Request;
use AlfacodeTeam\PhpServicePlatform\Kernel\Security\Contracts\SecurityLayerContract;
use AlfacodeTeam\PhpServicePlatform\Kernel\Security\SecurityVerdict;

/**
 * A security layer that lets every request through, for examples whose
 * subject is not security.
 *
 * The kernel refuses to boot with no security layer at all (see the
 * SecurityGateway example), so an example that is about routing still has to
 * name one. A real project lists real layers here: see the SecurityGateway,
 * JwtAuth, Csrf and Waf examples.
 */
final class OpenGate implements SecurityLayerContract
{
    public function check(Request $request): SecurityVerdict
    {
        return SecurityVerdict::allow($request);
    }
}
