<?php

use App\Models\AppClone;
use App\Models\CatalogApp;
use App\Models\Device;
use App\Models\User;
use Illuminate\Database\QueryException;
use Illuminate\Database\Schema\Blueprint;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Schema;

beforeEach(function () {
    $this->user = User::factory()->create();
    $this->device = Device::factory()->create(['user_id' => $this->user->id]);
    $this->catalogApp = CatalogApp::factory()->create();
});

it('numbers clones from 2 and never reuses a number', function () {
    $first = AppClone::nextFor($this->device, $this->catalogApp, $this->user, 'Work');
    $second = AppClone::nextFor($this->device, $this->catalogApp, $this->user, 'Home');

    expect($first->number)->toBe(2)->and($second->number)->toBe(3);

    $second->delete();

    $third = AppClone::nextFor($this->device, $this->catalogApp, $this->user, 'Again');
    expect($third->number)->toBe(4)
        ->and($third->public_id)->toHaveLength(26)
        ->and($third->display_name)->toBe('Again');
});

it('numbers clones under a lock', function () {
    [$a, $b] = DB::transaction(fn () => [
        AppClone::nextFor($this->device, $this->catalogApp, $this->user, 'A'),
        AppClone::nextFor($this->device, $this->catalogApp, $this->user, 'B'),
    ]);

    expect($a->number)->not->toBe($b->number);

    // The unique index is the real guarantee against a concurrent duplicate.
    expect(fn () => AppClone::factory()->create([
        'user_id' => $this->user->id, 'device_id' => $this->device->id, 'app_id' => $this->catalogApp->id, 'number' => $a->number,
    ]))->toThrow(QueryException::class);
});

it('numbers each device and app separately', function () {
    $other = CatalogApp::factory()->create();
    $otherDevice = Device::factory()->create(['user_id' => $this->user->id]);

    AppClone::nextFor($this->device, $this->catalogApp, $this->user, 'A');

    expect(AppClone::nextFor($this->device, $other, $this->user, 'B')->number)->toBe(2)
        ->and(AppClone::nextFor($otherDevice, $this->catalogApp, $this->user, 'C')->number)->toBe(2);
});

it('runs its migrations again, completes a partial run, and restricts deleting a clone that has builds', function () {
    $create = require database_path('migrations/2026_11_27_100000_create_app_clones.php');
    $rebrand = require database_path('migrations/2026_11_27_100100_signed_builds_rebrand.php');

    // Already applied: a second run is a no-op.
    $create->up();
    $rebrand->up();
    expect(collect(Schema::getForeignKeys('signed_builds'))->where('columns', ['app_clone_id'])->count())->toBe(1)
        ->and(collect(Schema::getForeignKeys('installations'))->where('columns', ['app_clone_id'])->count())->toBe(1)
        ->and(Schema::hasColumns('signed_builds', ['app_clone_id', 'rebrand_name', 'rebrand_icon_sha256']))->toBeTrue();

    // A partial earlier run (the column there, its foreign key not) is completed.
    $rebrand->down();
    $create->down();
    Schema::table('signed_builds', fn (Blueprint $table) => $table->unsignedBigInteger('app_clone_id')->nullable());
    $create->up();
    $rebrand->up();
    $keys = collect(Schema::getForeignKeys('signed_builds'))->where('columns', ['app_clone_id']);
    expect($keys->count())->toBe(1)
        ->and(strtolower((string) $keys->first()['on_delete']))->toBe('restrict')
        ->and(strtolower((string) collect(Schema::getForeignKeys('installations'))->firstWhere('columns', ['app_clone_id'])['on_delete']))->toBe('set null');
});
