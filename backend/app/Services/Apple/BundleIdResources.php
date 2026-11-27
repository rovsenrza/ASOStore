<?php

namespace App\Services\Apple;

use App\Models\AppleBundleId;
use App\Models\AppleTeam;

/**
 * Apple's resource ID for a team's App ID, looked up once. AppleIntegration::ensureBundleId searches by
 * prefix (filter[identifier]), so each clone ID (`<id>.c<n>` and its extensions) would add to the pages
 * the original's search reads, until it ran past its page limit. The answer is recorded in
 * apple_bundle_ids, for originals and clones alike, and read from there afterwards.
 */
class BundleIdResources
{
    public function __construct(private readonly AppleIntegration $apple) {}

    /**
     * The App ID's resource ID, from the record or else from Apple (found or created there, then recorded).
     * $recorded tells whether it came from the record, so a caller can forget a stale one.
     */
    public function ensure(AppleTeam $team, string $identifier, string $name, ?bool &$recorded = null): string
    {
        $known = AppleBundleId::query()->where('apple_team_id', $team->id)->where('identifier', $identifier)->value('resource_id');
        if (is_string($known) && $known !== '') {
            $recorded = true;

            return $known;
        }
        $recorded = false;
        $resource = $this->apple->ensureBundleId($team, $identifier, $name);
        AppleBundleId::query()->upsert(
            [['apple_team_id' => $team->id, 'identifier' => $identifier, 'resource_id' => $resource, 'created_at' => now(), 'updated_at' => now()]],
            ['apple_team_id', 'identifier'],
            ['resource_id', 'updated_at'],
        );

        return $resource;
    }

    /** Drops a recorded resource ID that Apple no longer knows (the App ID was deleted there). */
    public function forget(AppleTeam $team, string $identifier): void
    {
        AppleBundleId::query()->where('apple_team_id', $team->id)->where('identifier', $identifier)->delete();
    }
}
