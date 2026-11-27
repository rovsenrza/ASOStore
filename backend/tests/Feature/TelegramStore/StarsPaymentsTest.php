<?php

use App\Enums\RoleSlug;
use App\Models\TelegramStoreCustomer;
use App\Models\TelegramStoreOrder;
use App\Services\TelegramStore\Bot\AdminHandler;
use App\Services\TelegramStore\Bot\UpdateRouter;
use App\Services\TelegramStore\OrderService;
use App\Services\TelegramStore\Payments\StarsPrice;
use Illuminate\Http\Client\Request;
use Illuminate\Support\Facades\Cache;
use Illuminate\Support\Facades\Http;

const STARS_ADMIN = 1000;
const STARS_BUYER = 3000;

beforeEach(function () {
    config([
        'telegram_store.token' => 'test-token',
        'telegram_store.bot_username' => 'RuAppStoreBot',
        'telegram_store.admin_ids' => [(string) STARS_ADMIN],
        'telegram_store.tester_ids' => [],
        'telegram_store.mock_payments' => false,
        'telegram_store.payments' => ['card' => 'https://pay.example/card', 'sbp' => null, 'paypal' => null],
        'telegram_store.welcome_banner' => '',
        'telegram_store.required_channel' => null,
        'telegram_store.stars' => ['enabled' => true, 'usd_per_star' => 0.013, 'usd_rub' => 82, 'margin_percent' => 7, 'round_to' => 10, 'rub_per_star' => null],
    ]);
    userWithRoles(RoleSlug::Admin);
    Cache::forget('telegram_store.stars.usd_rub');
    $this->usdRub = 82.13;
    $this->invoices = [];
    Http::fake(function (Request $request) {
        if (str_starts_with($request->url(), 'https://www.cbr-xml-daily.ru/')) {
            return Http::response(['Valute' => ['USD' => ['Value' => $this->usdRub]]]);
        }
        if (str_ends_with($request->url(), '/createInvoiceLink')) {
            $this->invoices[] = $request->data();

            return Http::response(['ok' => true, 'result' => 'https://t.me/$invoice'.count($this->invoices)]);
        }

        return Http::response(['ok' => true, 'result' => ['message_id' => 77]]);
    });

    $this->press = fn (string $data) => app(UpdateRouter::class)->handle([
        'update_id' => 2,
        'callback_query' => [
            'id' => 'cb', 'data' => $data, 'from' => ['id' => STARS_BUYER, 'first_name' => 'B'],
            'message' => ['message_id' => 50, 'chat' => ['id' => STARS_BUYER, 'type' => 'private'], 'text' => 'screen'],
        ],
    ]);
    $this->preCheckout = fn (TelegramStoreOrder $order, int $amount, int $from = STARS_BUYER) => app(UpdateRouter::class)->handle([
        'update_id' => 3,
        'pre_checkout_query' => ['id' => 'pcq', 'from' => ['id' => $from], 'currency' => 'XTR', 'total_amount' => $amount, 'invoice_payload' => $order->public_id],
    ]);
    $this->pay = fn (TelegramStoreOrder $order, int $amount, string $charge = 'charge-1') => app(UpdateRouter::class)->handle([
        'update_id' => 4,
        'message' => [
            'message_id' => 11, 'from' => ['id' => STARS_BUYER, 'first_name' => 'B'], 'chat' => ['id' => STARS_BUYER, 'type' => 'private'],
            'successful_payment' => ['currency' => 'XTR', 'total_amount' => $amount, 'invoice_payload' => $order->public_id, 'telegram_payment_charge_id' => $charge, 'provider_payment_charge_id' => ''],
        ],
    ]);
    $this->calls = fn (string $method) => collect(Http::recorded())->map(fn ($pair) => $pair[0])
        ->filter(fn (Request $request) => str_ends_with($request->url(), '/'.$method))->values();

    app(UpdateRouter::class)->handle(['update_id' => 1, 'message' => ['message_id' => 10, 'from' => ['id' => STARS_BUYER, 'first_name' => 'B'], 'chat' => ['id' => STARS_BUYER, 'type' => 'private'], 'text' => '/start']]);
    $this->order = app(OrderService::class)->create(
        TelegramStoreCustomer::query()->where('telegram_user_id', STARS_BUYER)->sole(), 'month1');
});

it('prices Stars so that Telegram\'s payout keeps the full ruble price', function () {
    $price = app(StarsPrice::class);
    // 0.013 $ × 82.13 ₽ × 0.93 ≈ 0.993 ₽ per Star.
    expect($price->stars(590))->toBe(600)
        ->and($price->stars(1190))->toBe(1200)
        ->and($price->stars(2360))->toBe(2380)
        ->and($price->stars(0))->toBe(0);
    foreach ([590, 1190, 1770, 2120, 2360] as $rub) {
        expect($price->stars($rub) * $price->rubPerStar())->toBeGreaterThanOrEqual($rub);
    }

    // The CBR lookup fails: the configured rate.
    Cache::forget('telegram_store.stars.usd_rub');
    $this->usdRub = 'oops';
    expect($price->usdRub())->toBe(82.0);

    // A fixed rate wins over the lookup.
    config(['telegram_store.stars.rub_per_star' => 1.2]);
    expect($price->stars(590))->toBe(500);
});

it('offers Stars next to the card and completes the order when the Stars arrive', function () {
    $order = $this->order;
    ($this->press)('order:'.$order->public_id);
    $buttons = collect(($this->calls)('sendMessage')->merge(($this->calls)('editMessageText'))->last()['reply_markup']['inline_keyboard'])->flatten(1);
    expect($buttons->pluck('callback_data'))->toContain('pay:stars:'.$order->public_id)
        ->and($buttons->pluck('text')->implode(' '))->toContain('600 ⭐');

    ($this->press)('pay:stars:'.$order->public_id);
    expect($this->invoices)->toHaveCount(1)
        ->and($this->invoices[0]['currency'])->toBe('XTR')
        ->and($this->invoices[0]['prices'][0]['amount'])->toBe(600)
        ->and($this->invoices[0]['payload'])->toBe($order->public_id);
    $order->refresh();
    expect($order->payment_provider)->toBe('stars')
        ->and($order->payment_amount_stars)->toBe(600)
        ->and($order->payment_url)->toBe('https://t.me/$invoice1');

    // Pressing again reuses the open invoice.
    ($this->press)('pay:stars:'.$order->public_id);
    expect($this->invoices)->toHaveCount(1);

    ($this->preCheckout)($order, 600);
    expect(($this->calls)('answerPreCheckoutQuery')->last()['ok'])->toBeTrue();

    ($this->pay)($order, 600);
    $order->refresh();
    expect($order->status)->toBe(TelegramStoreOrder::PAID)
        ->and($order->payment_provider)->toBe('stars')
        ->and($order->payment_reference)->toBe('charge-1')
        ->and($order->payment_amount_stars)->toBe(600)
        ->and(($this->calls)('refundStarPayment'))->toHaveCount(0);
    // The code went to the buyer.
    expect(($this->calls)('sendMessage')->pluck('text')->implode("\n"))->toContain('Ваш код активации');

    // Telegram repeats the update: nothing happens twice.
    ($this->pay)($order, 600);
    expect(($this->calls)('refundStarPayment'))->toHaveCount(0);
});

it('refuses a charge for another buyer, a changed amount or a closed order', function () {
    $order = $this->order;
    ($this->press)('pay:stars:'.$order->public_id);
    $order->refresh();

    ($this->preCheckout)($order, 590);
    expect(($this->calls)('answerPreCheckoutQuery')->last()['ok'])->toBeFalse();
    ($this->preCheckout)($order, 600, from: 4444);
    expect(($this->calls)('answerPreCheckoutQuery')->last()['ok'])->toBeFalse();

    $order->update(['expires_at' => now()->subMinute()]);
    ($this->preCheckout)($order, 600);
    $answer = ($this->calls)('answerPreCheckoutQuery')->last();
    expect($answer['ok'])->toBeFalse()->and($answer['error_message'])->toContain('истекло');
});

it('refunds Stars paid for an order that is already paid', function () {
    $order = $this->order;
    ($this->press)('pay:stars:'.$order->public_id);
    $order->refresh();
    ($this->pay)($order, 600, 'charge-1');
    ($this->pay)($order->refresh(), 600, 'charge-2');

    $refund = ($this->calls)('refundStarPayment');
    expect($refund)->toHaveCount(1)
        ->and($refund[0]['telegram_payment_charge_id'])->toBe('charge-2')
        ->and($refund[0]['user_id'])->toBe(STARS_BUYER)
        ->and($order->refresh()->payment_reference)->toBe('charge-1');
});

it('shows card and Stars revenue apart in the statistics', function () {
    $order = $this->order;
    ($this->press)('pay:stars:'.$order->public_id);
    ($this->pay)($order->refresh(), 600);

    $card = app(OrderService::class)->create(TelegramStoreCustomer::query()->where('telegram_user_id', STARS_BUYER)->sole(), 'month3');
    app(OrderService::class)->complete($card, 'platega', settled: true, reference: 'tx');

    $text = app(AdminHandler::class)->stats('1')->text;
    expect($text)->toContain('💳 Карта/СБП: 1 · <b>1 190₽</b>')
        ->and($text)->toContain('⭐ Stars: 1 · <b>600 ⭐</b> (≈ 590₽)');
});
