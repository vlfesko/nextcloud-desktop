<?php

declare(strict_types=1);

// SPDX-License-Identifier: AGPL-3.0-or-later

namespace OCA\MacAttributes\BackgroundJob;

use OCA\MacAttributes\Db\AttributeStore;
use OCP\AppFramework\Utility\ITimeFactory;
use OCP\BackgroundJob\TimedJob;

class RemoveOrphans extends TimedJob {
	private const DAY = 86400;

	public function __construct(
		ITimeFactory $time,
		private AttributeStore $store,
	) {
		parent::__construct($time);
		$this->setInterval(self::DAY);
		$this->setTimeSensitivity(self::TIME_INSENSITIVE);
	}

	protected function run(mixed $argument): void {
		$this->store->removeOrphans();
	}
}
