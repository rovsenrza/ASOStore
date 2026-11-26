<?php

namespace App\Models;

use App\Models\Concerns\HasPublicId;
use App\Services\Clones\CloneIcons;
use Database\Factories\AppCloneFactory;
use Illuminate\Database\Eloquent\Factories\HasFactory;
use Illuminate\Database\Eloquent\Model;
use Illuminate\Database\Eloquent\Relations\BelongsTo;
use Illuminate\Database\Eloquent\SoftDeletes;
use Illuminate\Support\Carbon;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Storage;

/**
 * A per-device copy of a catalog app with its own bundle ID (`<signing id>.c<number>`), name and icon.
 *
 * @property int $user_id
 * @property int $device_id
 * @property int $app_id
 * @property int $number
 * @property string $display_name
 * @property string|null $icon_path
 * @property string|null $icon_sha256
 * @property Carbon|null $created_at
 * @property Carbon|null $updated_at
 * @property Carbon|null $deleted_at
 */
class AppClone extends Model
{
    /** @use HasFactory<AppCloneFactory> */
    use HasFactory, HasPublicId, SoftDeletes;

    /** The original app is number 1 implicitly; clones start at 2. */
    public const FIRST_NUMBER = 2;

    protected $fillable = ['user_id', 'device_id', 'app_id', 'number', 'display_name', 'icon_path', 'icon_sha256'];

    protected function casts(): array
    {
        return ['number' => 'integer'];
    }

    /**
     * Creates the next clone of the app on the device. The device row is locked so concurrent
     * requests serialize, and the number is one past the highest ever used (soft-deleted clones
     * included), so a number is never reused. The unique index on (device, app, number) is the
     * guarantee when the lock is not enough (for example SQLite, which has no row locks).
     */
    public static function nextFor(Device $device, CatalogApp $app, User $user, string $name): self
    {
        return DB::transaction(function () use ($device, $app, $user, $name) {
            Device::query()->whereKey($device->getKey())->lockForUpdate()->first();

            $max = (int) self::withTrashed()
                ->where('device_id', $device->getKey())
                ->where('app_id', $app->getKey())
                ->max('number');

            return self::create([
                'user_id' => $user->getKey(),
                'device_id' => $device->getKey(),
                'app_id' => $app->getKey(),
                'number' => max(self::FIRST_NUMBER, $max + 1),
                'display_name' => $name,
            ]);
        });
    }

    /** A URL the app and the install manifest can load (the 180 px icon on the public disk); null while the clone keeps the original's icon. */
    public function iconUrl(): ?string
    {
        return $this->icon_sha256 ? Storage::disk('public')->url(CloneIcons::publicPath($this, $this->icon_sha256)) : null;
    }

    /**
     * @return BelongsTo<CatalogApp, $this>
     */
    public function app(): BelongsTo
    {
        return $this->belongsTo(CatalogApp::class, 'app_id')->withTrashed();
    }

    /**
     * @return BelongsTo<Device, $this>
     */
    public function device(): BelongsTo
    {
        return $this->belongsTo(Device::class);
    }

    /**
     * @return BelongsTo<User, $this>
     */
    public function user(): BelongsTo
    {
        return $this->belongsTo(User::class);
    }
}
