<?php

namespace App\Http\Resources;

use App\Models\User;
use Illuminate\Http\Request;
use Illuminate\Http\Resources\Json\JsonResource;

/**
 * The signed-in customer (GET /auth/me).
 *
 * @mixin User
 */
class MeResource extends JsonResource
{
    /**
     * @param  array{version: ?string, build_number: int}|null  $appUpdate  A newer storefront
     *                                                                      build than the caller's, for this device's enrolled team — null if none applies.
     */
    public function __construct($resource, private readonly ?array $appUpdate = null)
    {
        parent::__construct($resource);
    }

    /**
     * @return array<string, mixed>
     */
    public function toArray(Request $request): array
    {
        // Access is paid per iPhone: the app (token bound to its iPhone) and the site (which
        // names its iPhone) see that iPhone's subscription; with no iPhone, the account's.
        $device = app(\App\Services\Devices\CurrentDevice::class)->resolve($request);
        $subscription = $device !== null ? $device->activeSubscription : $this->activeSubscription;
        // Once access has ended, the last term still shows: the app's banner then says
        // «Подписка закончилась» with «Продлить» instead of saying nothing at all.
        $subscription ??= ($device ?? $this->resource)->subscriptions()
            ->where('status', \App\Enums\SubscriptionStatus::Active->value)
            ->whereNotNull('ends_at')->where('ends_at', '<=', now())
            ->orderByDesc('ends_at')->first();

        return [
            'id' => $this->public_id,
            'name' => $this->name,
            'email' => $this->email,
            'email_verified' => $this->email_verified_at !== null,
            'roles' => $this->roleSlugs(),
            'subscription' => $subscription ? (new SubscriptionResource($subscription))->resolve($request) : null,
            'created_at' => $this->created_at?->toIso8601ZuluString(),
            'app_update' => $this->appUpdate,
        ];
    }
}
