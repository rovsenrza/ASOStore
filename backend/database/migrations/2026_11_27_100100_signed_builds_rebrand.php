<?php

use Illuminate\Database\Migrations\Migration;
use Illuminate\Database\Schema\Blueprint;
use Illuminate\Support\Facades\Schema;

return new class extends Migration
{
    /**
     * A clone build carries the name and icon the clone had when it was signed. A later rename or
     * icon change no longer matches, so the next install signs a new build instead of reusing it.
     */
    public function up(): void
    {
        Schema::table('signed_builds', function (Blueprint $table) {
            $table->string('rebrand_name', 30)->nullable()->after('app_clone_id');
            $table->char('rebrand_icon_sha256', 64)->nullable()->after('rebrand_name');
        });
    }

    public function down(): void
    {
        Schema::table('signed_builds', function (Blueprint $table) {
            $table->dropColumn(['rebrand_name', 'rebrand_icon_sha256']);
        });
    }
};
