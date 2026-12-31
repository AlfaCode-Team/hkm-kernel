<?php

declare(strict_types=1);

namespace Examples\SupportHelpers;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use Project\Support\{Arr, Collection, Str};

final class HelpersController
{
    private const ORDERS = [
        ['id' => 1, 'customer' => 'ada',   'status' => 'paid', 'total' => 1200],
        ['id' => 2, 'customer' => 'bob',   'status' => 'open', 'total' => 300],
        ['id' => 3, 'customer' => 'cleo',  'status' => 'paid', 'total' => 450],
    ];

    /** GET /support/report — Collection: filter, pluck, sum, group, sort without loops. */
    public function report(Request $request): Response
    {
        $orders = Collection::make(self::ORDERS);

        return Response::json([
            'paidCustomers' => $orders->where('status', 'paid')->pluck('customer')->values()->toArray(),
            'revenue'       => $orders->where('status', 'paid')->sum('total'),
            'byStatus'      => $orders->groupBy('status')->map(static fn(Collection $g): int => $g->count())->toArray(),
            'smallestFirst' => $orders->sortBy('total')->pluck('id')->values()->toArray(),
        ]);
    }

    /** GET /support/text?value=Order Total — Str case conversions; Arr dotted access. */
    public function text(Request $request): Response
    {
        $value = (string) $request->query('value', 'Order Total');

        $settings = ['mail' => ['from' => ['name' => 'Clinic']]];
        Arr::set($settings, 'mail.from.address', 'noreply@example.test');

        return Response::json([
            'slug'   => Str::slug($value),
            'snake'  => Str::snake(Str::studly($value)),
            'camel'  => Str::camel(Str::slug($value, '_')),
            'limit'  => Str::limit($value, 5),
            'mailFrom' => Arr::get($settings, 'mail.from'),
        ]);
    }

    /** GET /support/order — an Entity: hidden fields stay out, events are collected. */
    public function order(Request $request): Response
    {
        $order = Order::place(7, 'ada', 1999);
        $order->forceFill(['card_token' => 'tok_secret']);
        $order->markPaid();

        return Response::json([
            'order'  => $order->toArray(),
            'events' => array_map(static fn(object $e): string => (new \ReflectionClass($e))->getShortName(), $order->releaseEvents()),
        ]);
    }
}
