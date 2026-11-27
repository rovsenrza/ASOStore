<?php

namespace App\Services\TelegramStore\Payments;

use App\Models\TelegramStoreOrder;
use App\Services\TelegramStore\Bot\Format;
use App\Services\TelegramStore\Bot\Messenger;
use App\Services\TelegramStore\Bot\Screen;
use App\Services\TelegramStore\CompletedOrder;
use App\Services\TelegramStore\OrderFulfillment;
use App\Services\TelegramStore\OrderService;
use App\Services\TelegramStore\TelegramApi;
use App\Services\TelegramStore\TelegramApiException;
use Illuminate\Support\Facades\Log;
use Throwable;

/**
 * Bot orders paid in Telegram Stars (currency XTR). The bot makes an invoice link for the
 * order; Telegram asks before charging (pre_checkout_query) and reports the charge in a
 * successful_payment message, which completes the order. A charge that cannot complete its
 * order (paid twice, or the order closed with balance on it) is refunded at once.
 */
class StarsPayments
{
    public const PROVIDER = 'stars';

    public const METHOD = 'stars';

    public const CURRENCY = 'XTR';

    public function __construct(
        private readonly TelegramApi $api,
        private readonly StarsPrice $price,
        private readonly OrderService $orders,
        private readonly OrderFulfillment $fulfillment,
        private readonly Messenger $messenger,
    ) {}

    /** Stars are offered for bot orders once real payments are on (not in mock mode) and unless switched off. */
    public static function offered(): bool
    {
        return (bool) config('telegram_store.stars.enabled', true) && (string) config('telegram_store.token') !== ''
            && ! GatewayResolver::mock();
    }

    /** Stars the order would cost now. */
    public function quote(TelegramStoreOrder $order): int
    {
        return $this->price->stars($order->amount_due_rub);
    }

    /**
     * The order's invoice link: the open one while it still asks for the current amount,
     * otherwise a new one. Throws TelegramApiException when Telegram refuses.
     */
    public function invoiceUrl(TelegramStoreOrder $order): string
    {
        if ($order->payment_provider === self::PROVIDER && $order->payment_url && $order->payment_amount_stars
            && $order->payment_amount_rub === $order->amount_due_rub) {
            return $order->payment_url;
        }

        $stars = $this->quote($order);
        $brand = (string) config('telegram_store.brand', 'Ru App Store');
        $url = (string) $this->api->call('createInvoiceLink', [
            'title' => mb_substr("{$brand} · ".Format::days($order->duration_days), 0, 32),
            'description' => mb_substr('Доступ на '.Format::days($order->duration_days).", заказ #{$order->shortReference()}. Код активации придёт в чат сразу после оплаты.", 0, 255),
            'payload' => $order->public_id,
            'currency' => self::CURRENCY,
            'prices' => [['label' => mb_substr('Доступ на '.Format::days($order->duration_days), 0, 32), 'amount' => $stars]],
        ]);

        $order->update([
            'payment_method' => self::METHOD,
            'payment_provider' => self::PROVIDER,
            'payment_reference' => null,
            'payment_url' => $url,
            'payment_amount_rub' => $order->amount_due_rub,
            'payment_amount_stars' => $stars,
            'payment_expires_at' => $order->expires_at,
        ]);

        return $url;
    }

    /**
     * Telegram asks whether to charge: only for the buyer's own open order, for exactly the
     * Stars its current invoice asks.
     *
     * @param  array<string, mixed>  $query
     */
    public function preCheckout(array $query): void
    {
        $order = $this->orders->find((string) ($query['invoice_payload'] ?? ''));
        $error = match (true) {
            $order === null => 'Заказ не найден. Оформите новый в боте.',
            $order->status === TelegramStoreOrder::PAID => 'Этот заказ уже оплачен.',
            ! $order->isPayable() => 'Время на оплату заказа истекло. Оформите новый в боте.',
            (int) ($query['from']['id'] ?? 0) !== $order->telegram_user_id,
            ($query['currency'] ?? '') !== self::CURRENCY,
            $order->payment_provider !== self::PROVIDER,
            (int) ($query['total_amount'] ?? 0) !== $order->payment_amount_stars => 'Сумма заказа изменилась. Откройте заказ в боте и оплатите заново.',
            default => null,
        };

        $this->api->call('answerPreCheckoutQuery', array_filter([
            'pre_checkout_query_id' => (string) ($query['id'] ?? ''),
            'ok' => $error === null,
            'error_message' => $error,
        ], fn ($value) => $value !== null), 8);
    }

    /**
     * The charge went through. Returns the completed order when this payment paid it.
     *
     * @param  array<string, mixed>  $message  the message carrying successful_payment
     */
    public function paid(array $message): ?CompletedOrder
    {
        $payment = $message['successful_payment'] ?? [];
        $userId = (int) ($message['from']['id'] ?? 0);
        $charge = (string) ($payment['telegram_payment_charge_id'] ?? '');
        $stars = (int) ($payment['total_amount'] ?? 0);
        if (($payment['currency'] ?? '') !== self::CURRENCY || $charge === '' || $userId === 0) {
            Log::warning('Telegram payment that is not a Stars charge.', ['payment' => $payment]);

            return null;
        }

        $order = $this->orders->find((string) ($payment['invoice_payload'] ?? ''), $userId);
        if ($order === null) {
            $this->refund($userId, $charge, $stars, null, 'заказ не найден');

            return null;
        }
        if ($order->status === TelegramStoreOrder::PAID) {
            if ($order->payment_reference !== $charge) {
                $this->refund($userId, $charge, $stars, $order, 'заказ уже был оплачен');
            }

            return null;
        }
        if ($stars < (int) $order->payment_amount_stars) {
            $this->refund($userId, $charge, $stars, $order, 'сумма меньше счёта');

            return null;
        }

        $completed = $this->orders->complete($order, self::PROVIDER, settled: true, reference: $charge);
        if ($completed === null) {
            // Closed meanwhile with balance on it: closing gave the balance back, so the Stars go back too.
            $this->refund($userId, $charge, $stars, $order->refresh(), 'заказ закрыт');

            return null;
        }
        $completed->order->update(['payment_amount_stars' => $stars]);
        $this->fulfillment->deliver($completed);

        return $completed;
    }

    private function refund(int $userId, string $charge, int $stars, ?TelegramStoreOrder $order, string $reason): void
    {
        $refunded = true;
        try {
            $this->api->call('refundStarPayment', ['user_id' => $userId, 'telegram_payment_charge_id' => $charge]);
        } catch (TelegramApiException $exception) {
            report($exception);
            $refunded = false;
        } catch (Throwable $exception) {
            report($exception);
            $refunded = false;
        }

        $reference = $order ? '#'.$order->shortReference() : '';
        if ($refunded) {
            $this->messenger->notify($userId, new Screen(
                "↩️ <b>Звёзды возвращены</b>\n\nОплата {$stars} ⭐ по заказу {$reference} не понадобилась ({$reason}), звёзды уже вернулись на ваш счёт в Telegram.",
                [[Screen::button('‹ Меню', 'menu')]],
            ));
        }
        $this->messenger->notifyAdmins(new Screen(
            ($refunded ? '↩️ <b>Оплата звёздами возвращена</b>' : '⚠️ <b>Не удалось вернуть оплату звёздами</b>')
            ."\n\nПокупатель: <code>{$userId}</code>\nЗаказ: ".($order ? "<code>{$order->reference()}</code>" : '—')
            ."\nСумма: {$stars} ⭐ · причина: ".e($reason)
            ."\nПлатёж: <code>".e($charge).'</code>'
            .($refunded ? '' : "\n\nВерните звёзды вручную (refundStarPayment) или выдайте код."),
        ));
    }
}
