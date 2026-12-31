<?php

// Release 1. A migration is a file that returns an object with up() and down():
// up() moves the schema forward, down() is its exact reverse.

use AlfaCode\LetMigrate\Contract\MigrationInterface;
use AlfaCode\LetMigrate\Contract\SchemaBuilderInterface;
use AlfaCode\LetMigrate\Schema\Blueprint;

return new class implements MigrationInterface
{
    public function up(SchemaBuilderInterface $schema): void
    {
        $schema->create('patients', static function (Blueprint $t): void {
            $t->id();
            $t->string('name', 120);
            $t->string('email', 191)->nullable();
            $t->timestamps();
            $t->unique(['email'], 'uq_patients_email');
        });
    }

    public function down(SchemaBuilderInterface $schema): void
    {
        $schema->dropIfExists('patients');
    }
};
