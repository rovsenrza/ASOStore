<?php

use App\Enums\ArtifactStatus;
use App\Models\AppArtifact;
use App\Models\AppCategory;
use App\Models\AppPublisher;
use App\Models\AppVersion;
use App\Models\CatalogApp;
use App\Models\Device;
use App\Models\Installation;
use App\Models\User;
use Laravel\Sanctum\Sanctum;

it('lists only published listings', function () {
    CatalogApp::factory()->create(['name' => 'Visible']);
    CatalogApp::factory()->draft()->create(['name' => 'Draft']);
    CatalogApp::factory()->hidden()->create(['name' => 'Hidden']);
    CatalogApp::factory()->create(['name' => 'Deleted'])->delete();

    $this->getJson('/api/v1/apps')
        ->assertOk()
        ->assertJsonCount(1, 'data')
        ->assertJsonPath('data.0.name', 'Visible')
        ->assertJsonPath('meta.pagination.total', 1);
});

it('returns 404 for listings customers cannot see', function (string $state) {
    $app = CatalogApp::factory()->{$state}()->create();

    $this->getJson("/api/v1/apps/{$app->public_id}")->assertNotFound()->assertJsonPath('error.code', 'NOT_FOUND');
})->with(['draft', 'hidden']);

it('searches name, subtitle, publisher and category', function () {
    $category = AppCategory::factory()->create(['title' => 'Утилиты']);
    CatalogApp::factory()->create(['name' => 'Paper Scan', 'category_id' => $category->id]);
    CatalogApp::factory()->create(['name' => 'Orbit Mail', 'subtitle' => 'Почта, которая не отвлекает']);
    CatalogApp::factory()->create(['name' => 'Atlas', 'publisher_id' => AppPublisher::factory()->create(['name' => 'Atlas Maps'])->id]);

    $names = fn (string $q) => collect($this->getJson('/api/v1/apps?'.http_build_query(['q' => $q]))->json('data'))->pluck('name')->all();

    expect($names('paper'))->toBe(['Paper Scan'])
        ->and($names('ПОЧТА'))->toBe(['Orbit Mail'])
        ->and($names('atlas maps'))->toBe(['Atlas'])
        ->and($names('утилит'))->toBe(['Paper Scan'])
        ->and($names('%'))->toBe([]);
});

it('filters by category slug and paginates', function () {
    $games = AppCategory::factory()->create(['slug' => 'games']);
    CatalogApp::factory()->count(3)->create(['category_id' => $games->id]);
    CatalogApp::factory()->count(2)->create();

    $this->getJson('/api/v1/apps?category=games&per_page=2&page=2')
        ->assertOk()
        ->assertJsonCount(1, 'data')
        ->assertJsonPath('meta.pagination', ['page' => 2, 'per_page' => 2, 'total' => 3, 'last_page' => 2]);
});

it('returns the app page with its latest version', function () {
    $app = CatalogApp::factory()->create(['description' => 'Длинное описание']);
    AppVersion::factory()->for($app, 'app')->create(['version' => '1.0', 'released_at' => now()->subMonth()]);
    AppVersion::factory()->for($app, 'app')->create(['version' => '1.1', 'release_notes' => 'Исправления', 'released_at' => now()]);

    $this->getJson("/api/v1/apps/{$app->public_id}")
        ->assertOk()
        ->assertJsonPath('data.id', $app->public_id)
        ->assertJsonPath('data.description', 'Длинное описание')
        ->assertJsonPath('data.latest_version.version', '1.1')
        ->assertJsonPath('data.release_notes', 'Исправления')
        ->assertJsonPath('data.screenshots', []);
});

it('adds shelves, versions, downloads and the share link to the app page', function () {
    $category = AppCategory::factory()->create();
    $publisher = AppPublisher::factory()->create(['name' => 'Orbit Labs']);
    $app = CatalogApp::factory()->create(['name' => 'Orbit Mail', 'category_id' => $category->id, 'publisher_id' => $publisher->id]);
    AppVersion::factory()->create(['app_id' => $app->id, 'version' => '1.0', 'released_at' => now()->subMonth()]);
    AppVersion::factory()->create(['app_id' => $app->id, 'version' => '2.0', 'released_at' => now()->subDay()]);

    CatalogApp::factory()->create(['name' => 'Paper Scan', 'category_id' => $category->id]);
    CatalogApp::factory()->create(['name' => 'Orbit Notes', 'publisher_id' => $publisher->id]);
    CatalogApp::factory()->draft()->create(['name' => 'Draft', 'category_id' => $category->id, 'publisher_id' => $publisher->id]);
    CatalogApp::factory()->create(['name' => 'Private import', 'category_id' => $category->id, 'imported_by_user_id' => User::factory()->create()->id]);

    $this->getJson("/api/v1/apps/{$app->public_id}")->assertOk();
    // The second request is answered from the cache; the types must not change.
    $page = $this->getJson("/api/v1/apps/{$app->public_id}")->assertOk();

    expect($page->json('data.downloads'))->toBe(0)
        ->and($page->json('data.share_url'))->toBe($app->fresh()->seoUrl())
        ->and(array_column($page->json('data.versions'), 'version'))->toBe(['2.0', '1.0'])
        ->and(array_column($page->json('data.related'), 'name'))->toBe(['Paper Scan'])
        ->and(array_column($page->json('data.more_from_publisher'), 'name'))->toBe(['Orbit Notes'])
        ->and($page->json('data.related.0.install_state.status'))->not->toBeNull()
        // The existing page shape is untouched.
        ->and($page->json('data.name'))->toBe('Orbit Mail')
        ->and($page->json('data.id'))->toBe($app->public_id);
});

it('keeps a web-hidden listing unshareable and skips the unknown publisher shelf', function () {
    $publisher = AppPublisher::factory()->create(['name' => 'Разработчик не указан']);
    $app = CatalogApp::factory()->create(['publisher_id' => $publisher->id, 'web_hidden' => true]);
    CatalogApp::factory()->create(['publisher_id' => $publisher->id]);

    $this->getJson("/api/v1/apps/{$app->public_id}")
        ->assertOk()
        ->assertJsonPath('data.share_url', null)
        ->assertJsonPath('data.more_from_publisher', []);
});

it('lists versions newest first', function () {
    $app = CatalogApp::factory()->create();
    AppVersion::factory()->for($app, 'app')->create(['version' => '1.0', 'released_at' => now()->subYear()]);
    AppVersion::factory()->for($app, 'app')->create(['version' => '2.0', 'released_at' => now()]);

    $this->getJson("/api/v1/apps/{$app->public_id}/versions")
        ->assertOk()
        ->assertJsonPath('data.0.version', '2.0')
        ->assertJsonPath('data.1.version', '1.0');
});

it('builds the feed from featured, recently updated and category sections', function () {
    $featured = CatalogApp::factory()->featured(1)->create();
    // Two versions: the second is an update, so the app is "recently updated".
    AppVersion::factory()->for($featured, 'app')->count(2)->create();
    CatalogApp::factory()->draft()->featured(2)->create();

    $feed = $this->getJson('/api/v1/storefront/feed')->assertOk()->json('data.sections');

    // No installations yet, so the download rankings are left out rather than invented.
    expect(collect($feed)->pluck('id')->all())->toBe(['featured', 'recently_updated', 'new', 'categories'])
        ->and($feed[0]['apps'])->toHaveCount(1)
        ->and($feed[0]['apps'][0]['id'])->toBe($featured->public_id)
        ->and($feed[1]['apps'][0]['id'])->toBe($featured->public_id)
        ->and($feed[2]['apps'][0]['id'])->toBe($featured->public_id)
        ->and($feed[3]['categories'][0]['app_count'])->toBe(1);
});

it('ranks by real downloads and splits games from apps', function () {
    $games = AppCategory::factory()->create(['kind' => 'GAMES', 'title' => 'Игры']);
    $racer = CatalogApp::factory()->create(['category_id' => $games->id, 'name' => 'Racer']);
    $puzzle = CatalogApp::factory()->create(['category_id' => $games->id, 'name' => 'Puzzle']);
    $notes = CatalogApp::factory()->create(['name' => 'Notes']);

    $deliver = function (CatalogApp $app, int $times, int $daysAgo, string $status = 'DELIVERED') {
        $artifact = AppArtifact::factory()->for($app, 'app')->status(ArtifactStatus::Published)->create();
        for ($i = 0; $i < $times; $i++) {
            Installation::create([
                'user_id' => User::factory()->create()->id, 'device_id' => Device::factory()->create()->id,
                'app_id' => $app->id, 'artifact_id' => $artifact->id, 'status' => $status, 'delivered_at' => now()->subDays($daysAgo),
            ]);
        }
    };
    $deliver($racer, 3, 30, 'EXPIRED');   // popular, but not recently; an update expired these installs
    $deliver($puzzle, 1, 1);   // fewer, but this week
    $deliver($notes, 5, 1);

    $sections = collect($this->getJson('/api/v1/storefront/feed?kind=games')->assertOk()->json('data.sections'))->keyBy('id');

    expect($sections['most_downloaded']['title'])->toBe('Самые скачиваемые игры')
        ->and(collect($sections['most_downloaded']['apps'])->pluck('name')->all())->toBe(['Racer', 'Puzzle'])
        // Both games lead "most downloaded", so "trending" has nothing new to show.
        ->and($sections->has('trending'))->toBeFalse()
        ->and($sections->has('russian'))->toBeFalse()
        ->and(collect($sections['categories']['categories'])->pluck('kind')->unique()->all())->toBe(['GAMES']);

    expect(collect($this->getJson('/api/v1/apps?kind=games')->assertOk()->json('data'))->pluck('name')->all())->toBe(['Racer', 'Puzzle']);
    $this->getJson('/api/v1/apps?kind=apps')->assertOk()->assertJsonPath('data.0.name', 'Notes')->assertJsonPath('data.0.category.kind', 'APPS');
    $this->getJson('/api/v1/apps?kind=games&sort=new')->assertOk()->assertJsonPath('data.0.name', 'Puzzle');
    expect(collect($this->getJson('/api/v1/apps?sort=name')->assertOk()->json('data'))->pluck('name')->all())->toBe(['Notes', 'Puzzle', 'Racer']);
});

it('ranks every list on its own and shows Russian apps as a list', function () {
    $russian = AppCategory::factory()->create(['slug' => 'russkie-prilozheniya', 'title' => 'Русские приложения']);
    $older = CatalogApp::factory()->create(['name' => 'Older', 'created_at' => now()->subDay()]);
    AppVersion::factory()->for($older, 'app')->count(2)->create();
    AppVersion::factory()->for(CatalogApp::factory()->create(['name' => 'Newer']), 'app')->create();
    CatalogApp::factory()->create(['name' => 'Bank', 'category_id' => $russian->id, 'created_at' => now()->subDays(2)]);

    $sections = collect($this->getJson('/api/v1/storefront/feed')->assertOk()->json('data.sections'))->keyBy('id');

    expect(collect($sections['recently_updated']['apps'])->pluck('name')->all())->toBe(['Older'])
        ->and(collect($sections['new']['apps'])->pluck('name')->all())->toBe(['Newer', 'Older', 'Bank'])
        ->and($sections['russian']['title'])->toBe('Русские приложения')
        ->and(collect($sections['russian']['apps'])->pluck('name')->all())->toBe(['Bank']);
});

it('lists as updated only apps that received a new version, newest arrival first', function () {
    $fresh = CatalogApp::factory()->create(['name' => 'Fresh listing']);
    AppVersion::factory()->for($fresh, 'app')->create(['created_at' => now()]);
    $old = CatalogApp::factory()->create(['name' => 'Old app', 'created_at' => now()->subDays(40)]);
    AppVersion::factory()->for($old, 'app')->create(['created_at' => now()->subDays(40), 'released_at' => now()->subDays(40)]);
    // The vendor dated this release long ago, but it reached the store today.
    AppVersion::factory()->for($old, 'app')->create(['version' => '2.0', 'created_at' => now()->subHour(), 'released_at' => now()->subDays(20)]);
    $older = CatalogApp::factory()->create(['name' => 'Older app', 'created_at' => now()->subDays(60)]);
    AppVersion::factory()->for($older, 'app')->count(2)->sequence(['created_at' => now()->subDays(60)], ['created_at' => now()->subDays(3), 'released_at' => now()->subDays(3)])->create();

    $updated = $this->getJson('/api/v1/apps?sort=updated')->assertOk();
    expect(collect($updated->json('data'))->pluck('name')->all())->toBe(['Old app', 'Older app'])
        ->and($updated->json('meta.total') ?? count($updated->json('data')))->toBe(2)
        ->and($updated->json('data.0.latest_version.version'))->toBe('2.0')
        ->and($updated->json('data.0.latest_version.published_at'))->not->toBeNull()
        ->and($updated->json('data.0.added_at'))->not->toBeNull();

    $sections = collect($this->getJson('/api/v1/storefront/feed')->assertOk()->json('data.sections'))->keyBy('id');
    expect(collect($sections['recently_updated']['apps'])->pluck('name')->all())->toBe(['Old app', 'Older app']);
});

it('checks the customer\'s access once per list, not once per app', function () {
    $user = subscribedCustomer();
    Sanctum::actingAs($user);
    foreach (CatalogApp::factory()->count(12)->create() as $app) {
        AppArtifact::factory()->for($app, 'app')->status(ArtifactStatus::Published)->create();
    }

    $subscriptionQueries = 0;
    \Illuminate\Support\Facades\DB::listen(function ($query) use (&$subscriptionQueries) {
        $subscriptionQueries += str_contains($query->sql, 'from `subscriptions`') || str_contains($query->sql, 'from "subscriptions"') ? 1 : 0;
    });
    $this->getJson('/api/v1/apps')->assertOk()->assertJsonCount(12, 'data')
        ->assertJsonPath('data.11.install_state.reason', 'DEVICE_NOT_ELIGIBLE');

    expect($subscriptionQueries)->toBeLessThanOrEqual(1);
});

it('omits empty feed sections', function () {
    $this->getJson('/api/v1/storefront/feed')->assertOk()->assertJsonPath('data.sections', []);
});

describe('install_state', function () {
    it('is unavailable while no artifact is published', function () {
        $app = CatalogApp::factory()->create();
        AppArtifact::factory()->for($app, 'app')->status(ArtifactStatus::Ready)->create();

        $this->getJson("/api/v1/apps/{$app->public_id}")
            ->assertJsonPath('data.install_state', [
                'status' => 'unavailable',
                'reason' => 'ARTIFACT_NOT_INSTALLABLE',
                'progress' => null,
                'installation_id' => null,
            ]);
    });

    it('asks guests to sign in once an artifact is published', function () {
        $app = CatalogApp::factory()->create();
        AppArtifact::factory()->for($app, 'app')->status(ArtifactStatus::Published)->create(['size_bytes' => 1234]);
        AppVersion::factory()->for($app, 'app')->create();

        $this->getJson("/api/v1/apps/{$app->public_id}")
            ->assertJsonPath('data.install_state.status', 'not_eligible')
            ->assertJsonPath('data.install_state.reason', 'UNAUTHENTICATED')
            ->assertJsonPath('data.latest_version.size_bytes', 1234);
    });

    it('offers renewal instead of an install to a user whose subscription has ended', function () {
        $user = subscribedCustomer();
        $user->subscriptions()->update(['ends_at' => now()->subMinute()]);
        Sanctum::actingAs($user);
        $app = CatalogApp::factory()->create();
        AppArtifact::factory()->for($app, 'app')->status(ArtifactStatus::Published)->create();

        $this->getJson('/api/v1/apps')
            ->assertJsonPath('data.0.install_state.status', 'not_eligible')
            ->assertJsonPath('data.0.install_state.reason', 'SUBSCRIPTION_REQUIRED');
    });

    it('never reports a signed-in user as installable before device registration exists', function () {
        Sanctum::actingAs(subscribedCustomer());
        $app = CatalogApp::factory()->create();
        AppArtifact::factory()->for($app, 'app')->status(ArtifactStatus::Published)->create();

        $this->getJson('/api/v1/apps')
            ->assertJsonPath('data.0.install_state.status', 'not_eligible')
            ->assertJsonPath('data.0.install_state.reason', 'DEVICE_NOT_ELIGIBLE');
    });
});

it('reports the signed-out storefront status', function () {
    $this->getJson('/api/v1/storefront/status')
        ->assertOk()
        ->assertJsonPath('data.stage', 'signed_out')
        ->assertJsonPath('data.next_action', 'sign_in');
});

it('asks the app to refresh an expired token instead of treating it as a guest', function () {
    CatalogApp::factory()->create();
    $user = subscribedCustomer();
    $token = $user->createToken('ios', ['*'], now()->addMinutes(15));

    // Valid token: the caller is known.
    $this->withToken($token->plainTextToken)->getJson('/api/v1/storefront/feed')->assertOk();
    forgetGuards();

    // Expired or revoked: 401, so the native app runs /auth/refresh and retries.
    $this->travel(16)->minutes();
    $this->withToken($token->plainTextToken)->getJson('/api/v1/storefront/feed')
        ->assertUnauthorized()->assertJsonPath('error.code', 'UNAUTHENTICATED');
    forgetGuards();
    $this->withToken('garbage|token')->getJson('/api/v1/apps')->assertUnauthorized();
    forgetGuards();

    // No token at all is still a guest.
    $this->withoutToken();
    $this->getJson('/api/v1/storefront/feed')->assertOk();
    $this->getJson('/api/v1/apps')->assertOk();
});
