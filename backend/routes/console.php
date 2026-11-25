<?php

use App\Jobs\SyncDeviceRegistrationsJob;
use App\Services\Artifacts\StorageJanitor;
use App\Services\Installations\InstallationService;
use App\Services\Operations\AlertEvaluator;
use App\Services\Operations\MetricsCollector;
use App\Services\Operations\RetentionService;
use App\Services\Quotas\QuotaReconciler;
use App\Services\Quotas\QuotaService;
use App\Services\Signing\BuildWarmup;
use App\Services\Signing\SigningService;
use App\Services\TelegramStore\Payments\PlategaPayments;
use Illuminate\Support\Facades\Schedule;

/*
| Runs from cron every minute: `php artisan schedule:run` (IMPLEMENTATION_PLAN D6).
*/

// Expired Sanctum access tokens.
Schedule::command('sanctum:prune-expired --hours=24')->daily();

// Prunable models: expired refresh tokens and idempotency keys.
Schedule::command('model:prune')->daily();

// Expired password reset tokens.
Schedule::command('auth:clear-resets')->daily();

// Device registrations still processing at Apple, or waiting for an Apple team.
Schedule::job(new SyncDeviceRegistrationsJob)->everyFiveMinutes();

// A registration that took longer than 30 minutes: the wait and a week are added to the subscription.
Schedule::command('subscriptions:compensate-delays')->everyFiveMinutes()->withoutOverlapping();

// Runner leases that ran out go back to the queue (IMPLEMENTATION_PLAN P6-BE-02).
Schedule::call(fn () => app(SigningService::class)->recoverExpiredLeases())
    ->name('signing:recover-leases')->everyMinute()->withoutOverlapping();

// Unused install links fall back to READY_TO_INSTALL (ExpireInstallTokenJob).
Schedule::call(fn () => app(InstallationService::class)->expireStaleAuthorizations())
    ->name('installations:expire-links')->everyMinute()->withoutOverlapping();

// Quota reconciliation against Apple and expiry alerts (IMPLEMENTATION_PLAN P7-BE-04).
Schedule::call(fn () => app(QuotaReconciler::class)->run())
    ->name('quota:reconcile')->dailyAt('03:30')->withoutOverlapping();

// Slot reservations whose Apple call never came back.
Schedule::call(fn () => app(QuotaService::class)->releaseExpired())
    ->name('quota:release-expired')->everyFiveMinutes()->withoutOverlapping();

// Metrics, alerts and retention (IMPLEMENTATION_PLAN P8-OPS-02, P8-SEC-02).
Schedule::call(fn () => app(MetricsCollector::class)->collect())
    ->name('metrics:collect')->everyFiveMinutes()->withoutOverlapping();
Schedule::call(fn () => app(AlertEvaluator::class)->run())
    ->name('alerts:evaluate')->everyFiveMinutes()->withoutOverlapping();
Schedule::call(fn () => app(RetentionService::class)->run())
    ->name('retention:apply')->dailyAt('04:00')->withoutOverlapping();

// Shared team builds: the most installed apps stay signed for every current device of each team.
Schedule::call(fn () => app(BuildWarmup::class)->forTeams())
    ->name('signing:presign-teams')->everyFifteenMinutes()->withoutOverlapping();

// Delta v3 migration of the rest of the catalog, in small steps (0 switches it off). The builds are speculative, so a
// customer's install always goes first; the janitor then ends the old builds the new ones replace.
$deltaMigratePerRun = (int) config('storefront.signing.delta_builds.v2_migrate_per_run', 0);
if ($deltaMigratePerRun > 0) {
    Schedule::command('signing:migrate-delta-v2', [
        '--apps=all', "--limit={$deltaMigratePerRun}", '--max-pending='.($deltaMigratePerRun * 2), '--pause-after-failures=5',
    ])->everyTenMinutes()->withoutOverlapping(30);
}

// A paid code nobody redeemed for a day: one reminder in the bot, with a one-tap way to use it.
// 07:00–17:00 UTC is 10:00–20:00 in Moscow.
Schedule::command('store:remind-unused-codes')->hourly()->between('7:00', '17:00')->withoutOverlapping();

// An iPhone's subscription ends in 3 days / today / has ended / ended a while ago (with a
// discount to come back): one message per stage in the bot, with that iPhone's plans.
Schedule::command('store:remind-expiring')->hourlyAt(20)->between('7:00', '17:00')->withoutOverlapping();

// Platega payments whose callback never arrived (store orders on the website and in the bot).
Schedule::call(fn () => app(PlategaPayments::class)->reconcile())
    ->name('platega:reconcile')->everyTwoMinutes()->withoutOverlapping();

// New and changed catalog pages go to Yandex/Bing via IndexNow (no-op without SEO_INDEXNOW_KEY);
// listings published since the last run also get their readable address first.
Schedule::command('catalog:seo-slugs')->dailyAt('05:00')->withoutOverlapping();
Schedule::command('seo:indexnow --hours=25')->dailyAt('05:10')->withoutOverlapping();

// The database cache never drops expired keys nobody reads again (worker nonces, throttles).
Schedule::command('cache:prune-database')->hourly()->withoutOverlapping();

// Idle signed builds, leftover objects and temporary copies, so storage does not pile up.
if (config('storefront.build_storage.janitor_enabled')) {
    Schedule::call(fn () => app(StorageJanitor::class)->run())
        ->name('storage:janitor')->everyTenMinutes()->withoutOverlapping(30);
}

// Shared-hosting queue mode (IMPLEMENTATION_PLAN D6): cron runs a short-lived worker every
// minute. Set STOREFRONT_SCHEDULED_QUEUE_WORKER=false when a supervised worker runs instead.
// Not the `files` queue: its jobs run for many minutes on the systemd workers (database_files),
// and this connection's 360 s retry_after would hand a running one out a second time.
if (config('storefront.scheduled_queue_worker')) {
    Schedule::command('queue:work --queue=apple,default,background --stop-when-empty --max-time=50')
        ->name('queue:work-scheduled')->everyMinute()->withoutOverlapping()->runInBackground();
}

// Instant certificates: revoked/expired ones and a low reseller balance are reported to the bot admins.
Schedule::command('instant-certs:check')->hourly()->withoutOverlapping();

// Devices an operator is moving onto one of our teams: moved once Apple enables them there.
Schedule::command('devices:move-to-team run')->everyFifteenMinutes()->withoutOverlapping()
    ->when(fn () => \App\Console\Commands\DeviceTeamMoveCommand::pending() !== []);
// Idle originals leave the local disk (their bucket copy is made nightly at 03:30 by /root/backup-originals.sh).
Schedule::command('artifacts:cold')->dailyAt('05:00')->withoutOverlapping()->when(fn () => (bool) config('storefront.cold_storage.enabled'));
