<?php

declare(strict_types=1);

namespace Examples\CliCommands;

use AlfacodeTeam\PhpIoCli\AbstractCommand;

/**
 * Has a constructor dependency, so it is registered in Provider::boot(): only
 * boot() knows where its dependencies come from. The kernel will not auto-
 * register a commands[] entry that needs arguments.
 *
 *   stock:add pen 5
 */
final class StockAddCommand extends AbstractCommand
{
    public function __construct(private readonly StockLedger $ledger)
    {
        parent::__construct();
    }

    protected function configure(): void
    {
        $this->name        = 'stock:add';
        $this->description = 'Add units of an item to stock';
        $this->addArgument('sku', 'item code', required: true);
        $this->addArgument('quantity', 'units to add', required: true);
    }

    protected function handle(): int
    {
        $quantity = (string) $this->argument('quantity');
        if (!ctype_digit($quantity)) {
            $this->error("quantity must be a whole number, got [{$quantity}]");

            return self::INVALID;
        }

        $sku   = (string) $this->argument('sku');
        $total = $this->ledger->add($sku, (int) $quantity);
        $this->success("{$sku}: {$total} in stock");

        return self::SUCCESS;
    }
}
