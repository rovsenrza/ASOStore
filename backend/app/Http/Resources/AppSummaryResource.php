<?php

namespace App\Http\Resources;

use App\Models\CatalogApp;
use App\Models\User;
use App\Services\Catalog\InstallStateResolver;
use Illuminate\Http\Request;
use Illuminate\Http\Resources\Json\JsonResource;

/**
 * Catalog card shape used by lists and the feed.
 *
 * @mixin CatalogApp
 */
class AppSummaryResource extends JsonResource
{
    public const RELATIONS = ['category', 'publisher', 'latestVersion', ...InstallStateResolver::REQUIRED_RELATIONS];

    /**
     * @return array<string, mixed>
     */
    public function toArray(Request $request): array
    {
        $user = $request->user('sanctum');

        return [
            'id' => $this->public_id,
            'slug' => $this->slug,
            'name' => $this->name,
            'subtitle' => $this->subtitle,
            'category' => [
                'id' => $this->category->public_id,
                'slug' => $this->category->slug,
                'title' => $this->category->title,
                'kind' => $this->category->kind->value,
            ],
            'publisher' => [
                'id' => $this->publisher->public_id,
                'name' => $this->publisher->name,
            ],
            'icon_url' => $this->iconUrl(),
            // Banner for hero cards: the first screenshot, when there is one.
            'feature_image_url' => $this->bannerUrl(),
            'age_rating' => $this->age_rating,
            // When the listing was added to the store (the "new" list's order).
            'added_at' => $this->created_at?->toIso8601ZuluString(),
            'latest_version' => $this->latestVersion ? [
                'version' => $this->latestVersion->version,
                'build_number' => $this->latestVersion->build_number,
                'min_ios_version' => $this->latestVersion->min_ios_version,
                'released_at' => $this->latestVersion->released_at?->toIso8601ZuluString(),
                // When this version reached the store (the "updated 2 days ago" a customer sees).
                'published_at' => $this->latestVersion->created_at?->toIso8601ZuluString(),
                'size_bytes' => $this->publishedArtifact?->size_bytes,
            ] : null,
            'install_state' => self::resolver($request)->resolve(
                $this->resource,
                $user instanceof User ? $user : null,
            ),
        ];
    }

    /**
     * One resolver per request: its device and access lookups are then made once for a whole list
     * (the feed resolved ~150 cards with a subscription query each), and never outlive the request.
     */
    private static function resolver(Request $request): InstallStateResolver
    {
        $resolver = $request->attributes->get(InstallStateResolver::class);
        if (! $resolver instanceof InstallStateResolver) {
            $resolver = app(InstallStateResolver::class);
            $request->attributes->set(InstallStateResolver::class, $resolver);
        }

        return $resolver;
    }
}
