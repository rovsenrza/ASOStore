<?php

return [

    /*
    |--------------------------------------------------------------------------
    | Default Filesystem Disk
    |--------------------------------------------------------------------------
    |
    | Here you may specify the default filesystem disk that should be used
    | by the framework. The "local" disk, as well as a variety of cloud
    | based disks are available to your application for file storage.
    |
    */

    'default' => env('FILESYSTEM_DISK', 'local'),

    /*
    |--------------------------------------------------------------------------
    | Filesystem Disks
    |--------------------------------------------------------------------------
    |
    | Below you may configure as many filesystem disks as necessary, and you
    | may even configure multiple disks for the same driver. Examples for
    | most supported storage drivers are configured here for reference.
    |
    | Supported drivers: "local", "ftp", "sftp", "s3"
    |
    */

    'disks' => [

        'local' => [
            'driver' => 'local',
            'root' => storage_path('app/private'),
            'serve' => true,
            'throw' => false,
            'report' => false,
        ],

        'public' => [
            'driver' => 'local',
            'root' => storage_path('app/public'),
            'url' => rtrim(env('APP_URL', 'http://localhost'), '/').'/storage',
            'visibility' => 'public',
            'throw' => false,
            'report' => false,
        ],

        // IPAs: local disk, or the S3 bucket (Contabo Object Storage) with ARTIFACTS_DRIVER=s3.
        // Rows keep storage_disk = 'artifacts' either way (it is immutable), so switching moves the files, not the rows.
        'artifacts' => env('ARTIFACTS_DRIVER', 'local') === 's3' ? [
            'driver' => 's3',
            'key' => env('AWS_ACCESS_KEY_ID'),
            'secret' => env('AWS_SECRET_ACCESS_KEY'),
            'region' => env('AWS_DEFAULT_REGION', 'default'),
            'bucket' => env('AWS_BUCKET'),
            'endpoint' => env('AWS_ENDPOINT'),
            'use_path_style_endpoint' => env('AWS_USE_PATH_STYLE_ENDPOINT', true),
            'root' => env('ARTIFACTS_S3_ROOT', ''),
            // Contabo answers SlowDown under load; back off and retry instead of failing the upload.
            'retries' => ['mode' => 'adaptive', 'max_attempts' => (int) env('S3_MAX_ATTEMPTS', 8)],
            // Multipart: the SDK default (5 MB parts, 3 at a time) reached ~1 MB/s on Contabo; 64 MB parts,
            // 8 at a time, ~5 MB/s (measured 2026-11-21). Parts are read from the file, not buffered.
            'options' => ['part_size' => 64 * 1024 * 1024, 'concurrency' => 8],
            'visibility' => 'private',
            'throw' => true,
            'report' => true,
        ] : [
            'driver' => 'local',
            'root' => env('ARTIFACTS_PATH', storage_path('app/artifacts')),
            'visibility' => 'private',
            'throw' => true,
            'report' => true,
        ],

        // Signed builds (signed/<public_id>.ipa): re-creatable from the originals, so they may live in
        // object storage while the originals stay on the local disk. SIGNED_BUILDS_DRIVER=s3 moves them;
        // otherwise they share the artifacts root. Hot builds are served from ArtifactFileCache.
        'signed' => env('SIGNED_BUILDS_DRIVER', env('ARTIFACTS_DRIVER', 'local')) === 's3' ? [
            'driver' => 's3',
            'key' => env('SIGNED_S3_ACCESS_KEY_ID', env('AWS_ACCESS_KEY_ID')),
            'secret' => env('SIGNED_S3_SECRET_ACCESS_KEY', env('AWS_SECRET_ACCESS_KEY')),
            'region' => env('SIGNED_S3_REGION', env('AWS_DEFAULT_REGION', 'default')),
            'bucket' => env('SIGNED_S3_BUCKET', env('AWS_BUCKET')),
            'endpoint' => env('SIGNED_S3_ENDPOINT', env('AWS_ENDPOINT')),
            'use_path_style_endpoint' => true,
            'root' => env('SIGNED_S3_ROOT', ''),
            // Contabo answers SlowDown under load; back off and retry instead of failing the upload.
            'retries' => ['mode' => 'adaptive', 'max_attempts' => (int) env('S3_MAX_ATTEMPTS', 8)],
            // Multipart: the SDK default (5 MB parts, 3 at a time) reached ~1 MB/s on Contabo; 64 MB parts,
            // 8 at a time, ~5 MB/s (measured 2026-11-21). Parts are read from the file, not buffered.
            'options' => ['part_size' => 64 * 1024 * 1024, 'concurrency' => 8],
            'visibility' => 'private',
            'throw' => true,
            'report' => true,
        ] : [
            'driver' => 'local',
            'root' => env('ARTIFACTS_PATH', storage_path('app/artifacts')),
            'visibility' => 'private',
            'throw' => true,
            'report' => true,
        ],

        // Bucket copy of the catalog originals (same keys as on the artifacts disk): backup + cold tier.
        'artifacts_cold' => [
            'driver' => 's3',
            'key' => env('AWS_ACCESS_KEY_ID'),
            'secret' => env('AWS_SECRET_ACCESS_KEY'),
            'region' => env('AWS_DEFAULT_REGION', 'default'),
            'bucket' => env('AWS_BUCKET'),
            'endpoint' => env('AWS_ENDPOINT'),
            'use_path_style_endpoint' => env('AWS_USE_PATH_STYLE_ENDPOINT', true),
            'root' => env('ARTIFACTS_COLD_ROOT', ''),
            // Contabo answers SlowDown under load; back off and retry instead of failing the upload.
            'retries' => ['mode' => 'adaptive', 'max_attempts' => (int) env('S3_MAX_ATTEMPTS', 8)],
            // Multipart: the SDK default (5 MB parts, 3 at a time) reached ~1 MB/s on Contabo; 64 MB parts,
            // 8 at a time, ~5 MB/s (measured 2026-11-21). Parts are read from the file, not buffered.
            'options' => ['part_size' => 64 * 1024 * 1024, 'concurrency' => 8],
            'visibility' => 'private',
            'throw' => true,
            'report' => true,
        ],

        's3' => [
            'driver' => 's3',
            'key' => env('AWS_ACCESS_KEY_ID'),
            'secret' => env('AWS_SECRET_ACCESS_KEY'),
            'region' => env('AWS_DEFAULT_REGION'),
            'bucket' => env('AWS_BUCKET'),
            'url' => env('AWS_URL'),
            'endpoint' => env('AWS_ENDPOINT'),
            'use_path_style_endpoint' => env('AWS_USE_PATH_STYLE_ENDPOINT', false),
            'throw' => false,
            'report' => false,
        ],

    ],

    /*
    |--------------------------------------------------------------------------
    | Symbolic Links
    |--------------------------------------------------------------------------
    |
    | Here you may configure the symbolic links that will be created when the
    | `storage:link` Artisan command is executed. The array keys should be
    | the locations of the links and the values should be their targets.
    |
    */

    'links' => [
        public_path('storage') => storage_path('app/public'),
    ],

];
