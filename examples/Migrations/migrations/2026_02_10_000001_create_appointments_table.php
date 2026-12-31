<?php

// Release 2. Shipped a month later: applying it makes a SECOND batch, so a
// rollback of that release undoes this file and leaves release 1 alone.

use AlfaCode\LetMigrate\Contract\MigrationInterface;
use AlfaCode\LetMigrate\Contract\SchemaBuilderInterface;
use AlfaCode\LetMigrate\Schema\Blueprint;

return new class implements MigrationInterface
{
    public function up(SchemaBuilderInterface $schema): void
    {
        $schema->create('appointments', static function (Blueprint $t): void {
            $t->id();
            $t->bigInteger('patient_id');
            $t->dateTime('starts_at');
            $t->string('status', 20)->default('booked');
        });
    }

    public function down(SchemaBuilderInterface $schema): void
    {
        $schema->dropIfExists('appointments');
    }
};
