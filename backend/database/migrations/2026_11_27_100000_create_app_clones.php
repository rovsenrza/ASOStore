<?php

use Illuminate\Database\Migrations\Migration;
use Illuminate\Database\Schema\Blueprint;
use Illuminate\Support\Facades\Schema;

return new class extends Migration
{
    /**
     * A clone is a second (third, ...) copy of one catalog app on one device, with its own bundle ID
     * (`<signing id>.c<number>`), name and icon. Numbers are never reused, so a soft-deleted clone
     * keeps its number and its bundle ID is never handed to a different clone.
     */
    public function up(): void
    {
        Schema::create('app_clones', function (Blueprint $table) {
            $table->id();
            $table->ulid('public_id')->unique();
            $table->foreignId('user_id')->constrained()->cascadeOnDelete();
            $table->foreignId('device_id')->constrained()->cascadeOnDelete();
            $table->foreignId('app_id')->constrained('apps')->restrictOnDelete();
            $table->unsignedSmallInteger('number');
            $table->string('display_name', 30);
            $table->string('icon_path')->nullable();
            $table->char('icon_sha256', 64)->nullable();
            $table->timestamps();
            $table->softDeletes();

            $table->unique(['device_id', 'app_id', 'number']);
        });

        Schema::table('installations', function (Blueprint $table) {
            $table->foreignId('app_clone_id')->nullable()->after('app_id')->constrained('app_clones')->nullOnDelete();
        });

        Schema::table('signed_builds', function (Blueprint $table) {
            $table->foreignId('app_clone_id')->nullable()->constrained('app_clones')->nullOnDelete();
        });
    }

    public function down(): void
    {
        Schema::table('signed_builds', function (Blueprint $table) {
            $table->dropConstrainedForeignId('app_clone_id');
        });

        Schema::table('installations', function (Blueprint $table) {
            $table->dropConstrainedForeignId('app_clone_id');
        });

        Schema::dropIfExists('app_clones');
    }
};
