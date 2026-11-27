<?php

namespace App\Models;

use Illuminate\Database\Eloquent\Model;
use Illuminate\Database\Eloquent\Relations\BelongsTo;
use Illuminate\Support\Carbon;

/**
 * PENDING → REVIEW (customer says they paid) → PAID, or CANCELLED / EXPIRED /
 * REJECTED. Balance held by an order goes back when it does not complete.
 *
 * Bot orders carry the Telegram chat; website orders (Platega) carry user_id
 * instead, and the paid access goes straight onto that account.
 *
 * @property string $public_id
 * @property int|null $user_id
 * @property int|null $renew_user_id
 * @property int|null $telegram_user_id
 * @property int|null $chat_id
 * @property string|null $payment_provider
 * @property string|null $payment_reference
 * @property string|null $payment_url
 * @property int|null $payment_amount_rub
 * @property int|null $payment_amount_stars
 * @property Carbon|null $payment_expires_at
 * @property int $price_rub
 * @property int $discount_rub
 * @property int $balance_used_rub
 * @property int $amount_due_rub
 * @property int $duration_days
 * @property string $status
 * @property Carbon $expires_at
 * @property Carbon|null $paid_at
 */
class TelegramStoreOrder extends Model
{
    public const PENDING = 'PENDING';

    public const REVIEW = 'REVIEW';

    public const PAID = 'PAID';

    public const CANCELLED = 'CANCELLED';

    public const EXPIRED = 'EXPIRED';

    public const REJECTED = 'REJECTED';

    protected $guarded = ['id'];

    protected $hidden = ['activation_code', 'payment_url'];

    protected function casts(): array
    {
        return [
            'telegram_user_id' => 'integer',
            'chat_id' => 'integer',
            'duration_days' => 'integer',
            'price_rub' => 'integer',
            'discount_rub' => 'integer',
            'promo_code_id' => 'integer',
            'balance_used_rub' => 'integer',
            'amount_due_rub' => 'integer',
            'referral_bonus_rub' => 'integer',
            'reviewed_by' => 'integer',
            'user_id' => 'integer',
            'renew_user_id' => 'integer',
            'payment_amount_rub' => 'integer',
            'payment_amount_stars' => 'integer',
            'expires_at' => 'datetime',
            'paid_at' => 'datetime',
            'payment_expires_at' => 'datetime',
        ];
    }

    /** @return BelongsTo<TelegramStoreCustomer, $this> */
    public function customer(): BelongsTo
    {
        return $this->belongsTo(TelegramStoreCustomer::class, 'customer_id');
    }

    /** @return BelongsTo<User, $this> */
    public function user(): BelongsTo
    {
        return $this->belongsTo(User::class);
    }

    /**
     * The account a bot order extends.
     *
     * @return BelongsTo<User, $this>
     */
    public function renewUser(): BelongsTo
    {
        return $this->belongsTo(User::class, 'renew_user_id');
    }

    /**
     * The iPhone this order extends (access is paid per iPhone); null with add_device (a new
     * iPhone on the account) or for a code the buyer redeems by hand.
     *
     * @return BelongsTo<Device, $this>
     */
    public function renewDevice(): BelongsTo
    {
        return $this->belongsTo(Device::class, 'renew_device_id');
    }

    public function isRenewal(): bool
    {
        return $this->renew_user_id !== null;
    }

    /** Bought on the website: no Telegram chat to message. */
    public function isWeb(): bool
    {
        return $this->user_id !== null && $this->chat_id === null;
    }

    /** @return BelongsTo<TelegramStorePromoCode, $this> */
    public function promoCode(): BelongsTo
    {
        return $this->belongsTo(TelegramStorePromoCode::class, 'promo_code_id');
    }

    public function isPayable(): bool
    {
        return $this->status === self::PENDING && $this->expires_at->isFuture();
    }

    /** Full ULID, upper-case, as shown to customers and admins. */
    public function reference(): string
    {
        return strtoupper($this->public_id);
    }

    public function shortReference(): string
    {
        return substr($this->reference(), -8);
    }
}
