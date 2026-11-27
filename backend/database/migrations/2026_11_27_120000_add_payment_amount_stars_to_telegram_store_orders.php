<?php

use Illuminate\Database\Migrations\Migration;
use Illuminate\Database\Schema\Blueprint;
use Illuminate\Support\Facades\Schema;

return new class extends Migration
{
    /** Telegram Stars an order's open invoice asks for, and what a Stars payment actually brought. */
    public function up(): void
    {
        Schema::table('telegram_store_orders', function (Blueprint $table) {
            $table->unsignedInteger('payment_amount_stars')->nullable()->after('payment_amount_rub');
        });
    }

    public function down(): void
    {
        Schema::table('telegram_store_orders', function (Blueprint $table) {
            $table->dropColumn('payment_amount_stars');
        });
    }
};
