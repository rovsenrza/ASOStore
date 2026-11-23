<?php

namespace App\Console\Commands;

use App\Services\TelegramStore\Bot\CustomerScreens;
use App\Services\TelegramStore\Bot\Messenger;
use App\Services\TelegramStore\ExpiryReminders;
use App\Services\TelegramStore\PromoService;
use Illuminate\Console\Command;

/**
 * Tells bot buyers that an iPhone's subscription ends in 3 days, ends today or tomorrow, has
 * just ended, and — once, 3 to 60 days later — offers a discount to come back. Each message has
 * the plans that extend that very iPhone. Nobody was told before; most terms simply lapsed.
 */
class RemindExpiringCommand extends Command
{
    protected $signature = 'store:remind-expiring
        {--dry-run : List who would be told, send nothing}
        {--limit=60 : Messages per run}
        {--stage=* : Only these stages (soon, last, ended, winback)}';

    protected $description = 'Remind bot buyers before and after an iPhone subscription ends, with one tap to extend';

    public function handle(ExpiryReminders $reminders, CustomerScreens $screens, Messenger $messenger, PromoService $promos): int
    {
        $dry = (bool) $this->option('dry-run');
        $limit = (int) $this->option('limit');
        $stages = $this->option('stage') ?: [ExpiryReminders::LAST, ExpiryReminders::SOON, ExpiryReminders::ENDED, ExpiryReminders::WINBACK];
        $sent = 0;

        foreach ($stages as $stage) {
            $promo = $stage === ExpiryReminders::WINBACK ? $reminders->winbackPromo() : null;
            foreach ($reminders->due($stage) as ['device' => $device, 'ends_at' => $endsAt]) {
                if ($sent >= $limit) {
                    break 2;
                }
                $customer = $reminders->customerFor($device);
                if ($customer === null) {
                    continue;
                }
                if ($dry) {
                    $this->line(sprintf('WOULD %s device %d · ends %s · tg %d', $stage, $device->id, $endsAt->toDateTimeString(), $customer->telegram_user_id));
                    $sent++;

                    continue;
                }
                // Claimed first: a crash or a blocked chat must not turn this into a daily message.
                if (! $reminders->claim($device, $endsAt, $stage)) {
                    continue;
                }
                if ($promo !== null) {
                    $promos->remember($customer->telegram_user_id, $promo, ExpiryReminders::WINBACK_HOURS);
                }
                $messenger->notify((int) $customer->chat_id, $screens->expiryReminder($device, $endsAt, $stage, $promo));
                $this->line(sprintf('SENT %s device %d · ends %s · tg %d', $stage, $device->id, $endsAt->toDateTimeString(), $customer->telegram_user_id));
                $sent++;
                usleep(60_000);
            }
        }
        $this->info(($dry ? 'DRY-RUN ' : 'SENT ').$sent);

        return self::SUCCESS;
    }
}
