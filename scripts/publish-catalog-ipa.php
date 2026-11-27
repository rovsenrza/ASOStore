<?php

declare(strict_types=1);

// Publishes one IPA into the catalog like an operator would: stores it, inspects it, approves and
// publishes it, as a new version of an existing listing (--app=ID) or as a new listing (--name …).
// Run on the server as the storefront user:
//
//   sudo -u storefront php scripts/publish-catalog-ipa.php FILE.ipa --app=11 --as-is-shim --keep-bundle
//   sudo -u storefront php scripts/publish-catalog-ipa.php FILE.ipa --name="Т-Инвестиции" \
//       --subtitle="На экране: InContextDiary" --publisher="АО «ТБанк»" --category=russkie-prilozheniya \
//       --description-file=desc.txt --icon-url=https://… --icon-from-app=81 --as-is-shim --keep-bundle
//
// --as-is-shim  the build is only re-signed, plus the App-Group/keychain shim (CompatShim::asIsWithShim)
// --keep-bundle the app keeps seeing its original bundle ID after re-signing (KeptBundleIds)
// --supersede   appbank re-releases a bank app under a new disguise bundle ID each time; a listing may
//               hold only one live bundle ID, so with --app this revokes and purge-marks the listing's
//               current live builds (the files stay on disk for rollback) before the new one is inspected.
// Clean the IPA first (tools/ipa-cleaner): «as is» publishes the file byte for byte.

use App\Enums\AppVisibility;
use App\Enums\ArtifactStatus;
use App\Enums\SourceType;
use App\Models\AppArtifact;
use App\Models\AppCategory;
use App\Models\AppPublisher;
use App\Models\CatalogApp;
use App\Models\User;
use App\Enums\ArtifactStatus as Status;
use App\Services\Artifacts\ArtifactInspectionService;
use App\Services\Artifacts\ArtifactReviewService;
use App\Services\Audit\Actor;
use App\Services\Audit\AuditService;
use App\Services\Catalog\CatalogImageService;
use App\Services\Catalog\TeamEligibilityGranter;
use App\Services\Signing\KeptBundleIds;
use Illuminate\Contracts\Console\Kernel;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Http;
use Illuminate\Support\Facades\Storage;
use Illuminate\Support\Str;

require __DIR__.'/../backend/vendor/autoload.php';
$app = require __DIR__.'/../backend/bootstrap/app.php';
$app->make(Kernel::class)->bootstrap();

$file = null;
$opt = [];
foreach (array_slice($argv, 1) as $argument) {
    if (preg_match('/^--([a-z-]+)(?:=(.*))?$/s', $argument, $match) === 1) {
        $opt[$match[1]] = $match[2] ?? true;
    } else {
        $file = $argument;
    }
}
if ($file === null || ! is_file($file) || (! isset($opt['app']) && ! isset($opt['name']))) {
    fwrite(STDERR, "Usage: php scripts/publish-catalog-ipa.php FILE.ipa (--app=ID | --name=… --category=slug --publisher=…) [--subtitle=…] [--description-file=…] [--icon-url=…|--icon-file=…|--icon-from-app=ID] [--supersede] [--as-is-shim] [--keep-bundle]\n");
    exit(2);
}

$operator = User::findOrFail(1);
$audit = $app->make(AuditService::class);

$sha = hash_file('sha256', $file);
if (AppArtifact::where('sha256', $sha)->whereNotIn('status', [ArtifactStatus::Rejected->value, ArtifactStatus::InspectionFailed->value])->exists()) {
    fwrite(STDERR, "This file is already in the catalog.\n");
    exit(1);
}

$catalog = isset($opt['app'])
    ? CatalogApp::findOrFail((int) $opt['app'])
    : DB::transaction(function () use ($opt, $operator, $audit): CatalogApp {
        $slug = 'op-'.Str::lower(Str::random(16));
        $catalog = CatalogApp::create([
            'slug' => $slug,
            'name' => mb_substr((string) $opt['name'], 0, 100),
            'subtitle' => isset($opt['subtitle']) ? mb_substr((string) $opt['subtitle'], 0, 150) : null,
            'description' => isset($opt['description-file']) ? trim((string) file_get_contents($opt['description-file'])) : null,
            'bundle_identifier' => 'com.ruappstore.'.str_replace('-', '', $slug),
            'category_id' => AppCategory::where('slug', $opt['category'] ?? 'russkie-prilozheniya')->firstOrFail()->id,
            'publisher_id' => AppPublisher::firstOrCreate(['name' => (string) ($opt['publisher'] ?? 'Разработчик не указан')])->id,
            'source_type' => SourceType::CustomerProvided,
            'visibility' => AppVisibility::Draft,
        ]);
        $audit->record('app.imported', $catalog, after: ['name' => $catalog->name, 'rights_confirmed_by_customer' => true], actor: Actor::user($operator));

        return $catalog;
    });

// Appbank's new disguise bundle ID differs from the listing's current one. The listing may hold only
// one live bundle ID, so retire the current live builds first: revoke them (installs stop serving the
// old one) and mark them purged (so the inspection's one-bundle-per-listing check excludes them). The
// files stay on disk; delete them by hand once the new build is confirmed.
if (isset($opt['supersede']) && isset($opt['app'])) {
    $review = $app->make(ArtifactReviewService::class);
    $live = AppArtifact::query()->where('app_id', $catalog->id)
        ->whereIn('status', [Status::Published->value, Status::Ready->value])
        ->whereNull('purged_at')->where('bundle_identifier', '!=', null)->get();
    foreach ($live as $old) {
        if ($old->bundle_identifier === null) {
            continue;
        }
        $review->revoke($old, $operator, 'Superseded by appbank re-release under a new bundle ID.');
        $old->forceFill(['purged_at' => now()])->save();
        echo "SUPERSEDED old build {$old->id} ({$old->bundle_identifier}): revoked, purge-marked (file kept)\n";
    }
}

$relative = 'originals/'.substr($sha, 0, 2).'/'.$sha.'.ipa';
Storage::disk('artifacts')->put($relative, fopen($file, 'rb'));
$artifact = DB::transaction(function () use ($catalog, $sha, $file, $relative, $operator, $audit): AppArtifact {
    $artifact = AppArtifact::create([
        'app_id' => $catalog->id,
        'sha256' => $sha,
        'size_bytes' => filesize($file),
        'storage_disk' => 'artifacts',
        'storage_path' => $relative,
        'original_filename' => basename($file),
        'source_type' => SourceType::CustomerProvided,
        'uploaded_by' => $operator->id,
        'declaration_version' => (string) config('storefront.quick_publish.declaration_version', '2026-09-draft'),
        'declaration_accepted_at' => now(),
        'status' => ArtifactStatus::Uploaded,
    ]);
    $audit->record('artifact.uploaded', $artifact, after: ['sha256' => $sha, 'size_bytes' => filesize($file)], actor: Actor::user($operator));

    return $artifact;
});

// Listed before signing can start, so the very first build is already «as is + shim».
if (isset($opt['as-is-shim'])) {
    $list = (string) config('storefront.signing.as_is_shim_file');
    file_put_contents($list, $sha.PHP_EOL, FILE_APPEND | LOCK_EX);
}

$app->make(ArtifactInspectionService::class)->inspect($artifact);
$artifact->refresh();
if ($artifact->status !== ArtifactStatus::ProvenanceReview) {
    fwrite(STDERR, "HELD {$artifact->public_id}: {$artifact->status->value}\n".json_encode($artifact->inspection['problems'] ?? $artifact->inspection['errors'] ?? null, JSON_UNESCAPED_UNICODE)."\n");
    exit(1);
}
if (isset($opt['keep-bundle']) && $artifact->bundle_identifier) {
    $app->make(KeptBundleIds::class)->add((string) $artifact->bundle_identifier);
}

$app->make(TeamEligibilityGranter::class)->grantFor($catalog, $operator, 'Operator publish; signing with our own bundle ID.');
$review = $app->make(ArtifactReviewService::class);
$review->approve($artifact, $operator, 'Operator publish: cleaned of injected promotions, inspected bundle and version.', [
    'source_verified' => true,
    'distribution_rights_confirmed' => true,
    'inspection_report_reviewed' => true,
], false);
$review->publish($artifact->refresh(), $operator);

// A new listing: an icon from a URL, or the icon of another listing (same brand).
if ($catalog->refresh()->icon_path === null) {
    $images = $app->make(CatalogImageService::class);
    if (isset($opt['icon-file']) || isset($opt['icon-url'])) {
        $bytes = isset($opt['icon-file'])
            ? (string) file_get_contents((string) $opt['icon-file'])
            : Http::timeout(30)->get((string) $opt['icon-url'])->throw()->body();
        $temporary = 'catalog-import/op-'.Str::lower((string) Str::ulid()).'.png';
        Storage::disk('public')->put($temporary, $bytes);
        $icon = $images->optimizeStoredIcon($temporary, $catalog->public_id);
        Storage::disk('public')->delete($temporary);
        if ($icon !== null) {
            $catalog->forceFill(['icon_path' => $icon['path']])->save();
        }
    } elseif (isset($opt['icon-from-app'])) {
        $source = CatalogApp::findOrFail((int) $opt['icon-from-app'])->icon_path;
        if ($source) {
            $temporary = 'catalog-import/op-'.Str::lower((string) Str::ulid()).'.'.pathinfo($source, PATHINFO_EXTENSION);
            Storage::disk('public')->copy($source, $temporary);
            $icon = $images->optimizeStoredIcon($temporary, $catalog->public_id);
            Storage::disk('public')->delete($temporary);
            if ($icon !== null) {
                $catalog->forceFill(['icon_path' => $icon['path']])->save();
            }
        }
    }
}
if ($catalog->refresh()->visibility !== AppVisibility::Published) {
    $catalog->forceFill(['visibility' => AppVisibility::Published])->save();
}

$artifact->refresh();
echo "PUBLISHED app={$catalog->id} «{$catalog->name}» {$artifact->bundle_identifier} v{$artifact->version} artifact={$artifact->id}"
    .(isset($opt['as-is-shim']) ? ' as-is+shim' : '').(isset($opt['keep-bundle']) ? ' kept-bundle' : '')."\n";
