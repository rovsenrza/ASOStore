<?php

namespace App\Services\Clones;

use App\Models\AppClone;
use GdImage;
use Illuminate\Http\UploadedFile;
use Illuminate\Support\Facades\Storage;

/**
 * A clone's home-screen icon. The uploaded square picture is rendered to the four sizes the runner
 * writes into the IPA (scripts/rebrand-ipa.py ICON_FILES) and stored content-addressed:
 * `clones/<public_id>/<sha256>/<name>` on the artifacts disk. A build is keyed on the sha256, so one
 * already signed keeps the icon it was made with when the clone's icon changes afterwards.
 * The 180 px one is also published on the public disk, where the app and the install manifest load it.
 */
class CloneIcons
{
    /** The smallest source side (px) accepted: the largest rendered icon. */
    public const MIN_SIDE = 180;

    public const MAX_BYTES = 5 * 1024 * 1024;

    /** The largest source side (px). Decoding allocates width x height x 4 bytes, so a small file of a huge picture must be refused from its header, before any decode. */
    public const MAX_SIDE = 4096;

    /** @var array<string, int> File name => side in px. */
    private const SIZES = [
        'RuStoreIcon60x60@2x.png' => 120,
        'RuStoreIcon60x60@3x.png' => 180,
        'RuStoreIcon76x76@2x~ipad.png' => 152,
        'RuStoreIcon83.5x83.5@2x~ipad.png' => 167,
    ];

    /** The file shown in the app: the 3x iPhone icon. */
    private const PUBLIC_FILE = 'RuStoreIcon60x60@3x.png';

    /**
     * Null when the file is a usable icon, else why not (Russian, shown to the customer).
     */
    public static function problem(UploadedFile $file): ?string
    {
        $size = @getimagesize((string) $file->getRealPath());
        if ($size === false || ! in_array($size[2], [IMAGETYPE_PNG, IMAGETYPE_JPEG], true)) {
            return 'Подходят только PNG и JPEG.';
        }
        if ($file->getSize() > self::MAX_BYTES) {
            return 'Файл больше 5 МБ.';
        }
        if ($size[0] !== $size[1]) {
            return 'Иконка должна быть квадратной.';
        }
        if ($size[0] < self::MIN_SIDE) {
            return 'Иконка слишком маленькая: нужно не меньше '.self::MIN_SIDE.' px.';
        }
        if ($size[0] > self::MAX_SIDE) {
            return 'Иконка слишком большая: нужно не больше '.self::MAX_SIDE.' px по стороне.';
        }

        return null;
    }

    /**
     * Renders and stores the icon, then points the clone at it. The files are written first, so a
     * clone never refers to an icon that is not there.
     */
    public function store(AppClone $clone, UploadedFile $file): void
    {
        $source = @imagecreatefromstring((string) file_get_contents((string) $file->getRealPath()));
        if (! $source instanceof GdImage) {
            throw new \InvalidArgumentException('The icon cannot be read.');
        }

        $rendered = [];
        foreach (self::SIZES as $name => $side) {
            $rendered[$name] = $this->render($source, $side);
        }
        $sha = hash('sha256', implode('', $rendered));
        $directory = "clones/{$clone->public_id}/{$sha}";

        $artifacts = Storage::disk('artifacts');
        foreach ($rendered as $name => $png) {
            $artifacts->put("{$directory}/{$name}", $png);
        }
        Storage::disk('public')->put(self::publicPath($clone, $sha), $rendered[self::PUBLIC_FILE]);

        $previous = $clone->icon_sha256;
        $clone->forceFill(['icon_path' => $directory, 'icon_sha256' => $sha])->save();
        if ($previous !== null && $previous !== $sha) {
            Storage::disk('public')->delete(self::publicPath($clone, $previous));
        }
    }

    /** The original icon again. The rendered files stay: builds already signed with them are keyed on them. */
    public function reset(AppClone $clone): void
    {
        $this->forgetPublic($clone);
        $clone->forceFill(['icon_path' => null, 'icon_sha256' => null])->save();
    }

    /** Removes the copy the app loads; for a clone that is deleted. */
    public function forgetPublic(AppClone $clone): void
    {
        if ($clone->icon_sha256 !== null) {
            Storage::disk('public')->delete(self::publicPath($clone, $clone->icon_sha256));
        }
    }

    /**
     * The public URL of the icon a build was keyed on (its rebrand_icon_sha256), for the install manifest.
     * The clone's current icon is already public; an older one, whose public copy went when the icon
     * changed, is published again from the build's rendered files. Null when those are gone too.
     */
    public static function urlFor(AppClone $clone, string $sha): ?string
    {
        if ($sha === $clone->icon_sha256) {
            return $clone->iconUrl();
        }
        $public = Storage::disk('public');
        $path = self::publicPath($clone, $sha);
        if (! $public->exists($path)) {
            $artifacts = Storage::disk('artifacts');
            $source = "clones/{$clone->public_id}/{$sha}/".self::PUBLIC_FILE;
            $bytes = $artifacts->exists($source) ? $artifacts->get($source) : null;
            if (! is_string($bytes) || $bytes === '') {
                return null;
            }
            $public->put($path, $bytes);
        }

        return $public->url($path);
    }

    public static function publicPath(AppClone $clone, string $sha): string
    {
        return "clones/{$clone->public_id}/{$sha}.png";
    }

    private function render(GdImage $source, int $side): string
    {
        $target = imagecreatetruecolor($side, $side);
        // iOS rounds the corners itself and shows transparency as black: flatten onto white.
        imagefill($target, 0, 0, (int) imagecolorallocate($target, 255, 255, 255));
        imagecopyresampled($target, $source, 0, 0, 0, 0, $side, $side, imagesx($source), imagesy($source));

        ob_start();
        imagepng($target, null, 6);

        return (string) ob_get_clean();
    }
}
