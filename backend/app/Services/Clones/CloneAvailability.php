<?php

namespace App\Services\Clones;

use App\Models\Device;

/**
 * Whether app clones are switched on: for everyone (storefront.clones.enabled), or for the listed
 * devices only (storefront.clones.devices, public IDs) while the feature is being proven.
 */
class CloneAvailability
{
    public static function enabledFor(?Device $device): bool
    {
        if ((bool) config('storefront.clones.enabled')) {
            return true;
        }
        if ($device === null) {
            return false;
        }
        $allowed = config('storefront.clones.devices', []);
        $allowed = is_array($allowed) ? $allowed : explode(',', (string) $allowed);

        return in_array(strtolower($device->public_id), array_map(fn ($id) => strtolower(trim((string) $id)), $allowed), true);
    }
}
