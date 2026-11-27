<?php

use Illuminate\Database\Migrations\Migration;
use Illuminate\Database\Schema\Blueprint;
use Illuminate\Support\Facades\Schema;

return new class extends Migration
{
    /**
     * A clone build carries the name and icon the clone had when it was signed. A later rename or
     * icon change no longer matches, so the next install signs a new build instead of reusing it.
     * Re-runnable, and the columns go at the end of the table (no AFTER: an instant add on MySQL).
     */
    public function up(): void
    {
        foreach (['rebrand_name' => fn (Blueprint $table) => $table->string('rebrand_name', 30)->nullable(),
            'rebrand_icon_sha256' => fn (Blueprint $table) => $table->char('rebrand_icon_sha256', 64)->nullable()] as $column => $add) {
            if (! Schema::hasColumn('signed_builds', $column)) {
                Schema::table('signed_builds', $add);
            }
        }
    }

    public function down(): void
    {
        $columns = array_values(array_filter(['rebrand_name', 'rebrand_icon_sha256'], fn (string $column) => Schema::hasColumn('signed_builds', $column)));
        if ($columns !== []) {
            Schema::table('signed_builds', fn (Blueprint $table) => $table->dropColumn($columns));
        }
    }
};
