<?php

use App\Enums\AppleDeviceStatus;
use App\Enums\ArtifactStatus;
use App\Enums\DeviceRegistrationStatus;
use App\Enums\InstallationStatus;
use App\Enums\SubscriptionStatus;
use App\Models\AppArtifact;
use App\Models\AppClone;
use App\Models\CatalogApp;
use App\Models\Device;
use App\Models\DeviceRegistration;
use App\Models\Installation;
use App\Models\MembershipYear;
use App\Models\Subscription;
use App\Services\Apple\AppleDevice;
use App\Services\Signing\CompatShim;
use App\Services\Signing\SigningService;
use Illuminate\Http\UploadedFile;
use Illuminate\Support\Facades\Queue;
use Illuminate\Support\Facades\Storage;
use Laravel\Sanctum\Sanctum;
use Tests\Support\OpenApiContract;
use Tests\Support\ScriptedApple;

/** A PNG made by hand, so a huge or incompressible picture can be had without GD allocating it. */
function pngBytes(int $width, int $height, bool $random = false, int $bitDepth = 8): string
{
    $rowBytes = (int) ceil($width * $bitDepth / 8);
    $chunk = fn (string $type, string $data) => pack('N', strlen($data)).$type.$data.pack('N', crc32($type.$data));
    $deflate = deflate_init(ZLIB_ENCODING_DEFLATE);
    $compressed = '';
    for ($y = 0; $y < $height; $y++) {
        $row = "\0".($random ? random_bytes($rowBytes) : str_repeat("\0", $rowBytes));
        $compressed .= deflate_add($deflate, $row, ZLIB_NO_FLUSH);
    }
    $compressed .= deflate_add($deflate, '', ZLIB_FINISH);

    return "\x89PNG\r\n\x1a\n".$chunk('IHDR', pack('NNCCCCC', $width, $height, $bitDepth, 0, 0, 0, 0)).$chunk('IDAT', $compressed).$chunk('IEND', '');
}

beforeEach(function () {
    Queue::fake();
    Storage::fake('artifacts');
    Storage::fake('public');
    config(['storefront.clones.enabled' => true, 'storefront.clones.devices' => []]);
    $this->apple = ScriptedApple::install();
    $this->team = connectFakeAppleTeam();
    approveTeamFor('com.ruappstore.vk', $this->team);

    $this->shimFile = tempnam(sys_get_temp_dir(), 'shim');
    file_put_contents($this->shimFile, 'SHIM-BYTES');
    config(['storefront.signing.compat_shim.enabled' => true, 'storefront.signing.compat_shim.path' => $this->shimFile]);

    $this->catalogApp = CatalogApp::factory()->create(['bundle_identifier' => 'com.ruappstore.vk', 'name' => 'VK', 'visibility' => 'PUBLISHED']);
    AppArtifact::factory()->for($this->catalogApp, 'app')->create([
        'status' => ArtifactStatus::Published,
        'bundle_identifier' => 'com.ruappstore.vk',
        'version' => '1.0.0',
        'build_number' => '42',
        'inspection' => ['entitlements' => [], 'bundle' => ['path' => 'Payload/VK.app'], 'nested_bundles' => []],
    ]);

    $this->user = subscribedCustomer();
    $this->device = Device::factory()->create(['user_id' => $this->user->id]);
    Subscription::create([
        'user_id' => $this->user->id, 'device_id' => $this->device->id, 'plan' => 'standard',
        'status' => SubscriptionStatus::Active, 'starts_at' => now()->subMinute(), 'ends_at' => now()->addYear(),
    ]);
    $year = MembershipYear::query()->firstOrCreate(['apple_team_id' => $this->team->id], ['starts_at' => now()->subDay(), 'ends_at' => now()->addYear()]);
    DeviceRegistration::create([
        'device_id' => $this->device->id, 'apple_team_id' => $this->team->id, 'membership_year_id' => $year->id, 'udid_hash' => $this->device->udid_hash,
        'device_family' => 'IPHONE', 'status' => DeviceRegistrationStatus::Eligible,
    ])->forceFill(['apple_device_id' => 'APPLE-DEV1'])->save();
    $udid = (string) $this->device->udid_encrypted;
    $this->apple->known[$udid] = new AppleDevice('APPLE-DEV1', $udid, AppleDeviceStatus::Enabled);

    // The app is on the phone already: a clone needs the original (and its shim) there first.
    $this->installOriginal = fn () => Installation::create([
        'user_id' => $this->user->id, 'device_id' => $this->device->id, 'app_id' => $this->catalogApp->id,
        'artifact_id' => $this->catalogApp->publishedArtifact->id,
    ])->forceFill(['status' => InstallationStatus::Delivered, 'delivered_at' => now()])->save();
    ($this->installOriginal)();

    // Another phone of the same user that is not the current one (the current device is the latest enrolled).
    $this->otherDevice = function (): Device {
        $other = Device::factory()->create(['user_id' => $this->user->id]);
        $other->forceFill(['udid_hash' => null])->save();

        return $other;
    };

    $this->url = "/api/v1/apps/{$this->catalogApp->public_id}/clones";
    $this->icon = fn (int $w = 512, ?int $h = null, string $ext = 'png') => UploadedFile::fake()->image("icon.{$ext}", $w, $h ?? $w);
    Sanctum::actingAs($this->user);
});

afterEach(fn () => @unlink($this->shimFile));

it('refuses clones while the feature is off, except on listed devices', function () {
    config(['storefront.clones.enabled' => false]);
    $this->getJson($this->url)->assertNotFound()->assertJsonPath('error.code', 'CLONES_DISABLED');
    $this->postJson($this->url, ['display_name' => 'VK 2'])->assertNotFound()->assertJsonPath('error.code', 'CLONES_DISABLED');
    expect(AppClone::query()->count())->toBe(0);

    config(['storefront.clones.devices' => ['01jsomeotherdevice000000000a']]);
    $this->getJson($this->url)->assertNotFound()->assertJsonPath('error.code', 'CLONES_DISABLED');

    config(['storefront.clones.devices' => [strtoupper($this->device->public_id)]]);
    $this->getJson($this->url)->assertOk();
    $this->postJson($this->url, ['display_name' => 'VK 2'])->assertStatus(202);
});

it('refuses clones without access', function () {
    $this->user->subscriptions()->update(['ends_at' => now()->subMinute()]);
    $this->device->subscriptions()->update(['ends_at' => now()->subMinute()]);

    $prepare = $this->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")->assertForbidden()->json('error.code');
    expect($prepare)->toBe('SUBSCRIPTION_REQUIRED');

    $this->postJson($this->url, ['display_name' => 'VK 2'])->assertForbidden()->assertJsonPath('error.code', $prepare);
    expect(AppClone::query()->count())->toBe(0);
});

it('creates clone 2 named "<App> 2" and starts an installation', function () {
    $response = $this->postJson($this->url, ['display_name' => 'VK 2'])->assertStatus(202);

    $response->assertJsonPath('data.clone.number', 2)
        ->assertJsonPath('data.clone.display_name', 'VK 2')
        ->assertJsonPath('data.clone.icon_url', null)
        ->assertJsonPath('data.clone.install_state.status', 'preparing')
        ->assertJsonPath('data.installation.status', 'PREPARING')
        ->assertJsonPath('data.installation.clone.id', $response->json('data.clone.id'))
        ->assertJsonPath('data.installation.clone.number', 2)
        ->assertJsonPath('data.installation.clone.display_name', 'VK 2')
        ->assertJsonPath('data.installation.app.name', 'VK');

    $clone = AppClone::query()->sole();
    expect($clone->public_id)->toBe($response->json('data.clone.id'))
        ->and($clone->device_id)->toBe($this->device->id)
        ->and($clone->icon_sha256)->toBeNull()
        ->and(Installation::query()->where('app_clone_id', $clone->id)->count())->toBe(1);

    // The next one is 3; the name defaults to "<App> <number>" when none is sent, and is trimmed and bounded when sent.
    $this->postJson($this->url, [])->assertStatus(202)->assertJsonPath('data.clone.number', 3)->assertJsonPath('data.clone.display_name', 'VK 3');
    $this->postJson($this->url, ['display_name' => '  Рабочий VK  '])->assertStatus(202)->assertJsonPath('data.clone.display_name', 'Рабочий VK');
    $this->postJson($this->url, ['display_name' => '   '])->assertStatus(422)->assertJsonPath('error.code', 'VALIDATION_FAILED');
    $this->postJson($this->url, ['display_name' => str_repeat('я', 31)])->assertStatus(422);
    $this->postJson($this->url, ['display_name' => str_repeat('я', 30)])->assertStatus(202);
    expect(AppClone::query()->count())->toBe(4);
});

it('keeps emoji with a zero-width joiner in a name and strips only control characters', function () {
    $this->postJson($this->url, ['display_name' => "👩\u{200D}💻 VK"])->assertStatus(202)->assertJsonPath('data.clone.display_name', "👩\u{200D}💻 VK");
    // C0 and C1 controls (\p{Cc}) go, as the runner refuses them.
    $this->postJson($this->url, ['display_name' => "VK\u{0007}\u{0085} 3"])->assertStatus(202)->assertJsonPath('data.clone.display_name', 'VK 3');
});

it('names a default clone within the length limit for a long app name', function () {
    $this->catalogApp->forceFill(['name' => str_repeat('Z', 40)])->save();

    $name = $this->postJson($this->url, [])->assertStatus(202)->json('data.clone.display_name');

    expect(mb_strlen($name))->toBe(30)->and($name)->toEndWith(' 2');
});

it('stores a valid icon content-addressed and serves its 180 px copy', function () {
    $response = $this->postJson($this->url, ['display_name' => 'VK 2', 'icon' => ($this->icon)(1024)])->assertStatus(202);

    $clone = AppClone::query()->sole();
    expect($clone->icon_sha256)->toMatch('/^[0-9a-f]{64}$/')
        ->and($clone->icon_path)->toBe("clones/{$clone->public_id}/{$clone->icon_sha256}");
    foreach (SigningService::CLONE_ICON_NAMES as $name) {
        Storage::disk('artifacts')->assertExists("{$clone->icon_path}/{$name}");
    }
    $sizes = fn (string $name) => getimagesizefromstring(Storage::disk('artifacts')->get("{$clone->icon_path}/{$name}"));
    expect($sizes('RuStoreIcon60x60@2x.png')[0])->toBe(120)
        ->and($sizes('RuStoreIcon60x60@3x.png')[0])->toBe(180)
        ->and($sizes('RuStoreIcon76x76@2x~ipad.png')[0])->toBe(152)
        ->and($sizes('RuStoreIcon83.5x83.5@2x~ipad.png')[0])->toBe(167)
        ->and($sizes('RuStoreIcon60x60@3x.png')[2])->toBe(IMAGETYPE_PNG);

    // The URL the app loads is a real file.
    $url = $response->json('data.clone.icon_url');
    expect($url)->toBeString()->toEndWith("/storage/clones/{$clone->public_id}/{$clone->icon_sha256}.png");
    Storage::disk('public')->assertExists("clones/{$clone->public_id}/{$clone->icon_sha256}.png");
    $response->assertJsonPath('data.installation.clone.icon_url', $url);

    // A JPEG works too.
    $this->postJson($this->url, ['display_name' => 'VK 3', 'icon' => ($this->icon)(300, 300, 'jpg')])->assertStatus(202);
});

it('rejects a non-square or tiny icon', function () {
    $this->postJson($this->url, ['display_name' => 'VK 2', 'icon' => ($this->icon)(512, 300)])->assertStatus(422)->assertJsonPath('error.code', 'VALIDATION_FAILED')->assertJsonStructure(['error' => ['details' => ['fields' => ['icon']]]]);
    $this->postJson($this->url, ['display_name' => 'VK 2', 'icon' => ($this->icon)(100)])->assertStatus(422)->assertJsonStructure(['error' => ['details' => ['fields' => ['icon']]]]);
    $this->postJson($this->url, ['display_name' => 'VK 2', 'icon' => UploadedFile::fake()->create('icon.pdf', 10, 'application/pdf')])->assertStatus(422);

    // A valid square PNG over 5 MB (random pixels do not compress) hits the size limit, not the dimension ones.
    $big = UploadedFile::fake()->createWithContent('big.png', pngBytes(2600, 2600, random: true));
    expect($big->getSize())->toBeGreaterThan(5 * 1024 * 1024);
    $this->postJson($this->url, ['display_name' => 'VK 2', 'icon' => $big])->assertStatus(422)->assertJsonPath('error.details.fields.icon.0', 'Файл больше 5 МБ.');

    // Nothing was made for a refused request.
    expect(AppClone::withTrashed()->count())->toBe(0)->and(Installation::query()->whereNotNull('app_clone_id')->count())->toBe(0);
});

it('refuses a small file of a huge picture before decoding it', function () {
    // 16384 x 16384 would take about 1 GB to decode, yet this 1-bit PNG is a few dozen KB.
    $bomb = UploadedFile::fake()->createWithContent('bomb.png', pngBytes(16384, 16384, bitDepth: 1));
    expect($bomb->getSize())->toBeLessThan(5 * 1024 * 1024);

    $this->postJson($this->url, ['display_name' => 'VK 2', 'icon' => $bomb])->assertStatus(422)
        ->assertJsonPath('error.code', 'VALIDATION_FAILED')
        ->assertJsonPath('error.details.fields.icon.0', 'Иконка слишком большая: нужно не больше 4096 px по стороне.');
    // The limit itself still works.
    $this->postJson($this->url, ['display_name' => 'VK 2', 'icon' => UploadedFile::fake()->createWithContent('edge.png', pngBytes(4097, 4097, bitDepth: 1))])->assertStatus(422);
    $this->postJson($this->url, ['display_name' => 'VK 2', 'icon' => UploadedFile::fake()->createWithContent('ok.png', pngBytes(4096, 4096, bitDepth: 1))])->assertStatus(202);

    expect(AppClone::withTrashed()->count())->toBe(1);
});

it('lists only this device\'s clones', function () {
    $mine = AppClone::factory()->create(['user_id' => $this->user->id, 'device_id' => $this->device->id, 'app_id' => $this->catalogApp->id, 'number' => 2, 'display_name' => 'VK Work']);
    $second = AppClone::factory()->create(['user_id' => $this->user->id, 'device_id' => $this->device->id, 'app_id' => $this->catalogApp->id, 'number' => 3, 'display_name' => 'VK Home']);
    $gone = AppClone::factory()->create(['user_id' => $this->user->id, 'device_id' => $this->device->id, 'app_id' => $this->catalogApp->id, 'number' => 4]);
    $gone->delete();
    $otherDevice = ($this->otherDevice)();
    AppClone::factory()->create(['user_id' => $this->user->id, 'device_id' => $otherDevice->id, 'app_id' => $this->catalogApp->id, 'number' => 2]);
    AppClone::factory()->create(['user_id' => $this->user->id, 'device_id' => $this->device->id, 'app_id' => CatalogApp::factory()->create(['visibility' => 'PUBLISHED'])->id, 'number' => 2]);

    $this->getJson($this->url)->assertOk()
        ->assertJsonCount(2, 'data')
        ->assertJsonPath('data.0.id', $mine->public_id)
        ->assertJsonPath('data.0.number', 2)
        ->assertJsonPath('data.0.display_name', 'VK Work')
        ->assertJsonPath('data.0.install_state.status', 'get')
        ->assertJsonPath('data.1.id', $second->public_id)
        ->assertJsonStructure(['data' => [['id', 'number', 'display_name', 'icon_url', 'install_state' => ['status', 'reason', 'progress', 'installation_id']]]]);

    $this->getJson('/api/v1/apps/01j0000000000000000000000z/clones')->assertNotFound();
});

it('requires the app to be installed on this device first', function () {
    Installation::query()->delete();
    $this->postJson($this->url, ['display_name' => 'VK 2'])->assertStatus(409)->assertJsonPath('error.code', 'APP_NOT_INSTALLED');

    // An attempt that never finished is not an install.
    ($this->installOriginal)();
    Installation::query()->update(['status' => InstallationStatus::ReadyToInstall->value, 'delivered_at' => null]);
    $this->postJson($this->url, ['display_name' => 'VK 2'])->assertStatus(409)->assertJsonPath('error.code', 'APP_NOT_INSTALLED');

    // One that was delivered to another phone is not either.
    Installation::query()->update(['status' => InstallationStatus::Delivered->value, 'device_id' => ($this->otherDevice)()->id]);
    $this->postJson($this->url, ['display_name' => 'VK 2'])->assertStatus(409)->assertJsonPath('error.code', 'APP_NOT_INSTALLED');
    expect(AppClone::withTrashed()->count())->toBe(0);
});

it('refuses the storefront app and apps the shim cannot clone', function () {
    $storefront = CatalogApp::factory()->create(['is_storefront' => true, 'visibility' => 'PUBLISHED']);
    $this->postJson("/api/v1/apps/{$storefront->public_id}/clones", ['display_name' => 'Store 2'])->assertStatus(409)->assertJsonPath('error.code', 'CLONE_UNSUPPORTED');

    config(['storefront.signing.compat_shim.skip_bundle_ids' => ['com.ruappstore.*']]);
    $this->postJson($this->url, ['display_name' => 'VK 2'])->assertStatus(409)->assertJsonPath('error.code', 'CLONE_UNSUPPORTED');

    expect(AppClone::withTrashed()->count())->toBe(0);
});

it('leaves no clone behind when the install cannot be prepared', function () {
    // The device is not eligible any more (prepare refuses after the clone row would exist).
    DeviceRegistration::query()->update(['status' => DeviceRegistrationStatus::QuotaBlocked]);

    $this->postJson($this->url, ['display_name' => 'VK 2', 'icon' => ($this->icon)(400)])->assertStatus(409);

    expect(AppClone::withTrashed()->count())->toBe(0)->and(Storage::disk('artifacts')->allFiles())->toBe([])->and(Storage::disk('public')->allFiles())->toBe([]);

    // The number was not burnt.
    DeviceRegistration::query()->update(['status' => DeviceRegistrationStatus::Eligible]);
    $this->postJson($this->url, ['display_name' => 'VK 2'])->assertStatus(202)->assertJsonPath('data.clone.number', 2);
});

it('renames a clone, changes its icon and resets it', function () {
    $clone = AppClone::factory()->create(['user_id' => $this->user->id, 'device_id' => $this->device->id, 'app_id' => $this->catalogApp->id, 'number' => 2, 'display_name' => 'VK Work']);
    $url = "/api/v1/clones/{$clone->public_id}";

    $this->patchJson($url, ['display_name' => ' Личный '])->assertOk()->assertJsonPath('data.display_name', 'Личный')->assertJsonPath('data.icon_url', null);
    $this->patchJson($url, ['display_name' => ''])->assertStatus(422);
    $this->patchJson($url, ['display_name' => str_repeat('x', 31)])->assertStatus(422);
    expect($clone->refresh()->display_name)->toBe('Личный');

    // Multipart bodies are not parsed by PHP for PATCH, so the app sends POST with _method=PATCH.
    $first = $this->post($url, ['_method' => 'PATCH', 'icon' => ($this->icon)(400)], ['Accept' => 'application/json'])->assertOk();
    $firstSha = $clone->refresh()->icon_sha256;
    expect($firstSha)->not->toBeNull()->and($first->json('data.icon_url'))->toContain($firstSha)->and($clone->display_name)->toBe('Личный');

    $this->post($url, ['_method' => 'PATCH', 'icon' => ($this->icon)(300, 200)], ['Accept' => 'application/json'])->assertStatus(422);
    expect($clone->refresh()->icon_sha256)->toBe($firstSha);

    // A different picture gets its own directory; the first one's files stay for builds already made with it.
    $image = imagecreatetruecolor(400, 400);
    imagefill($image, 0, 0, (int) imagecolorallocate($image, 200, 10, 10));
    ob_start();
    imagepng($image);
    $red = UploadedFile::fake()->createWithContent('red.png', (string) ob_get_clean());
    $this->post($url, ['_method' => 'PATCH', 'icon' => $red], ['Accept' => 'application/json'])->assertOk();
    $secondSha = $clone->refresh()->icon_sha256;
    expect($secondSha)->not->toBe($firstSha);
    Storage::disk('artifacts')->assertExists("clones/{$clone->public_id}/{$firstSha}/RuStoreIcon60x60@3x.png");
    Storage::disk('public')->assertMissing("clones/{$clone->public_id}/{$firstSha}.png");
    Storage::disk('public')->assertExists("clones/{$clone->public_id}/{$secondSha}.png");

    $this->patchJson($url, ['reset_icon' => true])->assertOk()->assertJsonPath('data.icon_url', null);
    expect($clone->refresh())->icon_sha256->toBeNull()->icon_path->toBeNull();
    Storage::disk('public')->assertMissing("clones/{$clone->public_id}/{$secondSha}.png");
});

it('does not let another device or user touch a clone', function () {
    $otherDevice = ($this->otherDevice)();
    $foreign = AppClone::factory()->create(['user_id' => $this->user->id, 'device_id' => $otherDevice->id, 'app_id' => $this->catalogApp->id, 'number' => 2]);
    $stranger = AppClone::factory()->create(['app_id' => $this->catalogApp->id, 'number' => 2]);

    foreach ([$foreign, $stranger] as $other) {
        $this->patchJson("/api/v1/clones/{$other->public_id}", ['display_name' => 'Mine'])->assertNotFound();
        $this->deleteJson("/api/v1/clones/{$other->public_id}")->assertNotFound();
        $this->postJson("/api/v1/clones/{$other->public_id}/prepare")->assertNotFound();
    }
    expect($foreign->refresh()->display_name)->not->toBe('Mine')->and($foreign->trashed())->toBeFalse();
});

it('deletes a clone without reusing its number', function () {
    $this->postJson($this->url, ['display_name' => 'VK 2', 'icon' => ($this->icon)(300)])->assertStatus(202);
    $clone = AppClone::query()->sole();

    $this->deleteJson("/api/v1/clones/{$clone->public_id}")->assertNoContent();

    expect(AppClone::query()->count())->toBe(0)->and(AppClone::withTrashed()->count())->toBe(1);
    Storage::disk('public')->assertMissing("clones/{$clone->public_id}/{$clone->icon_sha256}.png");
    $this->getJson($this->url)->assertOk()->assertJsonCount(0, 'data');
    $this->deleteJson("/api/v1/clones/{$clone->public_id}")->assertNotFound();
    $this->postJson("/api/v1/clones/{$clone->public_id}/prepare")->assertNotFound();
    $this->postJson($this->url, ['display_name' => 'VK again'])->assertStatus(202)->assertJsonPath('data.clone.number', 3);
});

it('prepares a clone and keeps it apart from the original', function () {
    $clone = AppClone::factory()->create(['user_id' => $this->user->id, 'device_id' => $this->device->id, 'app_id' => $this->catalogApp->id, 'number' => 2, 'display_name' => 'VK Work']);

    $first = $this->postJson("/api/v1/clones/{$clone->public_id}/prepare")->assertStatus(202)
        ->assertJsonPath('data.status', 'PREPARING')
        ->assertJsonPath('data.clone.id', $clone->public_id)
        ->assertJsonPath('data.clone.display_name', 'VK Work')
        ->json('data.id');

    // Asking again resumes the same attempt.
    $this->postJson("/api/v1/clones/{$clone->public_id}/prepare")->assertStatus(202)->assertJsonPath('data.id', $first);
    expect(Installation::query()->where('app_clone_id', $clone->id)->count())->toBe(1);

    $this->getJson("/api/v1/installations/{$first}")->assertOk()->assertJsonPath('data.clone.number', 2);
    $this->getJson($this->url)->assertOk()->assertJsonPath('data.0.install_state.status', 'preparing')->assertJsonPath('data.0.install_state.installation_id', $first);
});

it('prepares a clone with the same errors as the app, and not for an expired subscription', function () {
    $clone = AppClone::factory()->create(['user_id' => $this->user->id, 'device_id' => $this->device->id, 'app_id' => $this->catalogApp->id, 'number' => 2]);
    $this->user->subscriptions()->update(['ends_at' => now()->subMinute()]);
    $this->device->subscriptions()->update(['ends_at' => now()->subMinute()]);

    $this->postJson("/api/v1/clones/{$clone->public_id}/prepare")->assertForbidden()->assertJsonPath('error.code', 'SUBSCRIPTION_REQUIRED');
});

it('keeps the original\'s installation JSON as it was, with clone null', function () {
    $installation = Installation::query()->sole();

    $this->getJson("/api/v1/installations/{$installation->public_id}")->assertOk()
        ->assertJsonPath('data.clone', null)
        ->assertJsonPath('data.app.name', 'VK')
        ->assertJsonStructure(['data' => ['id', 'status', 'status_reason', 'app' => ['id', 'name', 'icon_url'], 'version', 'build_number', 'preparation', 'delivered_at', 'created_at', 'updated_at']]);
});

it('shows clones_enabled on the app page for the calling device', function () {
    $url = "/api/v1/apps/{$this->catalogApp->public_id}";

    $this->getJson($url)->assertOk()->assertJsonPath('data.clones_enabled', true);

    config(['storefront.clones.enabled' => false]);
    $this->getJson($url)->assertOk()->assertJsonPath('data.clones_enabled', false);

    config(['storefront.clones.devices' => [$this->device->public_id]]);
    $this->getJson($url)->assertOk()->assertJsonPath('data.clones_enabled', true);

    // Signed out there is no device: only the global switch counts.
    forgetGuards();
    $this->getJson($url)->assertOk()->assertJsonPath('data.clones_enabled', false);
    config(['storefront.clones.enabled' => true]);
    $this->getJson($url)->assertOk()->assertJsonPath('data.clones_enabled', true);
});

it('shows clones_enabled false for apps that cannot be cloned', function () {
    $storefront = CatalogApp::factory()->create(['is_storefront' => true, 'visibility' => 'PUBLISHED']);
    AppArtifact::factory()->for($storefront, 'app')->create(['status' => ArtifactStatus::Published]);
    $this->getJson("/api/v1/apps/{$storefront->public_id}")->assertOk()->assertJsonPath('data.clones_enabled', false);

    $this->getJson("/api/v1/apps/{$this->catalogApp->public_id}")->assertOk()->assertJsonPath('data.clones_enabled', true);
    config(['storefront.signing.compat_shim.skip_bundle_ids' => ['com.ruappstore.*']]);
    $this->getJson("/api/v1/apps/{$this->catalogApp->public_id}")->assertOk()->assertJsonPath('data.clones_enabled', false);
});

it('does no clone work on the app page while clones are off', function () {
    config(['storefront.clones.enabled' => false, 'storefront.clones.devices' => []]);
    $this->partialMock(CompatShim::class, fn ($mock) => $mock->shouldNotReceive('cloneUnsupportedReason'));

    $this->getJson("/api/v1/apps/{$this->catalogApp->public_id}")->assertOk()->assertJsonPath('data.clones_enabled', false);
});

it('shows clones_enabled false for sideload-bypass and plain as-is apps', function () {
    $url = "/api/v1/apps/{$this->catalogApp->public_id}";
    $this->getJson($url)->assertOk()->assertJsonPath('data.clones_enabled', true);

    config(['storefront.signing.sideload_bypass.bundle_ids' => ['com.ruappstore.vk']]);
    $this->getJson($url)->assertOk()->assertJsonPath('data.clones_enabled', false);
    $this->postJson($this->url, ['display_name' => 'VK 2'])->assertStatus(409)->assertJsonPath('error.code', 'CLONE_UNSUPPORTED');

    config(['storefront.signing.sideload_bypass.bundle_ids' => []]);
    $asIs = tempnam(sys_get_temp_dir(), 'asis');
    file_put_contents($asIs, strtolower((string) $this->catalogApp->publishedArtifact->sha256).PHP_EOL);
    config(['storefront.signing.as_is_file' => $asIs]);
    $this->getJson($url)->assertOk()->assertJsonPath('data.clones_enabled', false);
    $this->postJson($this->url, ['display_name' => 'VK 2'])->assertStatus(409)->assertJsonPath('error.code', 'CLONE_UNSUPPORTED');
    @unlink($asIs);
});

it('refuses an update that changes nothing', function () {
    $clone = AppClone::factory()->create(['user_id' => $this->user->id, 'device_id' => $this->device->id, 'app_id' => $this->catalogApp->id, 'number' => 2, 'display_name' => 'VK Work']);

    $this->patchJson("/api/v1/clones/{$clone->public_id}", [])->assertStatus(422)->assertJsonPath('error.code', 'VALIDATION_FAILED');
    $this->patchJson("/api/v1/clones/{$clone->public_id}", ['reset_icon' => false])->assertOk();
    expect($clone->refresh()->display_name)->toBe('VK Work');
});

it('serves clone responses that match the contract', function () {
    $check = fn ($response, string $schema) => expect(OpenApiContract::errors($response->getContent(), $schema))->toBe([], $schema);

    $created = $this->postJson($this->url, ['display_name' => 'VK 2', 'icon' => ($this->icon)(400)]);
    $check($created, 'CloneCreatedResponse');
    $id = $created->json('data.clone.id');
    $check($this->getJson($this->url), 'CloneListResponse');
    $check($this->patchJson("/api/v1/clones/{$id}", ['display_name' => 'VK Work']), 'CloneResponse');
    $check($this->postJson("/api/v1/clones/{$id}/prepare"), 'InstallationResponse');
    $check($this->getJson("/api/v1/installations/{$created->json('data.installation.id')}"), 'InstallationResponse');
    $check($this->getJson("/api/v1/apps/{$this->catalogApp->public_id}"), 'AppDetailResponse');
    config(['storefront.clones.enabled' => false]);
    $check($this->getJson($this->url), 'ErrorResponse');
});
