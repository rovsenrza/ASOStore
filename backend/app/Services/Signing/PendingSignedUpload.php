<?php

namespace App\Services\Signing;

use App\Models\PipelineJob;
use App\Models\SignedBuild;
use Illuminate\Support\Facades\Cache;

/**
 * A signed build received from a runner and hashed, not yet written to object storage.
 * Owns the temporary file: persist() or discard() closes and removes it.
 */
final class PendingSignedUpload
{
    private bool $closed = false;

    /**
     * @param  resource  $temporary
     */
    public function __construct(
        private readonly SigningService $signing,
        private readonly PipelineJob $job,
        public readonly SignedBuild $build,
        private readonly string $path,
        private readonly string $format,
        public readonly string $sha256,
        public readonly int $size,
        private $temporary,
        private readonly string $temporaryPath,
    ) {}

    /** @return array{sha256: string, size_bytes: int} */
    public function summary(): array
    {
        return ['sha256' => $this->sha256, 'size_bytes' => $this->size];
    }

    /** Marks the upload as in flight, so the runner's result waits for persist() to finish. */
    public function markPending(): void
    {
        Cache::put(SigningService::uploadStateKey($this->build), 'pending', now()->addHour());
    }

    /** Runs once: a terminating callback may be called again by a long-lived app (tests, Octane). */
    public function persist(): void
    {
        if ($this->closed) {
            return;
        }
        $key = SigningService::uploadStateKey($this->build);
        try {
            $this->signing->persistSignedFile($this->job, $this->build, $this->path, $this->format, $this->sha256, $this->size, $this->temporary);
            if (Cache::get($key) === 'pending') {
                Cache::put($key, 'done', now()->addHour());
            }
        } catch (\Throwable $exception) {
            if (Cache::get($key) === 'pending') {
                Cache::put($key, 'failed', now()->addHour());
            }
            throw $exception;
        } finally {
            $this->discard();
        }
    }

    public function discard(): void
    {
        if ($this->closed) {
            return;
        }
        $this->closed = true;
        fclose($this->temporary);
        @unlink($this->temporaryPath);
    }
}
