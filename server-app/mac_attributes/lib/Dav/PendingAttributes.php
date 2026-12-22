<?php

declare(strict_types=1);

// SPDX-License-Identifier: AGPL-3.0-or-later

namespace OCA\MacAttributes\Dav;

/** The attributes the current upload carries in its header, for the listener which stores them as soon as the file is written. */
class PendingAttributes {
	public ?string $attributes = null;
}
