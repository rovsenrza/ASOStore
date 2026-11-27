<?php

use App\Enums\AppleTeamStatus;
use App\Models\AppArtifact;
use App\Models\AppClone;
use App\Models\AppleTeam;
use App\Models\CatalogApp;
use Illuminate\Foundation\Testing\RefreshDatabase;

uses(RefreshDatabase::class);

// A clone signs under its own bundle ID: the usual signing ID with `.c<number>` appended.

function cloneArtifact(string $listingId = 'com.ruappstore.vk', string $original = 'org.vk.app', array $inspection = []): AppArtifact
{
    $app = CatalogApp::factory()->create(['bundle_identifier' => $listingId]);

    return new AppArtifact(['app_id' => $app->id, 'bundle_identifier' => $original, 'inspection' => $inspection]);
}

function cloneNumbered(int $number): AppClone
{
    return new AppClone(['number' => $number]);
}

function otherTeam(): AppleTeam
{
    return new AppleTeam(['apple_team_id' => 'WU5Y6G68J9', 'is_primary' => false]);
}

function instantTeam(): AppleTeam
{
    return new AppleTeam(['apple_team_id' => 'INSTANT001', 'status' => AppleTeamStatus::External, 'external_bundle_base' => 'app.instant.x']);
}

it('appends the clone number under the primary team', function () {
    $team = new AppleTeam(['apple_team_id' => 'AAAAAAAAAA', 'is_primary' => true]);

    $artifact = cloneArtifact();

    expect($artifact->signingBundleIdentifier($team, cloneNumbered(2)))->toBe('com.ruappstore.vk.c2')
        ->and($artifact->signingBundleIdentifier(null, cloneNumbered(3)))->toBe('com.ruappstore.vk.c3');
});

it('puts the clone number after the team suffix on another team', function () {
    expect(cloneArtifact()->signingBundleIdentifier(otherTeam(), cloneNumbered(2)))->toBe('com.ruappstore.vk.wu5y6g68j9.c2');
});

it('puts the clone number after the listing sub-ID on an instant-certificate team', function () {
    $artifact = cloneArtifact();
    $artifact->app_id = 17;

    expect($artifact->signingBundleIdentifier(instantTeam(), cloneNumbered(2)))->toBe('app.instant.x.a17.c2');
});

it('derives extension IDs from the clone ID', function () {
    $artifact = cloneArtifact(inspection: [
        'bundle' => ['path' => 'Payload/VK.app'],
        'nested_bundles' => [
            ['type' => 'extension', 'path' => 'Payload/VK.app/PlugIns/Share.appex', 'bundle_identifier' => 'org.vk.app.share'],
            ['type' => 'extension', 'path' => 'Payload/VK.app/PlugIns/Other.appex', 'bundle_identifier' => 'org.other.widget'],
        ],
    ]);

    $ids = array_column($artifact->signingExtensions(null, cloneNumbered(2)), 'bundle_identifier');

    expect($ids)->toBe(['com.ruappstore.vk.c2.share', 'com.ruappstore.vk.c2.widget']);
});

it('leaves every ID unchanged without a clone', function () {
    $artifact = cloneArtifact(inspection: [
        'bundle' => ['path' => 'Payload/VK.app'],
        'nested_bundles' => [
            ['type' => 'extension', 'path' => 'Payload/VK.app/PlugIns/Share.appex', 'bundle_identifier' => 'org.vk.app.share'],
        ],
    ]);

    expect($artifact->signingBundleIdentifier())->toBe('com.ruappstore.vk')
        ->and($artifact->signingBundleIdentifier(null, null))->toBe('com.ruappstore.vk')
        ->and($artifact->signingBundleIdentifier(otherTeam()))->toBe('com.ruappstore.vk.wu5y6g68j9')
        ->and(array_column($artifact->signingExtensions(), 'bundle_identifier'))->toBe(['com.ruappstore.vk.share'])
        ->and(array_column($artifact->signingExtensions(otherTeam()), 'bundle_identifier'))->toBe(['com.ruappstore.vk.wu5y6g68j9.share']);
});
