<?php

declare(strict_types=1);

namespace Examples\SupportHelpers;

use Project\Support\Entity\Entity;

/**
 * An entity: typed attributes over a raw row, safe mass assignment, change
 * tracking for partial updates, and domain events for the service to publish.
 */
final class Order extends Entity
{
    /** Only these can come from user input through fill(). */
    protected array $fillable = ['customer', 'total', 'paid', 'tags', 'note'];

    /** Never from user input, whatever the request body says. */
    protected array $guarded = ['id', 'status'];

    /** Left out of toArray()/JSON. */
    protected array $hidden = ['card_token'];

    /** Row (DataSource) shape <-> PHP shape. */
    protected array $casts = [
        'id'        => 'int',
        'total'     => 'int',
        'paid'      => 'bool',
        'tags'      => 'json[array]',
        'placed_at' => 'datetime',
    ];

    /** Creation is where the "OrderPlaced" fact is born — reconstitute() records nothing. */
    public static function place(int $id, string $customer, int $total): self
    {
        $order = self::make()->forceFill([
            'id'       => $id,
            'customer' => $customer,
            'total'    => $total,
            'paid'     => false,
            'status'   => 'new',
        ]);
        $order->recordEvent(new OrderPlaced($id, $total));

        return $order;
    }

    public function markPaid(): void
    {
        $this->forceFill(['paid' => true, 'status' => 'paid']);
        $this->recordEvent(new OrderPaid($this->getInt('id')));
    }
}
