<?php

namespace Database\Factories;

use App\Models\AppClone;
use App\Models\CatalogApp;
use App\Models\Device;
use App\Models\User;
use Illuminate\Database\Eloquent\Factories\Factory;

/**
 * @extends Factory<AppClone>
 */
class AppCloneFactory extends Factory
{
    protected $model = AppClone::class;

    public function definition(): array
    {
        return [
            'user_id' => User::factory(),
            'device_id' => Device::factory(),
            'app_id' => CatalogApp::factory(),
            'number' => 2,
            'display_name' => fake()->words(2, true),
        ];
    }
}
