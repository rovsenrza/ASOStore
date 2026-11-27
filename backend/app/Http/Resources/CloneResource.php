<?php

namespace App\Http\Resources;

use App\Models\AppClone;
use App\Models\User;
use App\Services\Catalog\InstallStateResolver;
use Illuminate\Http\Request;
use Illuminate\Http\Resources\Json\JsonResource;

/**
 * One per-device clone of an app, with the install CTA for it (the same shape as an app card's).
 *
 * @mixin AppClone
 */
class CloneResource extends JsonResource
{
    /**
     * @return array<string, mixed>
     */
    public function toArray(Request $request): array
    {
        $user = $request->user('sanctum') ?? $request->user();

        return [
            'id' => $this->public_id,
            'number' => $this->number,
            'display_name' => $this->display_name,
            // The 180 px icon the customer picked; null while the clone keeps the original app's icon.
            'icon_url' => $this->iconUrl(),
            'install_state' => app(InstallStateResolver::class)->resolveClone($this->resource, $user instanceof User ? $user : $this->resource->user),
        ];
    }
}
