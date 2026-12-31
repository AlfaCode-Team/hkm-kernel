<?php

declare(strict_types=1);

namespace Examples\CliCommands;

use AlfacodeTeam\PhpIoCli\AbstractCommand;

/** stock:show pen — exit 0 with the count, or exit 1 when the item is unknown. */
final class StockShowCommand extends AbstractCommand
{
    public function __construct(private readonly StockLedger $ledger)
    {
        parent::__construct();
    }

    protected function configure(): void
    {
        $this->name        = 'stock:show';
        $this->description = 'Show the units in stock of an item';
        $this->addArgument('sku', 'item code', required: true);
    }

    protected function handle(): int
    {
        $sku   = (string) $this->argument('sku');
        $count = $this->ledger->count($sku);

        if ($count === null) {
            $this->error("unknown item [{$sku}]");

            return self::FAILURE;
        }

        $this->info("{$sku}: {$count}");

        return self::SUCCESS;
    }
}
