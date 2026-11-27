<?php

namespace App\Http\Resources;

use App\Models\CatalogApp;
use App\Services\Clones\CloneAvailability;
use App\Services\Devices\CurrentDevice;
use App\Services\Signing\CompatShim;
use Illuminate\Http\Request;

/**
 * App page shape: the summary plus long-form content.
 *
 * @mixin CatalogApp
 */
class AppDetailResource extends AppSummaryResource
{
    /**
     * @return array<string, mixed>
     */
    public function toArray(Request $request): array
    {
        $summary = parent::toArray($request);

        $summary['description'] = $this->description;
        $summary['release_notes'] = $this->latestVersion?->release_notes;
        $summary['screenshots'] = $this->screenshots->map(fn ($screenshot) => [
            'url' => $screenshot->url(),
            'width' => $screenshot->width,
            'height' => $screenshot->height,
        ])->all();
        $summary['publisher']['website'] = $this->publisher->website;
        $summary['support_url'] = $this->support_url;
        $summary['privacy_url'] = $this->privacy_url;

        // Whether the clone sheet may be offered for the calling device (it is switched on per device while clones are proven).
        // False for apps that cannot be cloned (the storefront app, apps the shim cannot clone), as the API would refuse them.
        // The switch is checked first, so while clones are off no app page does any clone work.
        $summary['clones_enabled'] = CloneAvailability::enabledFor(app(CurrentDevice::class)->resolve($request))
            && ! $this->is_storefront
            && ($this->publishedArtifact === null || app(CompatShim::class)->cloneUnsupportedReason($this->publishedArtifact) === null);

        return $summary;
    }
}
