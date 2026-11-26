<?php

use Illuminate\Database\Migrations\Migration;
use Illuminate\Database\Schema\Blueprint;
use Illuminate\Support\Facades\Schema;

return new class extends Migration
{
    /**
     * The storefront feed ranks apps by the devices that received them (count distinct device_id
     * per app, overall and for the last seven days). With only app_id indexed, every app's count
     * read its installation rows; this index answers each count from the index alone.
     */
    public function up(): void
    {
        Schema::table('installations', function (Blueprint $table) {
            $table->index(['app_id', 'delivered_at', 'device_id'], 'installations_app_delivered_device_index');
        });
    }

    public function down(): void
    {
        Schema::table('installations', function (Blueprint $table) {
            $table->dropIndex('installations_app_delivered_device_index');
        });
    }
};
