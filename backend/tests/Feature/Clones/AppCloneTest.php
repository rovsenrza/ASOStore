<?php

use App\Models\AppClone;
use App\Models\CatalogApp;
use App\Models\Device;
use App\Models\User;
use Illuminate\Database\QueryException;
use Illuminate\Support\Facades\DB;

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
