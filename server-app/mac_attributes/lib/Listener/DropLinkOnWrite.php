<?php

declare(strict_types=1);

// SPDX-License-Identifier: AGPL-3.0-or-later

namespace OCA\MacAttributes\Listener;

use OCA\MacAttributes\Dav\PendingAttributes;
use OCA\MacAttributes\Db\AttributeStore;
use OCP\EventDispatcher\Event;
use OCP\EventDispatcher\IEventListener;
use OCP\Files\Events\Node\NodeWrittenEvent;

/**
 * A symbolic link written to by a client which does not know of links, such as the web editor, is a plain file from
 * then on. An upload which carries attributes sets them instead.
 *
 * @template-implements IEventListener<NodeWrittenEvent>
 */
class DropLinkOnWrite implements IEventListener {
	public function __construct(
		private AttributeStore $store,
		private PendingAttributes $pending,
	) {
	}

	public function handle(Event $event): void {
		if (!$event instanceof NodeWrittenEvent) {
			return;
		}

		$id = $event->getNode()->getId();

		if ($this->pending->attributes !== null) {
			$this->store->set($id, $this->pending->attributes);

			return;
		}

		$attributes = json_decode($this->store->get($id) ?? '{}', true);

		if (isset($attributes['link'])) {
			unset($attributes['link']);
			$this->store->set($id, $attributes === [] ? null : json_encode($attributes, JSON_THROW_ON_ERROR));
		}
	}
}
