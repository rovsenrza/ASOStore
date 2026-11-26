<?php

namespace App\Services\InstantCerts;

use App\Models\ExternalCertificate;
use App\Services\Signing\ProvisioningProfile;
use Illuminate\Support\Facades\Cache;
use Illuminate\Support\Facades\Http;
use Illuminate\Support\Facades\Log;
use Illuminate\Support\Facades\Process;
use Throwable;

/**
 * Asks Apple (OCSP) whether an instant certificate's signing certificate is revoked: the answer
 * that decides whether the customer's apps still open, whatever the reseller's records say.
 *
 * On 2026-11-19/20 the reseller stopped listing eleven certificates; the hourly check took that
 * for a revocation and blocked those customers' installs, while Apple answered "good" for every
 * one of them and their profiles ran until 2027.
 */
class AppleOcsp
{
    public const GOOD = 'good';

    public const REVOKED = 'revoked';

    public const UNKNOWN = 'unknown';

    /** @return self::GOOD|self::REVOKED|self::UNKNOWN */
    public function status(ExternalCertificate $certificate): string
    {
        try {
            $der = $this->signingCertificate($certificate);
            if ($der === null) {
                return self::UNKNOWN;
            }
            $pem = self::pem($der);
            $parsed = openssl_x509_parse($pem);
            $info = (string) ($parsed['extensions']['authorityInfoAccess'] ?? '');
            if (preg_match('/OCSP - URI:(\S+)/', $info, $ocsp) !== 1 || preg_match('/CA Issuers - URI:(\S+)/', $info, $issuerUrl) !== 1) {
                return self::UNKNOWN;
            }
            $issuer = $this->issuerPem($issuerUrl[1]);
            if ($issuer === null) {
                return self::UNKNOWN;
            }

            return $this->ask($ocsp[1], $pem, $issuer);
        } catch (Throwable $e) {
            Log::warning('instant_cert.ocsp_failed', ['certificate' => $certificate->id, 'error' => $e->getMessage()]);

            return self::UNKNOWN;
        }
    }

    /** The DER of the certificate this profile was made for (the one with our SHA-1). */
    private function signingCertificate(ExternalCertificate $certificate): ?string
    {
        $raw = (string) $certificate->profile_encrypted;
        if (! str_contains($raw, '<plist')) {
            $raw = (string) base64_decode($raw, true);
        }
        foreach (ProvisioningProfile::parse($raw)['certificates'] ?? [] as $der) {
            if (strcasecmp(sha1($der), (string) $certificate->sha1_fingerprint) === 0) {
                return $der;
            }
        }

        return null;
    }

    private function issuerPem(string $url): ?string
    {
        $pem = Cache::remember('apple-ocsp:issuer:'.sha1($url), now()->addDays(7), function () use ($url) {
            $body = Http::timeout(20)->get($url)->throw()->body();

            return str_contains($body, 'BEGIN CERTIFICATE') ? $body : self::pem($body);
        });

        return openssl_x509_parse($pem) === false ? null : $pem;
    }

    /** @return self::GOOD|self::REVOKED|self::UNKNOWN */
    protected function ask(string $url, string $certificatePem, string $issuerPem): string
    {
        $dir = storage_path('app/private/ocsp');
        if (! is_dir($dir)) {
            mkdir($dir, 0700, true);
        }
        $cert = tempnam($dir, 'cert');
        $issuer = tempnam($dir, 'issuer');
        try {
            file_put_contents($cert, $certificatePem);
            file_put_contents($issuer, $issuerPem);
            $result = Process::timeout(40)->run(['openssl', 'ocsp', '-issuer', $issuer, '-cert', $cert, '-url', $url, '-noverify', '-timeout', '30']);
            $output = $result->output();
            if (preg_match('/^'.preg_quote($cert, '/').':\s*(good|revoked|unknown)/m', $output, $match) !== 1) {
                return self::UNKNOWN;
            }

            return match ($match[1]) {
                'good' => self::GOOD,
                'revoked' => self::REVOKED,
                default => self::UNKNOWN,
            };
        } finally {
            @unlink($cert);
            @unlink($issuer);
        }
    }

    private static function pem(string $der): string
    {
        return "-----BEGIN CERTIFICATE-----\n".chunk_split(base64_encode($der), 64, "\n")."-----END CERTIFICATE-----\n";
    }
}
