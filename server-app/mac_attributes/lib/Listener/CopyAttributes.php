<?php

declare(strict_types=1);

// SPDX-License-Identifier: AGPL-3.0-or-later

namespace OCA\MacAttributes\Listener;

use OCA\MacAttributes\Db\AttributeStore;
use OCP\EventDispatcher\Event;
use OCP\EventDispatcher\IEventListener;
use OCP\Files\Events\Node\NodeCopiedEvent;
use OCP\Files\Folder;
use OCP\Files\Node;

/** @template-implements IEventListener<NodeCopiedEvent> */
class CopyAttributes implements IEventListener {
	public function __construct(
		private AttributeStore $store,
	) {
	}

	public function handle(Event $event): void {
		if ($event instanceof NodeCopiedEvent) {
			$this->copy([$event->getSource()], [$event->getTarget()]);
		}
	}

	/**
	 * @param Node[] $sources
	 * @param Node[] $targets the copies, in the order of `$sources`
	 */
	private function copy(array $sources, array $targets): void {
		$attributes = $this->store->getMany(array_map(static fn (Node $node): int => $node->getId(), $sources));

		foreach ($sources as $index => $source) {
			$target = $targets[$index];
			$stored = $attributes[$source->getId()] ?? null;

			if ($stored !== null) {
				$this->store->set($target->getId(), $stored);
			}

			if ($source instanceof Folder && $target instanceof Folder) {
				$this->copyChildren($source, $target);
			}
		}
	}

	private function copyChildren(Folder $source, Folder $target): void {
		$copies = [];

		foreach ($target->getDirectoryListing() as $child) {
			$copies[$child->getName()] = $child;
		}

		$children = array_values(array_filter(
			$source->getDirectoryListing(),
			static fn (Node $child): bool => isset($copies[$child->getName()]),
		));

		if ($children !== []) {
			$this->copy($children, array_map(static fn (Node $child): Node => $copies[$child->getName()], $children));
		}
	}
}
