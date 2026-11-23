<?php

namespace App\Services\TelegramStore;

use App\Enums\SubscriptionStatus;
use App\Models\ActivationCode;
use App\Models\Device;
use App\Models\TelegramAccountLink;
use App\Models\TelegramStoreCustomer;
use App\Models\TelegramStoreOrder;
use App\Models\TelegramStorePromoCode;
use Carbon\CarbonInterface;
use Illuminate\Support\Carbon;
use Illuminate\Support\Collection;
use Illuminate\Support\Facades\Cache;
use Illuminate\Support\Facades\DB;

/**
 * Who to remind that an iPhone's access is ending, or has ended, and through which bot chat.
 *
 * Access is paid per iPhone: an iPhone's term ends at the latest end of its active
 * subscriptions. Each stage is sent once per term end (a renewal moves the end, which starts
 * the reminders again for the new term).
 *
 * - soon:   ends within 3 days («через N дней»)
 * - last:   ends within a day («сегодня/завтра»)
 * - ended:  ended within the last 2 days
 * - winback: ended 3–60 days ago — one offer with a discount for 48 hours
 */
class ExpiryReminders
{
    public const SOON = 'soon';

    public const LAST = 'last';

    public const ENDED = 'ended';

    public const WINBACK = 'winback';

    public const WINBACK_CODE = 'VERNIS20';

    public const WINBACK_PERCENT = 20;

    public const WINBACK_HOURS = 48;

    /**
     * Connected iPhones whose term end falls in the stage's window.
     *
     * @return Collection<int, array{device: Device, ends_at: Carbon}>
     */
    public function due(string $stage, ?CarbonInterface $now = null): Collection
    {
        $now = Carbon::instance($now ?? now());
        [$from, $to] = match ($stage) {
            self::SOON => [$now->copy()->addDay(), $now->copy()->addDays(3)],
            self::LAST => [$now->copy(), $now->copy()->addDay()],
            self::ENDED => [$now->copy()->subDays(2), $now->copy()],
            self::WINBACK => [$now->copy()->subDays(60), $now->copy()->subDays(3)],
        };

        $ends = DB::table('subscriptions')
            ->where('status', SubscriptionStatus::Active->value)
            ->whereNotNull('device_id')
            ->groupBy('device_id')
            // An unlimited subscription never ends: such an iPhone is never reminded.
            ->havingRaw('SUM(ends_at IS NULL) = 0')
            ->havingRaw('MAX(ends_at) > ? AND MAX(ends_at) <= ?', [$from, $to])
            ->selectRaw('device_id, MAX(ends_at) AS ends_at')
            ->pluck('ends_at', 'device_id');
        if ($ends->isEmpty()) {
            return collect();
        }

        return Device::query()->whereKey($ends->keys())->whereNotNull('udid_hash')->with('user')->get()
            ->map(fn (Device $device) => ['device' => $device, 'ends_at' => Carbon::parse($ends[$device->id])])
            ->values();
    }

    /**
     * The bot chat that belongs to the iPhone's account: a proven link first, then the buyer
     * whose code was redeemed on it. Null when the account was never seen in the bot.
     */
    public function customerFor(Device $device): ?TelegramStoreCustomer
    {
        $userId = $device->user_id;
        $linked = TelegramAccountLink::query()->where('user_id', $userId)->latest('updated_at')->value('customer_id');
        if ($linked === null) {
            $notes = ActivationCode::query()->where('redeemed_by', $userId)->latest('redeemed_at')->pluck('note');
            $references = $notes
                ->filter(fn (?string $note) => is_string($note) && str_starts_with($note, 'Telegram Store order '))
                ->map(fn (string $note) => strtolower(substr($note, strlen('Telegram Store order '))));
            $linked = $references->isEmpty() ? null : TelegramStoreOrder::query()
                ->whereIn('public_id', $references)->whereNotNull('customer_id')->latest('paid_at')->value('customer_id');
        }
        if ($linked === null) {
            return null;
        }
        $customer = TelegramStoreCustomer::query()->find($linked);

        return $customer && $customer->blocked_at === null && $customer->chat_id ? $customer : null;
    }

    /**
     * Claims the stage for this term end; false when it was sent already. Kept in the database
     * cache, which outlives a Redis restart, for longer than any term.
     */
    public function claim(Device $device, CarbonInterface $endsAt, string $stage): bool
    {
        $key = "store:expiry-reminder:{$device->id}:{$endsAt->getTimestamp()}:{$stage}";

        return Cache::store('database')->add($key, now()->toIso8601ZuluString(), now()->addDays(400));
    }

    /** The discount for coming back, created on first use and kept active. */
    public function winbackPromo(): TelegramStorePromoCode
    {
        return TelegramStorePromoCode::query()->firstOrCreate(
            ['code' => self::WINBACK_CODE],
            [
                'type' => 'percent',
                'value' => self::WINBACK_PERCENT,
                'active' => true,
                'note' => 'Возврат после окончания подписки: бот сам применяет его 48 часов.',
            ],
        );
    }
}
