<?php

namespace App\Services\Devices;

use App\Enums\DeviceFamily;
use App\Enums\ErrorCode;
use App\Exceptions\ApiException;
use App\Jobs\RegisterDeviceJob;
use App\Models\Device;
use App\Models\EnrollmentChallenge;
use App\Models\User;
use App\Services\Audit\Actor;
use App\Services\Audit\AuditService;
use App\Support\IosVersion;
use Illuminate\Support\Facades\DB;

/**
 * Device enrollment through an iOS Profile Service (IMPLEMENTATION_PLAN §5.5).
 */
class EnrollmentService
{
    /**
     * Current UDIDs (XXXXXXXX-XXXXXXXXXXXXXXXX) and pre-2018 40-hex UDIDs.
     */
    private const UDID_PATTERN = '/^([0-9A-F]{8}-[0-9A-F]{16}|[0-9A-F]{40})$/';

    public function __construct(
        private readonly AuditService $audit,
        private readonly UdidHasher $hasher,
        private readonly EnrollmentProfileBuilder $profiles,
        private readonly EnrollmentPayloadParser $payloads,
        private readonly DeviceRegistrationService $registrations,
    ) {}

    /**
     * @return array{content: string, signed: bool}
     */
    public function issueProfile(User $user, string $callbackUrl, ?string $ip): array
    {
        if ($user->activeSubscription === null) {
            throw new ApiException(ErrorCode::Forbidden, 'Сначала активируйте код доступа.');
        }

        $token = rtrim(strtr(base64_encode(random_bytes(32)), '+/', '-_'), '=');
        EnrollmentChallenge::create([
            'user_id' => $user->id,
            'challenge_hash' => hash('sha256', $token),
            'expires_at' => now()->addMinutes((int) config('storefront.enrollment.challenge_minutes')),
            'ip' => $ip,
        ]);

        $xml = $this->profiles->build($callbackUrl.'?'.http_build_query(['challenge' => $token]), $token);
        $signed = $this->profiles->sign($xml);
        $this->audit->record('device.enrollment_profile_issued', $user, after: ['signed' => $signed !== null], actor: Actor::user($user));

        return ['content' => $signed ?? $xml, 'signed' => $signed !== null];
    }

    /**
     * Handles the device's answer. Throws ApiException with a stable code on
     * any problem; the controller turns it into a redirect the user can read.
     */
    public function complete(string $token, string $body): Device
    {
        $payload = $this->payloads->parse($body);

        if (! hash_equals($token, $payload['CHALLENGE'] ?? '')) {
            throw new ApiException(ErrorCode::EnrollmentPayloadInvalid, details: ['reason' => 'challenge']);
        }

        $udid = UdidHasher::normalize($payload['UDID'] ?? '');
        if (preg_match(self::UDID_PATTERN, $udid) !== 1) {
            throw new ApiException(ErrorCode::EnrollmentPayloadInvalid, details: ['reason' => 'udid']);
        }

        [$device, $registration] = DB::transaction(function () use ($token, $udid, $payload) {
            $challenge = EnrollmentChallenge::query()->where('challenge_hash', hash('sha256', $token))->lockForUpdate()->first();

            // iOS can post the same answer again (Install tapped twice, a retry
            // after a slow network); the device that used the challenge gets
            // the same success redirect instead of an error.
            if ($challenge?->used_at !== null && $challenge->device_id !== null) {
                $enrolled = Device::query()->find($challenge->device_id);
                if ($enrolled !== null && hash_equals($enrolled->udid_hash, $this->hasher->hash($udid))) {
                    return [$enrolled, null];
                }
            }

            if ($challenge === null || $challenge->used_at !== null || $challenge->expires_at->isPast()) {
                throw new ApiException(ErrorCode::EnrollmentChallengeExpired);
            }

            $user = $challenge->user;
            if (! $user->isActive()) {
                throw new ApiException(ErrorCode::AccountSuspended);
            }

            $hash = $this->hasher->hash($udid);
            // Self-heal the common re-registration case: the customer opened a NEW account (new email)
            // but the phone is still tied to an OLD account. If the old account has NO active
            // subscription (abandoned), move the device — its registrations, cert and installs are all
            // device-scoped, so they follow it — to the enrolling (paying) account instead of blocking
            // with DEVICE_OWNED_ELSEWHERE. Never take a device from an account that still has an active
            // subscription.
            $elsewhere = Device::query()->where('udid_hash', $hash)->where('user_id', '!=', $user->id)->first();
            if ($elsewhere !== null) {
                $oldOwnerActive = \Illuminate\Support\Facades\DB::table('subscriptions')
                    ->where('user_id', $elsewhere->user_id)->where('status', 'ACTIVE')
                    ->where('ends_at', '>', now())->exists();
                if ($oldOwnerActive) {
                    throw new ApiException(ErrorCode::DeviceOwnedElsewhere);
                }
                $fromUser = $elsewhere->user_id;
                $elsewhere->forceFill(['user_id' => $user->id])->save();
                // Cover the moved device by the enrolling account's active subscription.
                \Illuminate\Support\Facades\DB::table('subscriptions')
                    ->where('user_id', $user->id)->where('status', 'ACTIVE')->where('ends_at', '>', now())
                    ->orderByDesc('ends_at')->limit(1)->update(['device_id' => $elsewhere->id, 'updated_at' => now()]);
                $this->audit->record('device.claimed_from_inactive', $elsewhere, after: [
                    'from_user' => $fromUser, 'to_user' => $user->id,
                ], actor: Actor::system('enrollment'));
            }

            $device = Device::query()->where('user_id', $user->id)->where('udid_hash', $hash)->first();
            $isNew = $device === null;
            if ($isNew) {
                // A new iPhone takes a place the account paid for (DeviceSlots): each iPhone is
                // paid separately, so without one it is turned away before anything is registered.
                User::query()->whereKey($user->id)->lockForUpdate()->first();
                $device = app(DeviceSlots::class)->claimable($user)
                    ?? throw new ApiException(ErrorCode::DeviceSlotRequired);
                $device->setUdid($udid);
            }

            $device->fill([
                'product' => mb_substr($payload['PRODUCT'] ?? '', 0, 32) ?: null,
                // VERSION is the build number (23G83); the install check needs the version (26.6).
                'os_version' => IosVersion::normalize($payload['VERSION'] ?? null) ?? (mb_substr($payload['VERSION'] ?? '', 0, 16) ?: null),
                'device_family' => DeviceFamily::fromProduct($payload['PRODUCT'] ?? null),
            ]);
            $device->enrolled_at = now();
            $device->save();

            $challenge->forceFill(['used_at' => now(), 'device_id' => $device->id])->save();
            $registration = $this->registrations->request($device);

            $this->audit->record($isNew ? 'device.enrolled' : 'device.reenrolled', $device, after: [
                'udid_hint' => $device->maskedUdid(),
                'product' => $device->product,
                'os_version' => $device->os_version,
                'family' => $device->device_family->value,
            ], actor: Actor::user($user));

            return [$device, $registration];
        });

        if ($registration !== null) {
            RegisterDeviceJob::dispatch($registration->id);
        }

        return $device;
    }
}
