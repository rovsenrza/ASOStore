<?php

use Illuminate\Database\Migrations\Migration;
use Illuminate\Database\Schema\Blueprint;
use Illuminate\Support\Facades\Schema;

return new class extends Migration
{
    /**
     * Apple's resource ID of each App ID a team has (BundleIdResources). Apple's bundle-ID search is
     * a prefix match, so every clone ID (`<id>.c<n>`, and its extensions) would add to the pages an
     * original's lookup reads; a recorded ID is not searched for again. A new table: safe on the live DB.
     */
    public function up(): void
    {
        if (Schema::hasTable('apple_bundle_ids')) {
            return;
        }
        Schema::create('apple_bundle_ids', function (Blueprint $table) {
            $table->id();
            $table->foreignId('apple_team_id')->constrained('apple_teams')->cascadeOnDelete();
            $table->string('identifier');
            $table->string('resource_id', 64);
            $table->timestamps();

            $table->unique(['apple_team_id', 'identifier']);
        });
    }

    public function down(): void
    {
        Schema::dropIfExists('apple_bundle_ids');
    }
};
