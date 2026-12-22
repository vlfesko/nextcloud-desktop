<?php

declare(strict_types=1);

// SPDX-License-Identifier: AGPL-3.0-or-later

namespace OCA\MacAttributes\Db;

use OCP\DB\Exception;
use OCP\DB\QueryBuilder\IQueryBuilder;
use OCP\IDBConnection;

/** Attributes by file id, each a JSON object as the client wrote it. A file without attributes has no row. */
class AttributeStore {
	private const TABLE = 'mac_attributes';
	private const MAX_IDS = 1000;

	public function __construct(
		private IDBConnection $db,
	) {
	}

	public function get(int $fileId): ?string {
		return $this->getMany([$fileId])[$fileId] ?? null;
	}

	/**
	 * @param int[] $fileIds
	 * @return array<int, string>
	 */
	public function getMany(array $fileIds): array {
		$found = [];

		foreach (array_chunk($fileIds, self::MAX_IDS) as $chunk) {
			$query = $this->db->getQueryBuilder();
			$result = $query->select('fileid', 'attributes')
				->from(self::TABLE)
				->where($query->expr()->in('fileid', $query->createNamedParameter($chunk, IQueryBuilder::PARAM_INT_ARRAY)))
				->executeQuery();

			while ($row = $result->fetch()) {
				$found[(int)$row['fileid']] = (string)$row['attributes'];
			}

			$result->closeCursor();
		}

		return $found;
	}

	public function set(int $fileId, ?string $attributes): void {
		if ($attributes === null) {
			$query = $this->db->getQueryBuilder();
			$query->delete(self::TABLE)
				->where($query->expr()->eq('fileid', $query->createNamedParameter($fileId, IQueryBuilder::PARAM_INT)))
				->executeStatement();

			return;
		}

		if ($this->update($fileId, $attributes) > 0 || $this->get($fileId) !== null) {
			return;
		}

		try {
			$query = $this->db->getQueryBuilder();
			$query->insert(self::TABLE)
				->values([
					'fileid' => $query->createNamedParameter($fileId, IQueryBuilder::PARAM_INT),
					'attributes' => $query->createNamedParameter($attributes),
				])
				->executeStatement();
		} catch (Exception $e) {
			if ($e->getReason() !== Exception::REASON_UNIQUE_CONSTRAINT_VIOLATION) {
				throw $e;
			}

			// Another request inserted the row in between.
			$this->update($fileId, $attributes);
		}
	}

	/** Remove the rows whose file is gone from the server, its trash included. */
	public function removeOrphans(): int {
		$removed = 0;

		do {
			$query = $this->db->getQueryBuilder();
			$result = $query->select('a.fileid')
				->from(self::TABLE, 'a')
				->leftJoin('a', 'filecache', 'f', $query->expr()->eq('a.fileid', 'f.fileid'))
				->where($query->expr()->isNull('f.fileid'))
				->setMaxResults(self::MAX_IDS)
				->executeQuery();
			$ids = array_map('intval', $result->fetchAll(\PDO::FETCH_COLUMN));
			$result->closeCursor();

			if ($ids === []) {
				break;
			}

			$delete = $this->db->getQueryBuilder();
			$removed += $delete->delete(self::TABLE)
				->where($delete->expr()->in('fileid', $delete->createNamedParameter($ids, IQueryBuilder::PARAM_INT_ARRAY)))
				->executeStatement();
		} while (count($ids) === self::MAX_IDS);

		return $removed;
	}

	private function update(int $fileId, string $attributes): int {
		$query = $this->db->getQueryBuilder();

		return $query->update(self::TABLE)
			->set('attributes', $query->createNamedParameter($attributes))
			->where($query->expr()->eq('fileid', $query->createNamedParameter($fileId, IQueryBuilder::PARAM_INT)))
			->executeStatement();
	}
}
