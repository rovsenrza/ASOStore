<?php

use Illuminate\Database\Migrations\Migration;
use Illuminate\Database\Schema\Blueprint;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Schema;

return new class extends Migration
{
    /**
     * A clone is a second (third, ...) copy of one catalog app on one device, with its own bundle ID
     * (`<signing id>.c<number>`), name and icon. Numbers are never reused, so a soft-deleted clone
     * keeps its number and its bundle ID is never handed to a different clone.
     *
     * Safe on the live database: every step is skipped when already done (a re-run after a partial
     * failure), no column is placed with AFTER (that would rebuild the table), and the foreign keys on
     * the large installations and signed_builds tables are added with foreign_key_checks off (MySQL then
     * adds them in place, without a table copy or a scan) and a short metadata-lock wait, so a busy table
     * fails the migration fast instead of queueing every query behind it.
     */
    public function up(): void
    {
        if (! Schema::hasTable('app_clones')) {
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
        }

        $this->onLiveTable(function () {
            $this->addCloneReference('installations', nullOnDelete: true);
            // A build is never left pointing at no clone: a clone with builds cannot be hard-deleted.
            $this->addCloneReference('signed_builds', nullOnDelete: false);
        });
    }

    public function down(): void
    {
        $this->onLiveTable(function () {
            foreach (['signed_builds', 'installations'] as $table) {
                if (! Schema::hasColumn($table, 'app_clone_id')) {
                    continue;
                }
                $hasForeignKey = collect(Schema::getForeignKeys($table))->contains(fn (array $key) => $key['columns'] === ['app_clone_id']);
                $hasIndex = Schema::hasIndex($table, ['app_clone_id']);
                Schema::table($table, function (Blueprint $blueprint) use ($hasForeignKey, $hasIndex) {
                    if ($hasForeignKey) {
                        $blueprint->dropForeign(['app_clone_id']);
                    }
                    if ($hasIndex) {
                        $blueprint->dropIndex(['app_clone_id']);
                    }
                    $blueprint->dropColumn('app_clone_id');
                });
            }
        });

        Schema::dropIfExists('app_clones');
    }

    /** A nullable, indexed app_clone_id with its foreign key, each added only when missing. */
    private function addCloneReference(string $table, bool $nullOnDelete): void
    {
        if (! Schema::hasColumn($table, 'app_clone_id')) {
            Schema::table($table, function (Blueprint $blueprint) {
                $blueprint->unsignedBigInteger('app_clone_id')->nullable();
                $blueprint->index('app_clone_id');
            });
        }
        $hasForeignKey = collect(Schema::getForeignKeys($table))->contains(fn (array $key) => $key['columns'] === ['app_clone_id']);
        if (! $hasForeignKey) {
            Schema::table($table, function (Blueprint $blueprint) use ($nullOnDelete) {
                $foreign = $blueprint->foreign('app_clone_id')->references('id')->on('app_clones');
                $nullOnDelete ? $foreign->nullOnDelete() : $foreign->restrictOnDelete();
            });
        }
    }

    /** On MySQL: a 10 s metadata-lock wait and no foreign-key checks for $alter; the session's settings are restored after. */
    private function onLiveTable(callable $alter): void
    {
        if (DB::getDriverName() !== 'mysql') {
            $alter();

            return;
        }
        $saved = DB::selectOne('SELECT @@SESSION.lock_wait_timeout AS lock_wait, @@SESSION.foreign_key_checks AS fk_checks');
        DB::statement('SET SESSION lock_wait_timeout = 10');
        DB::statement('SET SESSION foreign_key_checks = 0');
        try {
            $alter();
        } finally {
            DB::statement('SET SESSION foreign_key_checks = '.(int) $saved->fk_checks);
            DB::statement('SET SESSION lock_wait_timeout = '.(int) $saved->lock_wait);
        }
    }
};
