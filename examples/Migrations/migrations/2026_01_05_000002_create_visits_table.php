<?php

// Release 1, second file. Files run in filename order, so visits is created
// after the patients table it points at.

use AlfaCode\LetMigrate\Contract\MigrationInterface;
use AlfaCode\LetMigrate\Contract\SchemaBuilderInterface;
use AlfaCode\LetMigrate\Schema\Blueprint;

return new class implements MigrationInterface
{
    public function up(SchemaBuilderInterface $schema): void
    {
        $schema->create('visits', static function (Blueprint $t): void {
            $t->id();
            $t->bigInteger('patient_id');
            $t->text('reason')->nullable();
            $t->dateTime('seen_at');
            $t->index(['patient_id'], 'idx_visits_patient');
        });
    }

    public function down(SchemaBuilderInterface $schema): void
    {
        $schema->dropIfExists('visits');
    }
};
