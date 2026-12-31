<?php

declare(strict_types=1);

namespace Examples\Waf;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\DatabasePort;

final class ProductController
{
    public function __construct(private readonly DatabasePort $db) {}

    /**
     * Bound parameters are still the real defence against SQL injection; the
     * WAF only means an obvious attack never reaches this line at all.
     */
    public function search(Request $request): Response
    {
        $rows = $this->db->query(
            'SELECT * FROM products WHERE name LIKE :q',
            ['q' => '%' . (string) $request->input('q', '') . '%'],
        );

        return Response::json(['products' => $rows]);
    }
}
