<?php

declare(strict_types=1);

namespace Examples\SupportHelpers\Tests;

use Examples\SupportHelpers\{Order, OrderPaid, OrderPlaced, Provider};
use Examples\Support\ExampleTestCase;
use Project\Support\{Arr, Collection, Str};
use Project\Support\Casting\DataCaster;
use Project\Support\Hydration\DataConverter;

/**
 * The project-layer helpers: dependency-free, no container, no I/O — usable
 * from a controller, a job, or a plain script alike.
 */
final class SupportHelpersTest extends ExampleTestCase
{
    private string $timezone;

    protected function setUp(): void
    {
        parent::setUp();

        // Date casts read the default timezone; pin it so the test means the
        // same thing on every machine, and put it back afterwards.
        $this->timezone = date_default_timezone_get();
        date_default_timezone_set('UTC');
    }

    protected function tearDown(): void
    {
        date_default_timezone_set($this->timezone);

        parent::tearDown();
    }

    // ── Collection / Arr / Str ───────────────────────────────────────────────

    public function test_collection_pipelines(): void
    {
        $orders = Collection::make([
            ['id' => 1, 'status' => 'paid', 'total' => 1200],
            ['id' => 2, 'status' => 'open', 'total' => 300],
            ['id' => 3, 'status' => 'paid', 'total' => 450],
        ]);

        self::assertSame([1, 3], $orders->where('status', 'paid')->pluck('id')->values()->toArray());
        self::assertSame(1950, $orders->sum('total'));
        self::assertSame(650, $orders->avg('total'));
        self::assertSame([2, 3, 1], $orders->sortBy('total')->pluck('id')->values()->toArray());
        self::assertSame(['paid' => 2, 'open' => 1], $orders->groupBy('status')->map(static fn(Collection $g): int => $g->count())->toArray());
        self::assertSame('1,2,3', $orders->implode(',', 'id'));
        self::assertSame(2, $orders->chunk(2)->count());
        self::assertSame(1200, $orders->first(static fn(array $o): bool => $o['total'] > 1000)['total']);
        self::assertTrue($orders->isNotEmpty());
    }

    /**
     * A string is always a field name, even one that is also a PHP function:
     * "count" and "date" are read from each item, not called.
     */
    public function test_a_field_named_like_a_php_function_is_read_not_called(): void
    {
        $visits = Collection::make([
            ['date' => '2026-01-01', 'count' => 2],
            ['date' => '2026-01-01', 'count' => 3],
            ['date' => '2026-01-02', 'count' => 5],
        ]);

        self::assertSame(10, $visits->sum('count'));
        self::assertEqualsWithDelta(10 / 3, $visits->avg('count'), 1e-9);
        self::assertSame(5, $visits->max('count'));
        self::assertSame(['2026-01-01', '2026-01-02'], $visits->groupBy('date')->keys()->toArray());
        self::assertFalse(Collection::make(['a', 'b'])->contains('count'), 'a value, not a callback');
        self::assertSame(13, $visits->sum(static fn(array $v): int => $v['count'] + 1), 'a closure still computes');
    }

    public function test_arr_dotted_access(): void
    {
        $config = ['mail' => ['from' => ['name' => 'Clinic']]];
        Arr::set($config, 'mail.from.address', 'noreply@example.test');

        self::assertSame('Clinic', Arr::get($config, 'mail.from.name'));
        self::assertSame('fallback', Arr::get($config, 'mail.to', 'fallback'));
        self::assertTrue(Arr::has($config, 'mail.from.address'));
        self::assertSame(['a' => 1], Arr::only(['a' => 1, 'b' => 2], ['a']));
        self::assertSame(['b' => 2], Arr::except(['a' => 1, 'b' => 2], ['a']));
        self::assertSame([1, 2, 3], Arr::flatten([1, [2, [3]]]));
        self::assertSame(['x', 'y'], Arr::pluck([['n' => 'x'], ['n' => 'y']], 'n'));
        self::assertFalse(Arr::isAssoc([1, 2]));
    }

    public function test_str_case_conversions(): void
    {
        self::assertSame('order-total', Str::slug('Order Total'));
        self::assertSame('über-café', Str::slug('Über Café'), 'non-ASCII capitals are lowered too');
        self::assertSame('order_total', Str::snake('orderTotal'));
        self::assertSame('OrderTotal', Str::studly('order_total'));
        self::assertSame('orderTotal', Str::camel('order_total'));
        self::assertSame('order-total', Str::kebab('orderTotal'));
        self::assertSame('Order...', Str::limit('Order Total', 5));
        self::assertTrue(Str::startsWith('invoice-7', 'invoice'));
        self::assertSame(12, strlen(Str::random(12)));
    }

    // ── Entity ───────────────────────────────────────────────────────────────

    /** fill() takes user input safely: unlisted and guarded keys are dropped, not stored. */
    public function test_mass_assignment_respects_fillable_and_guarded(): void
    {
        $order = Order::make()->fill(['customer' => 'ada', 'total' => 500, 'status' => 'paid', 'is_admin' => true]);

        self::assertSame('ada', $order->customer);
        self::assertNull($order->getRawAttribute('status'), 'guarded: cannot be over-posted');
        self::assertFalse($order->hasAttribute('is_admin'), 'not fillable: dropped');
        self::assertTrue($order->isFillable('note'));
        self::assertFalse($order->isFillable('id'));
    }

    /** A raw DB row reads back typed. */
    public function test_casts_turn_a_raw_row_into_php_types(): void
    {
        $order = Order::reconstitute([
            'id' => '7', 'total' => '1999', 'paid' => '0',
            'tags' => '["gift","express"]', 'placed_at' => '2026-12-30 10:00:00',
        ]);

        self::assertSame(7, $order->id);
        self::assertSame(1999, $order->total);
        self::assertFalse($order->paid);
        self::assertSame(['gift', 'express'], $order->tags);
        self::assertInstanceOf(\DateTimeImmutable::class, $order->placed_at);
        self::assertSame('2026-12-30T10:00:00+00:00', $order->placed_at->format(DATE_ATOM));
    }

    /** Dirty tracking: an UPDATE writes only what changed. */
    public function test_dirty_tracking_gives_the_changed_columns(): void
    {
        $order = Order::reconstitute(['id' => 7, 'customer' => 'ada', 'total' => 100, 'note' => '']);
        self::assertTrue($order->isClean());

        $order->fill(['note' => 'leave at door', 'total' => 100]);

        self::assertTrue($order->isDirty('note'));
        self::assertFalse($order->isDirty('total'), 'same value: not a change');
        self::assertSame(['note' => 'leave at door'], $order->toRawArray(onlyChanged: true));
        self::assertSame('', $order->getOriginal('note'));

        $order->syncOriginal();  // what a repository does after saving
        self::assertTrue($order->isClean());
    }

    public function test_hidden_fields_stay_out_of_json(): void
    {
        $order = Order::reconstitute(['id' => 1, 'customer' => 'ada', 'card_token' => 'tok_secret']);

        self::assertArrayNotHasKey('card_token', $order->toArray());
        self::assertStringNotContainsString('tok_secret', $order->toJson());
        self::assertSame('tok_secret', $order->getRawAttribute('card_token'), 'still there for the code that needs it');
    }

    /** The entity records what happened; the service publishes it after the commit. */
    public function test_domain_events_are_recorded_then_released_once(): void
    {
        $order = Order::place(9, 'bob', 300);
        $order->markPaid();

        $events = $order->releaseEvents();
        self::assertCount(2, $events);
        self::assertInstanceOf(OrderPlaced::class, $events[0]);
        self::assertInstanceOf(OrderPaid::class, $events[1]);
        self::assertSame(9, $events[1]->orderId);

        self::assertFalse($order->hasEvents(), 'released means cleared: never published twice');
        self::assertFalse(Order::reconstitute(['id' => 9])->hasEvents(), 'loading from the DB is not an event');
    }

    public function test_a_sealed_entity_cannot_change(): void
    {
        $order = Order::reconstitute(['id' => 1, 'total' => 10])->seal();

        $this->expectException(\LogicException::class);
        $order->fill(['total' => 0]);
    }

    // ── DataCaster / DataConverter ───────────────────────────────────────────

    public function test_data_caster_both_directions(): void
    {
        $caster = new DataCaster(types: ['paid' => 'bool', 'tags' => 'csv', 'at' => 'datetime', 'note' => '?string']);

        self::assertTrue($caster->castAs('1', 'paid', 'get'));
        self::assertSame(['a', 'b'], $caster->castAs('a,b', 'tags', 'get'));
        self::assertSame('a,b', $caster->castAs(['a', 'b'], 'tags', 'set'));
        self::assertSame('2026-01-02 03:04:05', $caster->castAs(new \DateTimeImmutable('2026-01-02 03:04:05'), 'at', 'set'));
        self::assertNull($caster->castAs(null, 'note', 'get'), '"?" lets null through');
        self::assertSame('untyped', $caster->castAs('untyped', 'other', 'get'), 'no type: unchanged');
    }

    /** A repository's two directions: row -> entity -> row, losslessly. */
    public function test_data_converter_round_trip(): void
    {
        $converter = new DataConverter(['id' => 'int', 'total' => 'int', 'paid' => 'bool', 'placed_at' => 'datetime']);
        $row = ['id' => '3', 'customer' => 'cleo', 'total' => '450', 'paid' => '1', 'placed_at' => '2026-01-02 03:04:05'];

        $order = $converter->reconstruct(Order::class, $row);
        self::assertInstanceOf(Order::class, $order);
        self::assertSame(450, $order->total);

        self::assertSame(
            ['id' => 3, 'customer' => 'cleo', 'total' => 450, 'paid' => true, 'placed_at' => '2026-01-02 03:04:05'],
            $converter->extract($order),
        );
    }

    // ── Over HTTP ────────────────────────────────────────────────────────────

    public function test_the_routes(): void
    {
        $this->boot(modules: [Provider::class]);

        $this->get('/support/report')->assertOk()->assertJsonFragment(['revenue' => 1650, 'paidCustomers' => ['ada', 'cleo']]);
        $this->get('/support/text?value=Order%20Total')->assertOk()->assertJsonFragment(['slug' => 'order-total', 'snake' => 'order_total']);
        $this->get('/support/order')->assertOk()->assertJsonFragment(['events' => ['OrderPlaced', 'OrderPaid']])->assertDontSee('tok_secret');
    }
}
