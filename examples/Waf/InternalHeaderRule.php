<?php

declare(strict_types=1);

namespace Examples\Waf;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\Request;
use AlfacodeTeam\PhpServicePlatform\Kernel\Security\Waf\Contracts\WafRuleContract;
use AlfacodeTeam\PhpServicePlatform\Kernel\Security\Waf\WafMatch;

/**
 * A project-specific WAF rule: the X-Internal-Debug header switches on verbose
 * behaviour in an internal tool, so a request from the internet carrying it is
 * someone probing.
 *
 * Rules are shared by every request a worker serves: stateless, and they must
 * not throw (WafLayer fails OPEN on an exception, so a throwing rule blocks nothing).
 */
final class InternalHeaderRule implements WafRuleContract
{
    public function id(): string
    {
        return 'internal-header';
    }

    public function inspect(Request $request): ?WafMatch
    {
        $value = $request->header('X-Internal-Debug');

        // WafMatch::of clips the attacker-controlled sample before it is logged.
        return $value === null ? null : WafMatch::of($this->id(), 'x-internal-debug', 'header:x-internal-debug', $value);
    }
}
