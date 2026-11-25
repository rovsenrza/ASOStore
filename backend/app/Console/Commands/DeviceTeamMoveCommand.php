<?php

namespace App\Console\Commands;

use App\Enums\AppleDeviceStatus;
use App\Enums\DeviceRegistrationStatus as Status;
use App\Models\AppleTeam;
use App\Models\Device;
use App\Models\DeviceRegistration;
use App\Services\Apple\AppleIntegration;
use App\Services\Audit\Actor;
use App\Services\Audit\AuditService;
use App\Services\Devices\DeviceRegistrationService;
use App\Services\Quotas\QuotaService;
use App\Services\TelegramStore\Bot\Messenger;
use App\Services\TelegramStore\Bot\Screen;
use Illuminate\Console\Command;
use Illuminate\Support\Facades\DB;
use Throwable;

/**
 * Moves a device (usually an instant-certificate one) onto one of our Apple teams once Apple has
 * finished processing it there. Until then the device keeps installing on its current
 * registration: a new, still-processing registration would become its latest one and stop
 * every install, so none is created before Apple lists the device as enabled.
 *
 *   devices:move-to-team add 487 1 [--chat=TELEGRAM_CHAT]   register with Apple now, move when ready
 *   devices:move-to-team run                                (scheduled) move the ready ones
 *   devices:move-to-team list
 */
class DeviceTeamMoveCommand extends Command
{
    public const KEY = 'devices.pending_team_moves';

    protected $signature = 'devices:move-to-team {action : add|run|list} {device?} {team?} {--chat= : Telegram chat told when the move is done}';

    protected $description = 'Move a device onto one of our Apple teams once Apple enables it there';

    public function handle(AppleIntegration $apple, DeviceRegistrationService $registrations, Messenger $messenger, AuditService $audit): int
    {
        return match ((string) $this->argument('action')) {
            'add' => $this->add($apple),
            'run' => $this->runPending($apple, $registrations, $messenger, $audit),
            'list' => $this->listPending(),
            default => $this->unknown(),
        };
    }

    private function unknown(): int
    {
        $this->error('Unknown action.');

        return self::FAILURE;
    }

    private function add(AppleIntegration $apple): int
    {
        $device = Device::query()->findOrFail((int) $this->argument('device'));
        $team = AppleTeam::query()->findOrFail((int) $this->argument('team'));
        $udid = (string) $device->udid_encrypted;
        $appleDevice = $apple->findDevice($team, $udid)
            ?? $apple->registerDevice($team, $udid, config('storefront.brand').' '.substr($device->public_id, -10));

        $pending = array_values(array_filter(self::pending(), fn (array $move) => (int) $move['device'] !== $device->id));
        $pending[] = ['device' => $device->id, 'team' => $team->id, 'chat' => $this->option('chat') ? (int) $this->option('chat') : null];
        self::save($pending);
        $this->info("device {$device->id} -> team {$team->apple_team_id}: Apple {$appleDevice->id} {$appleDevice->status->value}; moves when enabled");

        return self::SUCCESS;
    }

    private function runPending(AppleIntegration $apple, DeviceRegistrationService $registrations, Messenger $messenger, AuditService $audit): int
    {
        $left = [];
        foreach (self::pending() as $move) {
            $device = Device::query()->find((int) $move['device']);
            $team = AppleTeam::query()->find((int) $move['team']);
            if ($device === null || $team === null || ($year = $team->currentMembershipYear()) === null) {
                continue;
            }
            try {
                $appleDevice = $apple->findDevice($team, (string) $device->udid_encrypted);
            } catch (Throwable $exception) {
                report($exception);
                $left[] = $move;

                continue;
            }
            if ($appleDevice?->status !== AppleDeviceStatus::Enabled) {
                $this->line("device {$device->id}: Apple ".($appleDevice?->status->value ?? 'MISSING').', waiting');
                $left[] = $move;

                continue;
            }

            $method = $device->registration_method;
            $registration = DeviceRegistration::query()->firstOrCreate(
                ['apple_team_id' => $team->id, 'udid_hash' => $device->udid_hash, 'membership_year_id' => $year->id],
                ['device_id' => $device->id, 'device_family' => $device->device_family, 'status' => Status::Enrolled],
            );
            try {
                $registrations->register($registration, secondTeam: true);
            } catch (Throwable $exception) {
                report($exception);
            }
            if ($registration->refresh()->status !== Status::Eligible) {
                // Keep the device where it works: a non-eligible registration on top would block installs.
                $status = $registration->status->value.' '.$registration->status_reason;
                app(QuotaService::class)->release($registration, 'TEAM_MOVE_RETRY');
                $registration->delete();
                $this->warn("device {$device->id}: registration {$status}, retrying later");
                $left[] = $move;

                continue;
            }
            $device->forceFill(['registration_method' => null])->save();
            $audit->record('device.moved_to_team', $device, before: ['registration_method' => $method], after: [
                'team' => $team->apple_team_id, 'registration' => $registration->id,
            ], actor: Actor::system('devices:move-to-team'));

            $messenger->notifyAdmins(new Screen(e("✅ iPhone #{$device->id} ({$device->user?->email}) готов на команде {$team->name} ({$team->apple_team_id}). Новые установки идут с основного сертификата — можно писать клиенту, чтобы переустановил приложения.")));
            if (! empty($move['chat'])) {
                $messenger->notify((int) $move['chat'], new Screen(e('✅ Ваш iPhone подключён к основному аккаунту разработчика. Переустановите приложения из Ru App Store — новые установки будут подписаны основным сертификатом.')));
            }
            $this->info("device {$device->id}: moved to team {$team->apple_team_id} (registration {$registration->id})");
        }
        self::save($left);

        return self::SUCCESS;
    }

    private function listPending(): int
    {
        foreach (self::pending() as $move) {
            $this->line(json_encode($move));
        }

        return self::SUCCESS;
    }

    /** @return list<array{device: int, team: int, chat: int|null}> */
    public static function pending(): array
    {
        $value = DB::table('telegram_store_settings')->where('key', self::KEY)->value('value');

        return is_string($value) ? (array) json_decode($value, true) : [];
    }

    /** @param  list<array{device: int, team: int, chat: int|null}>  $pending */
    private static function save(array $pending): void
    {
        DB::table('telegram_store_settings')->updateOrInsert(['key' => self::KEY], ['value' => json_encode(array_values($pending)), 'updated_at' => now()]);
    }
}
