<?php

namespace App\Models;

use Illuminate\Database\Eloquent\Model;

/**
 * An App ID a team has at Apple, with Apple's resource ID for it (BundleIdResources).
 *
 * @property int $apple_team_id
 * @property string $identifier
 * @property string $resource_id
 */
class AppleBundleId extends Model
{
    protected $fillable = ['apple_team_id', 'identifier', 'resource_id'];
}
