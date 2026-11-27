<?php

namespace App\Services\Catalog;

use App\Enums\DeviceRegistrationStatus;
use App\Enums\ErrorCode;
use App\Enums\InstallationStatus;
use App\Enums\InstallStateStatus;
use App\Models\AppClone;
use App\Models\CatalogApp;
use App\Models\Device;
use App\Models\Installation;
use App\Models\User;
use App\Services\Devices\CurrentDevice;

/**
 * Decides the install CTA for one app and the calling device. Clients must
 * render the CTA from this result only (FULL_PLAN §4.2, §11).
 */
class InstallStateResolver
{
    /**
     * Relations that must be eager-loaded on the app before calling resolve().
     */
    public const REQUIRED_RELATIONS = ['publishedArtifact'];

    /** @var array<int, Device|null> Per-request cache keyed by user ID. */
    private array $devices = [];

    /** @var array<string, bool> Per-request cache keyed by user and device ID. */
    private array $subscribed = [];

    /** @var array<int, bool> Per-request cache keyed by user ID: access with no iPhone connected. */
    private array $accountAccess = [];

    public function __construct(private readonly CurrentDevice $currentDevice) {}

    /**
     * @return array{status: string, reason: string|null, progress: float|null, installation_id: string|null}
     */
    public function resolve(CatalogApp $app, ?User $user): array
    {
        return $this->resolveFor($app, $user, null);
    }

    /**
     * The same CTA for one clone of an app: it follows the clone's own installation, and only on
     * the device the clone belongs to.
     *
     * @return array{status: string, reason: string|null, progress: float|null, installation_id: string|null}
     */
    public function resolveClone(AppClone $clone, User $user): array
    {
        $clone->loadMissing('app.publishedArtifact');
        if ($clone->trashed() || $clone->app->trashed() || $clone->app->is_storefront) {
            return $this->state(InstallStateStatus::Unavailable, ErrorCode::ArtifactNotInstallable);
        }
        if ($clone->user_id !== $user->id || $this->device($user)?->id !== $clone->device_id) {
            return $this->state(InstallStateStatus::NotEligible, ErrorCode::DeviceNotEligible);
        }

        return $this->resolveFor($clone->app, $user, $clone);
    }

    /**
     * @return array{status: string, reason: string|null, progress: float|null, installation_id: string|null}
     */
    private function resolveFor(CatalogApp $app, ?User $user, ?AppClone $clone): array
    {
        $artifact = $app->publishedArtifact;
        if ($artifact === null) {
            return $this->state(InstallStateStatus::Unavailable, ErrorCode::ArtifactNotInstallable);
        }

        if ($user === null) {
            return $this->state(InstallStateStatus::NotEligible, ErrorCode::Unauthenticated);
        }
        // Installing is refused without access for THIS iPhone (InstallationService): say so on
        // the button, where the app (1.7+) turns this reason into «Продлить», not a failed install.
        $device = $this->device($user);
        // No iPhone connected: renewal first when the account has no access at all.
        if ($device === null ? ! ($this->accountAccess[$user->id] ??= $user->isStaff() || $user->activeSubscription()->exists()) : ! $this->subscribed($user, $device)) {
            return $this->state(InstallStateStatus::NotEligible, ErrorCode::SubscriptionRequired);
        }

        $registration = $device?->latestRegistration;
        if ($registration?->status !== DeviceRegistrationStatus::Eligible) {
            return $this->state(InstallStateStatus::NotEligible, match ($registration?->status) {
                DeviceRegistrationStatus::Enrolled, DeviceRegistrationStatus::ApplePending => ErrorCode::DevicePendingApple,
                DeviceRegistrationStatus::QuotaBlocked => ErrorCode::QuotaExhausted,
                DeviceRegistrationStatus::NoEligibleTeam => ErrorCode::NoEligibleTeam,
                default => ErrorCode::DeviceNotEligible,
            });
        }

        /** @var Device $device */
        $latest = Installation::query()
            ->with('signedBuild.profile')
            ->where(['device_id' => $device->id, 'app_id' => $app->id])
            ->when($clone === null, fn ($query) => $query->whereNull('app_clone_id'), fn ($query) => $query->where('app_clone_id', $clone->id))
            ->latest('id')
            ->first();
        if ($latest === null) {
            return $this->state(InstallStateStatus::Get);
        }

        $sameBuild = $latest->artifact_id === $artifact->id;

        return match (true) {
            $latest->status === InstallationStatus::Delivered && ! $sameBuild => $this->state(InstallStateStatus::UpdateAvailable, installation: $latest),
            // iOS does not tell us whether the app is still on the phone (deleted, offloaded):
            // offer the install again. The signed build is reused, so it is ready at once.
            $latest->status === InstallationStatus::Delivered => $this->state(InstallStateStatus::Get, installation: $latest),
            ! $sameBuild => $this->state(InstallStateStatus::Get),
            $latest->status === InstallationStatus::Preparing => $this->state(InstallStateStatus::Preparing, progress: $latest->signedBuild?->progress(), installation: $latest),
            // Ready only while its signed build can still be delivered; otherwise the customer starts over,
            // and prepare signs a new build.
            in_array($latest->status, [InstallationStatus::ReadyToInstall, InstallationStatus::Authorized, InstallationStatus::ManifestFetched], true) => $latest->signedBuild?->isDeliverable() ? $this->state(InstallStateStatus::ReadyToInstall, installation: $latest) : $this->state(InstallStateStatus::Get),
            $latest->status === InstallationStatus::Failed => $this->state(InstallStateStatus::Failed, installation: $latest, rawReason: $latest->status_reason),
            default => $this->state(InstallStateStatus::Get),
        };
    }

    private function subscribed(User $user, ?Device $device): bool
    {
        $key = $user->id.':'.($device?->id ?? 0);

        return $this->subscribed[$key] ??= $user->isStaff() || ($device?->hasAccess() ?? false);
    }

    private function device(User $user): ?Device
    {
        if (! array_key_exists($user->id, $this->devices)) {
            $this->devices[$user->id] = $this->currentDevice->resolve(request())?->loadMissing('latestRegistration');
        }

        return $this->devices[$user->id];
    }

    /**
     * @return array{status: string, reason: string|null, progress: float|null, installation_id: string|null}
     */
    private function state(
        InstallStateStatus $status,
        ?ErrorCode $reason = null,
        ?float $progress = null,
        ?Installation $installation = null,
        ?string $rawReason = null,
    ): array {
        return [
            'status' => $status->value,
            'reason' => $reason !== null ? $reason->value : $rawReason,
            'progress' => $progress,
            'installation_id' => $installation?->public_id,
        ];
    }
}
