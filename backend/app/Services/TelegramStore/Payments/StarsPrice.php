<?php

namespace App\Services\TelegramStore\Payments;

use Illuminate\Support\Facades\Cache;
use Illuminate\Support\Facades\Http;
use Throwable;

/**
 * Ruble prices in Telegram Stars. Telegram pays a developer a fixed USD amount per Star
 * (through Fragment, in TON); the Stars price is set so that payout, at today's CBR dollar
 * rate and less a margin for the exchange, is at least the ruble price. What Stars cost the
 * buyer on top of that (Apple/Google, Fragment, resellers) is the buyer's.
 */
class StarsPrice
{
    private const RATE_KEY = 'telegram_store.stars.usd_rub';

    /** Stars for a ruble amount, rounded up. */
    public function stars(int $rub): int
    {
        if ($rub <= 0) {
            return 0;
        }
        $round = max(1, (int) config('telegram_store.stars.round_to', 10));

        return (int) (ceil($rub / $this->rubPerStar() / $round) * $round);
    }

    /** Rubles one Star brings us after Telegram's rate and the exchange margin. */
    public function rubPerStar(): float
    {
        $fixed = config('telegram_store.stars.rub_per_star');
        if (is_numeric($fixed) && (float) $fixed > 0) {
            return (float) $fixed;
        }
        $usd = (float) config('telegram_store.stars.usd_per_star', 0.013);
        $margin = min(50.0, max(0.0, (float) config('telegram_store.stars.margin_percent', 7)));

        return $usd * $this->usdRub() * (1 - $margin / 100);
    }

    /** The CBR dollar rate, looked up twice a day; the configured rate when the lookup fails. */
    public function usdRub(): float
    {
        $fallback = (float) config('telegram_store.stars.usd_rub', 82);
        $rate = Cache::get(self::RATE_KEY);
        if (is_numeric($rate)) {
            return (float) $rate;
        }
        try {
            $value = Http::timeout(5)->acceptJson()->get('https://www.cbr-xml-daily.ru/daily_json.js')->json('Valute.USD.Value');
        } catch (Throwable) {
            $value = null;
        }
        // A rate far outside a sane range means a broken answer, not a crash of the ruble.
        if (! is_numeric($value) || $value < 30 || $value > 300) {
            Cache::put(self::RATE_KEY, $fallback, now()->addMinutes(30));

            return $fallback;
        }
        Cache::put(self::RATE_KEY, (float) $value, now()->addHours(12));

        return (float) $value;
    }
}
