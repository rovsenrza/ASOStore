<?php

namespace App\Http\Controllers\Api\V1\Customer;

use App\Enums\ErrorCode;
use App\Enums\InstallationStatus;
use App\Exceptions\ApiException;
use App\Http\Controllers\Controller;
use App\Http\Resources\CloneResource;
use App\Http\Responses\ApiResponse;
use App\Models\AppClone;
use App\Models\CatalogApp;
use App\Models\Device;
use App\Models\Installation;
use App\Services\Clones\CloneAvailability;
use App\Services\Clones\CloneIcons;
use App\Services\Devices\CurrentDevice;
use App\Services\Installations\InstallationService;
use App\Services\Signing\CompatShim;
use Illuminate\Database\UniqueConstraintViolationException;
use Illuminate\Http\JsonResponse;
use Illuminate\Http\Request;
use Illuminate\Http\Response;
use Illuminate\Http\UploadedFile;
use Illuminate\Support\Facades\Storage;
use Illuminate\Validation\ValidationException;
use Throwable;

/**
 * Per-device app clones: own bundle ID, name and icon, installed like the app itself.
 * A clone belongs to the calling device; another device's clones answer 404.
 */
class CloneController extends Controller
{
    public const NAME_MAX = 30;

    public function __construct(
        private readonly InstallationService $installations,
        private readonly CurrentDevice $devices,
        private readonly CloneIcons $icons,
        private readonly CompatShim $shim,
    ) {}

    public function index(Request $request, string $app): JsonResponse
    {
        $device = $this->enabledDevice($request);
        $model = $this->visibleApp($app);

        $clones = AppClone::query()
            ->with('app.publishedArtifact')
            ->where(['user_id' => $request->user()->id, 'device_id' => $device->id, 'app_id' => $model->id])
            ->orderBy('number')
            ->get();

        return ApiResponse::ok(CloneResource::collection($clones)->resolve($request));
    }

    public function store(Request $request, string $app): JsonResponse
    {
        $device = $this->enabledDevice($request);
        $model = $this->visibleApp($app);
        $user = $request->user();

        // The same access rules, and codes, as POST /apps/{id}/prepare.
        if ($device->user_id !== $user->id) {
            throw new ApiException(ErrorCode::DeviceNotEligible);
        }
        $this->installations->assertSubscribed($user, $device);

        $name = $this->name($request, required: false);
        $icon = $this->icon($request);

        $this->assertCloneable($model);
        // The original must be on the phone first: its shim carries the keychain isolation the clone relies on.
        $installed = Installation::query()
            ->where(['device_id' => $device->id, 'app_id' => $model->id, 'status' => InstallationStatus::Delivered->value])
            ->whereNull('app_clone_id')
            ->exists();
        if (! $installed) {
            throw new ApiException(ErrorCode::AppNotInstalled);
        }

        $clone = $this->create($device, $model, $request, $name ?? mb_substr($model->name, 0, self::NAME_MAX));
        try {
            if ($name === null) {
                $clone->forceFill(['display_name' => $this->defaultName($model, $clone)])->save();
            }
            if ($icon !== null) {
                $this->icons->store($clone, $icon);
            }
            $installation = $this->installations->prepare($user, $device, $model, $clone);
        } catch (Throwable $e) {
            // Nothing was installed: leave no half-made clone behind, and keep its number free.
            $this->discard($clone);

            throw $e;
        }

        return ApiResponse::ok([
            'clone' => CloneResource::make($clone->refresh())->resolve($request),
            'installation' => $this->installations->present($installation->refresh()),
        ], $installation->status === InstallationStatus::Preparing ? 202 : 200);
    }

    public function update(Request $request, string $clone): JsonResponse
    {
        $device = $this->enabledDevice($request);
        $model = $this->owned($request, $device, $clone);

        // A multipart PATCH that PHP did not parse arrives empty: say so instead of answering 200 with no change.
        if (! $request->exists('display_name') && ! $request->hasFile('icon') && ! $request->exists('icon') && ! $request->exists('reset_icon')) {
            throw ValidationException::withMessages(['display_name' => ['Укажите, что изменить: название, иконку или возврат иконки.']]);
        }
        $name = $this->name($request, required: false);
        $icon = $this->icon($request);

        if ($name !== null) {
            $model->forceFill(['display_name' => $name])->save();
        }
        // A new picture wins over "back to the original icon". Either takes effect on the clone's next prepare.
        if ($icon !== null) {
            $this->icons->store($model, $icon);
        } elseif ($request->boolean('reset_icon')) {
            $this->icons->reset($model);
        }

        return ApiResponse::ok(CloneResource::make($model->refresh())->resolve($request));
    }

    public function destroy(Request $request, string $clone): Response
    {
        $model = $this->owned($request, $this->enabledDevice($request), $clone);
        $this->icons->forgetPublic($model);
        $model->delete();

        return response()->noContent();
    }

    public function prepare(Request $request, string $clone): JsonResponse
    {
        $device = $this->enabledDevice($request);
        $model = $this->owned($request, $device, $clone);
        $app = CatalogApp::query()->visibleToCustomers()->whereKey($model->app_id)->firstOrFail();
        $this->assertCloneable($app);

        $installation = $this->installations->prepare($request->user(), $device, $app, $model);

        return ApiResponse::ok(
            $this->installations->present($installation->refresh()),
            $installation->status === InstallationStatus::Preparing ? 202 : 200,
        );
    }

    /**
     * The storefront app and apps on the shim's skip list cannot be cloned. An app with no
     * published build is left to prepare, which answers ARTIFACT_NOT_INSTALLABLE.
     */
    private function assertCloneable(CatalogApp $app): void
    {
        $artifact = $app->publishedArtifact;
        if ($app->is_storefront || ($artifact !== null && $this->shim->cloneUnsupportedReason($artifact) !== null)) {
            throw new ApiException(ErrorCode::CloneUnsupported);
        }
    }

    /**
     * Creates the next clone. Concurrent requests can pick the same number; the unique index
     * refuses the second, which then tries once more with the number after it.
     */
    private function create(Device $device, CatalogApp $app, Request $request, string $name): AppClone
    {
        try {
            return AppClone::nextFor($device, $app, $request->user(), $name);
        } catch (UniqueConstraintViolationException) {
            try {
                return AppClone::nextFor($device, $app, $request->user(), $name);
            } catch (UniqueConstraintViolationException) {
                throw new ApiException(ErrorCode::Conflict, 'Не удалось создать клон. Повторите попытку.');
            }
        }
    }

    private function discard(AppClone $clone): void
    {
        $this->icons->forgetPublic($clone);
        Storage::disk('artifacts')->deleteDirectory("clones/{$clone->public_id}");
        $clone->forceDelete();
    }

    private function defaultName(CatalogApp $app, AppClone $clone): string
    {
        $suffix = ' '.$clone->number;

        return mb_substr($app->name, 0, self::NAME_MAX - mb_strlen($suffix)).$suffix;
    }

    /**
     * The trimmed display name, or null when the request does not carry one. 1–30 characters, no \p{Cc}.
     */
    private function name(Request $request, bool $required): ?string
    {
        if (! $request->exists('display_name')) {
            if ($required) {
                throw ValidationException::withMessages(['display_name' => ['Укажите название.']]);
            }

            return null;
        }
        $raw = $request->input('display_name');
        // Only control characters (\p{Cc}: C0, DEL, C1) go, as the runner refuses exactly those; format
        // characters such as the zero-width joiner inside an emoji stay.
        $name = is_string($raw) ? trim((string) preg_replace('/\p{Cc}/u', '', $raw)) : '';
        if ($name === '' || mb_strlen($name) > self::NAME_MAX) {
            throw ValidationException::withMessages(['display_name' => ['Название — от 1 до '.self::NAME_MAX.' символов.']]);
        }

        return $name;
    }

    private function icon(Request $request): ?UploadedFile
    {
        if (! $request->hasFile('icon')) {
            if ($request->exists('icon') && $request->input('icon') !== null && $request->input('icon') !== '') {
                throw ValidationException::withMessages(['icon' => ['Загрузите изображение.']]);
            }

            return null;
        }
        $file = $request->file('icon');
        if (! $file instanceof UploadedFile || ! $file->isValid()) {
            throw ValidationException::withMessages(['icon' => ['Не удалось загрузить файл.']]);
        }
        if (($problem = CloneIcons::problem($file)) !== null) {
            throw ValidationException::withMessages(['icon' => [$problem]]);
        }

        return $file;
    }

    private function visibleApp(string $publicId): CatalogApp
    {
        return CatalogApp::query()->visibleToCustomers()->where('public_id', strtolower($publicId))->firstOrFail();
    }

    private function owned(Request $request, Device $device, string $publicId): AppClone
    {
        return AppClone::query()
            ->where(['public_id' => strtolower($publicId), 'user_id' => $request->user()->id, 'device_id' => $device->id])
            ->firstOrFail();
    }

    /** The calling device, once clones are switched on for it (404 CLONES_DISABLED otherwise). */
    private function enabledDevice(Request $request): Device
    {
        $device = $this->devices->resolve($request) ?? throw new ApiException(ErrorCode::DeviceNotEligible);
        if (! CloneAvailability::enabledFor($device)) {
            throw new ApiException(ErrorCode::ClonesDisabled);
        }

        return $device;
    }
}
