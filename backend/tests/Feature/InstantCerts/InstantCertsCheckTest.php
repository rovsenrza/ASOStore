<?php

use App\Enums\AppleTeamStatus;
use App\Enums\RoleSlug;
use App\Models\AppleTeam;
use App\Models\Device;
use App\Models\ExternalCertificate;
use App\Services\InstantCerts\AppleOcsp;
use Illuminate\Http\Client\Request;
use Illuminate\Support\Facades\Http;

beforeEach(function () {
    config([
        'instant_certs.enabled' => true, 'instant_certs.api_key' => 'test-key', 'instant_certs.base_url' => 'https://reseller.test/api/v1',
        'telegram_store.token' => 'test-token', 'telegram_store.admin_ids' => ['1000'], 'telegram_store.welcome_banner' => '',
    ]);
    $this->status = 'signed';
    $this->listed = true;
    $this->balance = 40;
    $this->apple = AppleOcsp::GOOD;
    $this->app->instance(AppleOcsp::class, new class($this) extends AppleOcsp
    {
        public function __construct(private object $test) {}

        public function status(ExternalCertificate $certificate): string
        {
            return $this->test->apple;
        }
    });
    Http::fake(function (Request $request) {
        if (str_contains($request->url(), 'reseller.test/api/v1/certificate')) {
            if (! $this->listed) {
                return Http::response(['ok' => false, 'error' => 'not_found'], 404);
            }

            return Http::response(['ok' => true, 'certificates' => [['id' => 'C1', 'status' => $this->status, 'provision_valid' => $this->status === 'signed', 'expired' => false]]]);
        }
        if (str_contains($request->url(), 'reseller.test/api/v1/me')) {
            return Http::response(['ok' => true, 'balance' => $this->balance]);
        }

        return Http::response(['ok' => true, 'result' => ['message_id' => 1]]);
    });
    $user = userWithRoles(RoleSlug::Customer);
    $device = Device::factory()->make(['user_id' => $user->id]);
    $device->setUdid('00008030-0000000000000042');
    $device->save();
    $team = AppleTeam::create(['apple_team_id' => 'EXTTEAM001', 'name' => 'Ext', 'status' => AppleTeamStatus::External, 'membership_expires_at' => now()->addYear()]);
    $this->cert = ExternalCertificate::create([
        'apple_team_id' => $team->id, 'device_id' => $device->id, 'udid_hash' => $device->udid_hash, 'provider' => 'nekoo',
        'provider_certificate_id' => 'C1', 'plan' => 'super0', 'common_name' => 'iPhone Distribution: Test Seller (EXTTEAM001)', 'sha1_fingerprint' => str_repeat('a', 40), 'profile_uuid' => 'P1', 'profile_encrypted' => 'x', 'status' => 'ACTIVE',
    ]);
    $this->adminTexts = fn () => collect(Http::recorded())->map(fn ($pair) => $pair[0])
        ->filter(fn (Request $request) => str_contains($request->url(), 'api.telegram.org') && ($request['chat_id'] ?? null) === 1000)
        ->map(fn (Request $request) => (string) ($request['text'] ?? $request['caption'] ?? ''))->values();
});

it('keeps a working certificate and tells the admins when one is revoked', function () {
    $this->artisan('instant-certs:check')->assertSuccessful();
    expect($this->cert->refresh()->status)->toBe('ACTIVE')->and(($this->adminTexts)())->toBeEmpty();

    $this->status = 'revoked';
    $this->cert->forceFill(['checked_at' => null])->save();
    $this->artisan('instant-certs:check')->assertSuccessful();
    // One bad answer is not trusted: the certificate keeps working until the next check agrees.
    expect($this->cert->refresh()->status)->toBe('ACTIVE')->and(($this->adminTexts)())->toBeEmpty();

    $this->cert->forceFill(['checked_at' => null])->save();
    $this->artisan('instant-certs:check')->assertSuccessful();
    expect($this->cert->refresh()->status)->toBe('REVOKED')
        ->and(($this->adminTexts)()->implode(' '))->toContain('сертификат отозван')
        ->toContain('UDID: <code>00008030-0000000000000042</code>')
        ->toContain('iPhone Distribution: Test Seller (EXTTEAM001)')
        ->toContain('Team ID: <code>EXTTEAM001</code>')
        ->toContain('<code>C1</code>')
        ->toContain('instant-certs:manage provision '.$this->cert->device->user->email)
        ->toContain('instant-certs:manage off '.$this->cert->device->user->email);
});

it('forgets a one-off bad answer from the reseller', function () {
    $this->status = 'revoked';
    $this->artisan('instant-certs:check')->assertSuccessful();
    $this->status = 'signed';
    $this->cert->forceFill(['checked_at' => null])->save();
    $this->artisan('instant-certs:check')->assertSuccessful();
    $this->status = 'revoked';
    $this->cert->forceFill(['checked_at' => null])->save();
    $this->artisan('instant-certs:check')->assertSuccessful();
    expect($this->cert->refresh()->status)->toBe('ACTIVE')->and(($this->adminTexts)())->toBeEmpty();
});

it('warns the admins once about a low reseller balance', function () {
    $this->balance = 2;
    $this->artisan('instant-certs:check')->assertSuccessful();
    $this->cert->forceFill(['checked_at' => null])->save();
    $this->artisan('instant-certs:check')->assertSuccessful();
    expect(($this->adminTexts)()->filter(fn ($text) => str_contains($text, 'Баланс продавца'))->count())->toBe(1);
});

it('keeps a certificate the reseller stops listing while Apple has not revoked it', function () {
    $this->listed = false;
    foreach ([1, 2, 3] as $hour) {
        $this->cert->refresh()->forceFill(['checked_at' => null])->save();
        $this->artisan('instant-certs:check')->assertSuccessful();
    }

    expect($this->cert->refresh()->status)->toBe('ACTIVE')
        ->and(($this->adminTexts)())->toHaveCount(1)
        ->and(($this->adminTexts)()->first())->toContain('больше не показывает')->toContain('сертификат действует');
});

it('blocks a certificate the reseller stops listing once Apple revoked it', function () {
    $this->listed = false;
    $this->apple = AppleOcsp::REVOKED;
    foreach ([1, 2] as $hour) {
        $this->cert->refresh()->forceFill(['checked_at' => null])->save();
        $this->artisan('instant-certs:check')->assertSuccessful();
    }

    expect($this->cert->refresh()->status)->toBe('REVOKED')
        ->and(($this->adminTexts)()->implode(' '))->toContain('сертификат отозван');
});
