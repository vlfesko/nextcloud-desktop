<?php

declare(strict_types=1);

// SPDX-License-Identifier: AGPL-3.0-or-later

namespace OCA\MacAttributes\AppInfo;

use OCA\DAV\Events\SabrePluginAddEvent;
use OCA\MacAttributes\Listener\AddDavPlugin;
use OCA\MacAttributes\Listener\CopyAttributes;
use OCA\MacAttributes\Listener\DropLinkOnWrite;
use OCP\AppFramework\App;
use OCP\AppFramework\Bootstrap\IBootContext;
use OCP\AppFramework\Bootstrap\IBootstrap;
use OCP\AppFramework\Bootstrap\IRegistrationContext;
use OCP\Files\Events\Node\NodeCopiedEvent;
use OCP\Files\Events\Node\NodeWrittenEvent;

class Application extends App implements IBootstrap {
	public const APP_ID = 'mac_attributes';

	public function __construct() {
		parent::__construct(self::APP_ID);
	}

	public function register(IRegistrationContext $context): void {
		$context->registerEventListener(SabrePluginAddEvent::class, AddDavPlugin::class);
		$context->registerEventListener(NodeCopiedEvent::class, CopyAttributes::class);
		$context->registerEventListener(NodeWrittenEvent::class, DropLinkOnWrite::class);
	}

	public function boot(IBootContext $context): void {
	}
}
