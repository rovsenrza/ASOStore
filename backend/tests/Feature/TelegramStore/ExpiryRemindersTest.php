<?php

use App\Enums\RoleSlug;
use App\Models\TelegramStoreCustomer;
use App\Models\TelegramStoreOrder;
use App\Services\Activation\ActivationCodeService;
use App\Services\TelegramStore\Bot\UpdateRouter;
use App\Services\TelegramStore\ExpiryReminders;
use App\Services\TelegramStore\OrderService;
use Illuminate\Http\Client\Request;
use Illuminate\Support\Facades\Http;
use Laravel\Sanctum\Sanctum;

const REMINDED_ID = 4000;

beforeEach(function () {
    config([
        'telegram_store.token' => 'test-token',
        'telegram_store.bot_username' => 'RuAppStoreBot',
        'telegram_store.admin_ids' => ['1000'],
        'telegram_store.mock_payments' => true,
        'telegram_store.payments' => ['card' => 'https://pay.example/card', 'sbp' => null, 'paypal' => null],
        'telegram_store.welcome_banner' => '',
    ]);
    userWithRoles(RoleSlug::Admin);
    connectFakeAppleTeam();
    Http::fake(fn () => Http::response(['ok' => true, 'result' => ['message_id' => 77]]));

    $this->press = fn (string $data) => app(UpdateRouter::class)->handle([
        'update_id' => 2,
        'callback_query' => [
            'id' => 'cb', 'data' => $data, 'from' => ['id' => REMINDED_ID, 'first_name' => 'R'],
            'message' => ['message_id' => 50, 'chat' => ['id' => REMINDED_ID, 'type' => 'private'], 'text' => 'screen'],
        ],
    ]);
    $this->messages = fn () => collect(Http::recorded())->map(fn ($pair) => $pair[0])
        ->filter(fn (Request $request) => ($request['chat_id'] ?? null) === REMINDED_ID && str_ends_with($request->url(), '/sendMessage'))
        ->values();

    // A buyer in the bot whose code is on an account with one connected iPhone.
    app(UpdateRouter::class)->handle(['update_id' => 1, 'message' => [
        'message_id' => 10, 'from' => ['id' => REMINDED_ID, 'first_name' => 'R'],
        'chat' => ['id' => REMINDED_ID, 'type' => 'private'], 'text' => '/start',
    ]]);
    $this->customer = TelegramStoreCustomer::query()->where('telegram_user_id', REMINDED_ID)->sole();
    $orders = app(OrderService::class);
    $completed = $orders->complete($orders->create($this->customer, 'month1'), 'mock');
    $this->account = userWithRoles(RoleSlug::Customer);
    $this->device = app(ActivationCodeService::class)->redeem($this->account, $completed->code)->device;
    connectIphone($this->account, '00008030-00000000000000E1');
    $this->device->refresh();
    $this->endIn = fn ($end) => $this->device->subscriptions()->update(['ends_at' => $end]);
    Http::fake(fn () => Http::response(['ok' => true, 'result' => ['message_id' => 77]]));
});

it('reminds once, 3 days before the end, with that iPhone\'s plans and the 3-month plan first', function () {
    ($this->endIn)(now()->addDays(2)->addHours(3));

    $this->artisan('store:remind-expiring')->assertSuccessful();
    $sent = ($this->messages)();
    expect($sent)->toHaveCount(1)
        ->and($sent[0]['text'])->toContain('Подписка заканчивается через')->toContain('обновления MAX');
    $buttons = collect($sent[0]['reply_markup']['inline_keyboard'])->flatten(1)->pluck('callback_data')->filter()->values();
    expect($buttons->first())->toBe('rnv:month3:'.$this->device->public_id)
        ->and($buttons)->toContain('rnv:month1:'.$this->device->public_id);

    // The same stage is never sent twice for the same end.
    $this->artisan('store:remind-expiring')->assertSuccessful();
    expect(($this->messages)())->toHaveCount(1);

    // A tap opens an order that extends this very iPhone.
    ($this->press)('rnv:month3:'.$this->device->public_id);
    expect(TelegramStoreOrder::query()->latest('id')->first()->renew_device_id)->toBe($this->device->id);
});

it('says when it ends today and once it has ended', function () {
    ($this->endIn)(now()->addHours(5));
    $this->artisan('store:remind-expiring')->assertSuccessful();
    expect(($this->messages)()->last()['text'])->toContain('заканчивается');

    ($this->endIn)(now()->subHours(5));
    $this->artisan('store:remind-expiring')->assertSuccessful();
    expect(($this->messages)()->last()['text'])->toContain('Подписка закончилась')->toContain('нельзя обновить')
        ->and(($this->messages)())->toHaveCount(2);
});

it('offers the come-back discount once, and the next order gets it by itself', function () {
    ($this->endIn)(now()->subDays(10));

    $this->artisan('store:remind-expiring')->assertSuccessful();
    expect(($this->messages)())->toHaveCount(1)
        ->and(($this->messages)()->last()['text'])->toContain('−20%')->toContain('48 часов');

    $this->artisan('store:remind-expiring')->assertSuccessful();
    expect(($this->messages)())->toHaveCount(1);

    ($this->press)('rnv:month1:'.$this->device->public_id);
    $order = TelegramStoreOrder::query()->latest('id')->first();
    expect($order->promo_code_id)->not->toBeNull()
        ->and($order->discount_rub)->toBe(intdiv($order->price_rub * 20, 100))
        ->and($order->renew_device_id)->toBe($this->device->id);
});

it('leaves alone a term that is far from its end, one ended long ago, and a chat that blocked the bot', function () {
    ($this->endIn)(now()->addDays(20));
    $this->artisan('store:remind-expiring')->assertSuccessful();
    ($this->endIn)(now()->subDays(90));
    $this->artisan('store:remind-expiring')->assertSuccessful();
    expect(($this->messages)())->toHaveCount(0);

    $this->customer->forceFill(['blocked_at' => now()])->save();
    ($this->endIn)(now()->addDays(2));
    $this->artisan('store:remind-expiring')->assertSuccessful();
    expect(($this->messages)())->toHaveCount(0);
});

it('never writes about an account the bot has never seen', function () {
    $stranger = userWithRoles(RoleSlug::Customer);
    $device = app(ActivationCodeService::class)->redeem($stranger, issueActivationCode(30))->device;
    connectIphone($stranger, '00008030-00000000000000E2');
    $device->subscriptions()->update(['ends_at' => now()->addDays(2)]);
    ($this->endIn)(now()->addDays(20));

    $this->artisan('store:remind-expiring')->assertSuccessful();
    expect(($this->messages)())->toHaveCount(0)
        ->and(app(ExpiryReminders::class)->customerFor($device))->toBeNull();
});

it('shows the ended term in the app instead of no subscription at all', function () {
    ($this->endIn)(now()->subDay());
    Sanctum::actingAs($this->account);

    $this->getJson('/api/v1/auth/me')->assertOk()
        ->assertJsonPath('data.subscription.ends_at', $this->device->refresh()->accessEndsAt()->toIso8601ZuluString());
});
