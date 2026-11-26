<?php

namespace App\Models;

use App\Enums\AppVisibility;
use App\Enums\ArtifactStatus;
use App\Enums\SourceType;
use App\Models\Concerns\HasPublicId;
use App\Services\Seo\SeoSlugs;
use App\Support\SeoCache;
use Database\Factories\CatalogAppFactory;
use Illuminate\Database\Eloquent\Builder;
use Illuminate\Database\Eloquent\Factories\HasFactory;
use Illuminate\Database\Eloquent\Model;
use Illuminate\Database\Eloquent\Relations\BelongsTo;
use Illuminate\Database\Eloquent\Relations\HasMany;
use Illuminate\Database\Eloquent\Relations\HasOne;
use Illuminate\Database\Eloquent\Relations\MorphMany;
use Illuminate\Database\Eloquent\SoftDeletes;
use Illuminate\Support\Carbon;
use Illuminate\Support\Facades\Storage;

/**
 * A catalog listing. Named CatalogApp to avoid clashing with the App facade
 * alias; the table is "apps" as in FULL_PLAN §7.
 *
 * @property SourceType $source_type
 * @property AppVisibility $visibility
 * @property bool $is_storefront
 * @property int|null $featured_rank
 * @property Carbon|null $deleted_at
 * @property Carbon|null $updated_at
 */
class CatalogApp extends Model
{
    /** @use HasFactory<CatalogAppFactory> */
    use HasFactory, HasPublicId, SoftDeletes;

    protected $table = 'apps';

    /**
     * @var array<string, mixed>
     */
    protected $attributes = [
        'visibility' => 'DRAFT',
        'age_rating' => '4+',
        'is_storefront' => false,
    ];

    protected $fillable = [
        'slug', 'name', 'subtitle', 'description', 'seo_about', 'bundle_identifier', 'app_store_id', 'category_id', 'publisher_id',
        'source_type', 'visibility', 'age_rating', 'icon_path', 'banner_path', 'is_storefront', 'web_hidden', 'featured_rank',
        'support_url', 'privacy_url', 'imported_by_user_id', 'delta_builds_at',
    ];

    protected function casts(): array
    {
        return [
            'source_type' => SourceType::class,
            'visibility' => AppVisibility::class,
            'is_storefront' => 'boolean',
            'web_hidden' => 'boolean',
            'delta_builds_at' => 'datetime',
            'featured_rank' => 'integer',
        ];
    }

    protected static function booted(): void
    {
        // A listing gets its public page address once published, and keeps it after renames.
        static::saving(function (CatalogApp $app) {
            if ($app->seo_slug === null && $app->visibility === AppVisibility::Published && filled($app->name)) {
                $app->seo_slug = app(SeoSlugs::class)->unique($app->name, $app->id);
            }
        });

        // Publishing, editing or hiding a listing changes public pages (its own, its category,
        // related apps on others): drop the rendered SEO cache. Customers' private imports never show.
        $flushSeo = function (CatalogApp $app) {
            if (($app->getAttributes()['imported_by_user_id'] ?? null) === null) {
                SeoCache::flush();
            }
        };
        static::saved($flushSeo);
        static::deleted($flushSeo);
    }

    /** The public, indexable page of a published listing. */
    public function seoUrl(): ?string
    {
        return $this->seo_slug !== null ? config('seo.base_url').'/apps/'.$this->seo_slug : null;
    }

    /**
     * @return BelongsTo<AppCategory, $this>
     */
    public function category(): BelongsTo
    {
        return $this->belongsTo(AppCategory::class, 'category_id');
    }

    /**
     * @return BelongsTo<AppPublisher, $this>
     */
    public function publisher(): BelongsTo
    {
        return $this->belongsTo(AppPublisher::class, 'publisher_id');
    }

    /**
     * @return HasMany<AppVersion, $this>
     */
    public function versions(): HasMany
    {
        return $this->hasMany(AppVersion::class, 'app_id');
    }

    /**
     * @return HasOne<AppVersion, $this>
     */
    public function latestVersion(): HasOne
    {
        return $this->hasOne(AppVersion::class, 'app_id')->ofMany([
            'released_at' => 'max',
            'id' => 'max',
        ]);
    }

    /**
     * @return HasMany<AppScreenshot, $this>
     */
    public function screenshots(): HasMany
    {
        return $this->hasMany(AppScreenshot::class, 'app_id')->orderBy('sort_order')->orderBy('id');
    }

    /**
     * @return HasMany<Installation, $this>
     */
    public function installations(): HasMany
    {
        return $this->hasMany(Installation::class, 'app_id');
    }

    public function iconUrl(): ?string
    {
        return $this->icon_path ? Storage::disk('public')->url($this->icon_path) : null;
    }

    /** The wide picture of the Home banner card; set in the admin, never a screenshot. */
    public function bannerUrl(): ?string
    {
        return $this->banner_path ? Storage::disk('public')->url($this->banner_path) : null;
    }

    /**
     * Jobs about the app itself, e.g. the download of a link import.
     *
     * @return MorphMany<PipelineJob, $this>
     */
    public function pipelineJobs(): MorphMany
    {
        return $this->morphMany(PipelineJob::class, 'subject');
    }

    /**
     * @return HasMany<AppArtifact, $this>
     */
    public function artifacts(): HasMany
    {
        return $this->hasMany(AppArtifact::class, 'app_id');
    }

    /**
     * @return HasOne<AppArtifact, $this>
     */
    public function publishedArtifact(): HasOne
    {
        return $this->hasOne(AppArtifact::class, 'app_id')
            ->ofMany(['id' => 'max'], fn (Builder $query) => $query->where('status', ArtifactStatus::Published->value));
    }

    /**
     * Listings customers may see.
     *
     * @param  Builder<CatalogApp>  $query
     */
    public function scopeVisibleToCustomers(Builder $query): void
    {
        $query->where('visibility', AppVisibility::Published->value);
    }

    /**
     * Apps that received an update, the latest to reach the store first. A listing's first
     * version is not an update, so a new app shows under "new", not here. Ordered by when the
     * version was added to the store (created_at), not the vendor's release date: an old release
     * uploaded today is today's update for our customers.
     *
     * @param  Builder<CatalogApp>  $query
     */
    public function scopeUpdatedFirst(Builder $query): void
    {
        $query->has('versions', '>=', 2)
            ->withMax('versions', 'created_at')
            ->orderByDesc('versions_max_created_at')
            ->orderByDesc('id');
    }

    /**
     * Adds `downloads`: how many devices received this app, optionally since a moment. Counts
     * every delivered installation, also those an update or a lapsed plan later expired.
     *
     * @param  Builder<CatalogApp>  $query
     */
    public function scopeWithDownloads(Builder $query, ?\DateTimeInterface $since = null): void
    {
        if ($query->getQuery()->columns === null) {
            $query->select($query->getModel()->getTable().'.*');
        }
        $query->selectSub(
            Installation::query()
                ->selectRaw('count(distinct device_id)')
                ->whereColumn('installations.app_id', $query->getModel()->getTable().'.id')
                ->whereNotNull('delivered_at')
                ->when($since !== null, fn ($installations) => $installations->where('delivered_at', '>=', $since)),
            'downloads',
        );
    }

    /**
     * Listings with a public web page: published catalog apps, not the storefront itself and not
     * customers' private imports.
     *
     * @param  Builder<CatalogApp>  $query
     */
    public function scopePubliclyListed(Builder $query): void
    {
        $query->visibleToCustomers()
            ->where('is_storefront', false)
            ->where('web_hidden', false)
            ->whereNull('imported_by_user_id')
            ->whereNotNull('seo_slug')
            ->whereHas('category', fn (Builder $category) => $category->where('slug', '!=', 'imported'));
    }

    /**
     * Listings a customer may be pointed to from another app's page: published catalog apps,
     * not the storefront itself and not customers' private imports. Unlike `publiclyListed`,
     * web-hidden listings count: they are hidden from the site, not from the app.
     *
     * @param  Builder<CatalogApp>  $query
     */
    public function scopePubliclyBrowsable(Builder $query): void
    {
        $query->visibleToCustomers()
            ->where('is_storefront', false)
            ->whereNull('imported_by_user_id')
            ->whereHas('category', fn (Builder $category) => $category->where('slug', '!=', 'imported'));
    }

    /** Whether this listing has a public web page (the instance form of `publiclyListed`). */
    public function isPubliclyListed(): bool
    {
        return $this->visibility === AppVisibility::Published
            && ! $this->is_storefront
            && ! $this->web_hidden
            && $this->imported_by_user_id === null
            && $this->seo_slug !== null
            && $this->category?->slug !== 'imported';
    }

    /**
     * The customer who imported this app, for a customer-imported listing (IPA from Files or a link).
     *
     * @return BelongsTo<User, $this>
     */
    public function importer(): BelongsTo
    {
        return $this->belongsTo(User::class, 'imported_by_user_id');
    }
}
