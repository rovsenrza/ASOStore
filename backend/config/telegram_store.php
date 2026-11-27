<?php

$ids = fn (string $key) => array_values(array_filter(array_map('trim', explode(',', (string) env($key, '')))));

return [
    'token' => env('TELEGRAM_STORE_BOT_TOKEN'),
    // Optional: skips the getMe lookup used to build referral links.
    'bot_username' => env('TELEGRAM_STORE_BOT_USERNAME'),
    'brand' => env('TELEGRAM_STORE_BRAND', 'Ru App Store'),

    // Mock mode: testers simulate a payment and the order completes for real
    // (activation code, referral bonus). Everyone else is told payments open soon.
    'mock_payments' => filter_var(env('TELEGRAM_STORE_MOCK_PAYMENTS', false), FILTER_VALIDATE_BOOL),
    'admin_ids' => $ids('TELEGRAM_STORE_ADMIN_IDS'),
    'tester_ids' => $ids('TELEGRAM_STORE_TESTER_IDS'),

    // Manual mode: each configured link is a payment method; an admin confirms the payment.
    'payments' => [
        'card' => env('TELEGRAM_STORE_CARD_URL'),
        'sbp' => env('TELEGRAM_STORE_SBP_URL'),
        'paypal' => env('TELEGRAM_STORE_PAYPAL_URL'),
    ],

    // Telegram Stars (XTR): the price in Stars is worked out from the ruble price so that what
    // Fragment pays out for them (usd_per_star, Telegram's developer rate) still brings the full
    // ruble price after margin_percent for the TON → ruble exchange and the 21-day hold.
    // The buyer pays the Stars' own markup. usd_rub is only the fallback for the CBR daily rate.
    'stars' => [
        'enabled' => filter_var(env('TELEGRAM_STORE_STARS', true), FILTER_VALIDATE_BOOL),
        'usd_per_star' => (float) env('TELEGRAM_STORE_STARS_USD', 0.013),
        'usd_rub' => (float) env('TELEGRAM_STORE_STARS_USD_RUB', 82),
        'margin_percent' => (float) env('TELEGRAM_STORE_STARS_MARGIN', 7),
        'round_to' => (int) env('TELEGRAM_STORE_STARS_ROUND', 10),
        // Fixed rubles per Star, net; when set, the exchange rate above is not looked up.
        'rub_per_star' => env('TELEGRAM_STORE_STARS_RUB_PER_STAR') !== null ? (float) env('TELEGRAM_STORE_STARS_RUB_PER_STAR') : null,
    ],

    'order_ttl_minutes' => (int) env('TELEGRAM_STORE_ORDER_TTL_MINUTES', 30),
    'display_timezone' => env('TELEGRAM_STORE_TIMEZONE', 'Europe/Moscow'),

    // Defaults; admins change prices and the referral share from the bot (telegram_store_settings).
    'plans' => [
        'month1' => ['months' => 1, 'days' => 30, 'price' => 590],
        'month3' => ['months' => 3, 'days' => 90, 'price' => 1190],
        'month6' => ['months' => 6, 'days' => 180, 'price' => 1770],
        'month9' => ['months' => 9, 'days' => 270, 'price' => 2120],
        'month12' => ['months' => 12, 'days' => 365, 'price' => 2360],
    ],
    'referral_percent' => 15,

    'support_url' => env('TELEGRAM_STORE_SUPPORT_URL'),
    'news_url' => env('TELEGRAM_STORE_NEWS_URL'),
    // Customers must subscribe to this channel (@username or t.me link) before buying; empty = no gate.
    // The bot must be an admin of the channel to see its members.
    'required_channel' => env('TELEGRAM_STORE_REQUIRED_CHANNEL'),
    'activation_url' => env('TELEGRAM_STORE_ACTIVATION_URL'),
    // Every bot message is this image with the screen as its caption; empty or missing file = text messages.
    // Interactive HTML widgets (Bot API 10.4) for /start and /admin; false = the plain menus only.
    'widgets' => filter_var(env('TELEGRAM_STORE_WIDGETS', true), FILTER_VALIDATE_BOOL),
    'welcome_banner' => env('TELEGRAM_STORE_WELCOME_BANNER', base_path('../front/public/assets/banners/ru-app-store-telegram-welcome.jpg')),
];
