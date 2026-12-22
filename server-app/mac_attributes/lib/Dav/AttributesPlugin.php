<?php

declare(strict_types=1);

// SPDX-License-Identifier: AGPL-3.0-or-later

namespace OCA\MacAttributes\Dav;

use OCA\DAV\Connector\Sabre\Directory;
use OCA\DAV\Connector\Sabre\Node;
use OCA\MacAttributes\Db\AttributeStore;
use Sabre\DAV\Exception\BadRequest;
use Sabre\DAV\ICollection;
use Sabre\DAV\INode;
use Sabre\DAV\PropFind;
use Sabre\DAV\PropPatch;
use Sabre\DAV\Server;
use Sabre\DAV\ServerPlugin;
use Sabre\HTTP\RequestInterface;
use Sabre\HTTP\ResponseInterface;

/**
 * The attributes of a file as one WebDAV property holding a JSON object, empty for a file without any.
 *
 * A write changes the ETag, so the other clients of the file learn of it. An upload and the creation of a folder
 * can carry the attributes in a header (Base64 of the JSON), so no listing between two requests shows a symbolic link as
 * an ordinary file or a package as a folder. They are stored while the file is written and once more, with a new ETag,
 * after the request.
 */
class AttributesPlugin extends ServerPlugin {
	public const PROPERTY = '{https://fesko.dev/ns}mac-attributes';
	public const HEADER = 'X-Mac-Attributes';
	private const MAX_BYTES = 262144;

	private Server $server;

	/** @var array<int, ?string> */
	private array $preloaded = [];

	public function __construct(
		private AttributeStore $store,
		private PendingAttributes $pending,
	) {
	}

	public function initialize(Server $server): void {
		$this->server = $server;
		$server->xml->namespaceMap['https://fesko.dev/ns'] = 'fx';
		$server->on('preloadCollection', $this->preloadCollection(...));
		$server->on('propFind', $this->propFind(...));
		$server->on('propPatch', $this->propPatch(...));
		foreach (['PUT', 'MKCOL'] as $method) {
			$server->on('beforeMethod:' . $method, $this->beforeCreation(...));
			$server->on('afterMethod:' . $method, $this->afterCreation(...));
		}
	}

	private function preloadCollection(PropFind $propFind, ICollection $collection): void {
		if (!$collection instanceof Directory || $propFind->getStatus(self::PROPERTY) === null) {
			return;
		}

		$ids = [];

		foreach ($collection->getChildren() as $child) {
			if ($child instanceof Node) {
				$ids[] = (int)$child->getId();
			}
		}

		$this->preloaded = $this->store->getMany($ids) + array_fill_keys($ids, null) + $this->preloaded;
	}

	private function propFind(PropFind $propFind, INode $node): void {
		if (!$node instanceof Node) {
			return;
		}

		$propFind->handle(self::PROPERTY, function () use ($node): string {
			$id = (int)$node->getId();
			$attributes = array_key_exists($id, $this->preloaded) ? $this->preloaded[$id] : $this->store->get($id);

			return $attributes ?? '';
		});
	}

	private function propPatch(string $path, PropPatch $propPatch): void {
		$node = $this->server->tree->getNodeForPath($path);

		if (!$node instanceof Node) {
			return;
		}

		$propPatch->handle(self::PROPERTY, function (?string $value) use ($node): int {
			$attributes = self::normalized($value ?? '');

			if ($attributes === false) {
				return 400;
			}

			if (!$node->getFileInfo()->isUpdateable()) {
				return 403;
			}

			// The client learns the ETag its own change led to, not one another client caused since.
			$this->server->httpResponse->setHeader('OC-ETag', '"' . $this->write($node, $attributes) . '"');

			return $attributes === null ? 204 : 200;
		});
	}

	private function beforeCreation(RequestInterface $request): void {
		if ($request->getHeader(self::HEADER) === null) {
			return;
		}

		$attributes = $this->headerAttributes($request);

		if ($attributes === false) {
			throw new BadRequest('The attributes are not a Base64 encoded JSON object.');
		}

		$this->pending->attributes = $attributes;
	}

	private function afterCreation(RequestInterface $request, ResponseInterface $response): void {
		if ($request->getHeader(self::HEADER) === null || $response->getStatus() >= 300) {
			return;
		}

		$node = $this->server->tree->getNodeForPath($request->getPath());

		if (!$node instanceof Node) {
			return;
		}

		$etag = '"' . $this->write($node, $this->headerAttributes($request) ?: null) . '"';
		$response->setHeader('ETag', $etag);
		$response->setHeader('OC-ETag', $etag);
	}

	private function headerAttributes(RequestInterface $request): string|false|null {
		$json = base64_decode((string)$request->getHeader(self::HEADER), true);

		return $json === false ? false : self::normalized($json);
	}

	/** The JSON to store, null for no attributes, false for a value which is not a JSON object. */
	private static function normalized(string $json): string|false|null {
		if (trim($json) === '') {
			return null;
		}

		if (strlen($json) > self::MAX_BYTES) {
			return false;
		}

		$value = json_decode($json);

		if (!$value instanceof \stdClass) {
			return false;
		}

		return (array)$value === [] ? null : $json;
	}

	/** Store the attributes and give the file and its parents new ETags. Returns the file's one. */
	private function write(Node $node, ?string $attributes): string {
		$info = $node->getFileInfo();
		$id = (int)$info->getId();
		$this->store->set($id, $attributes);
		$this->preloaded[$id] = $attributes;

		$etag = bin2hex(random_bytes(16));
		$storage = $info->getStorage();
		$path = $info->getInternalPath();
		$storage->getCache()->update($id, ['etag' => $etag]);
		$storage->getUpdater()->propagate($path, time());

		return $etag;
	}
}
