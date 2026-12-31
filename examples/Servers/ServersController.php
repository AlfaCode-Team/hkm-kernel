<?php

declare(strict_types=1);

namespace Examples\Servers;

use AlfacodeTeam\PhpServicePlatform\Kernel\Boot\ManifestReader;
use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\CachePort;

final class ServersController
{
    public function __construct(private readonly CachePort $cache) {}

    /**
     * GET /servers — the declared servers, from the compiled manifest. No
     * server class is loaded to list them, which is why `servers[]` lives in
     * module.json rather than in code.
     */
    public function index(Request $request): Response
    {
        $servers = [];
        foreach (ManifestReader::readCompiled('server-manifest.php') as $name => $entry) {
            $servers[] = [
                'name'    => $name,
                'class'   => $entry['class'] ?? '',
                'why'     => $entry['why'] ?? '',
                'restart' => $entry['restart'] ?? [],
            ];
        }

        return Response::json(['servers' => $servers]);
    }

    /** GET /heartbeat — what the server process last wrote. */
    public function heartbeat(Request $request): Response
    {
        return Response::json([
            'ticks'   => (int) ($this->cache->get('heartbeat:ticks') ?? 0),
            'stopped' => $this->cache->get('heartbeat:stopped'),
        ]);
    }
}
