<?php

declare(strict_types=1);

// SPDX-License-Identifier: AGPL-3.0-or-later

namespace OCA\MacAttributes\Migration;

use Closure;
use OCP\DB\ISchemaWrapper;
use OCP\DB\Types;
use OCP\Migration\IOutput;
use OCP\Migration\SimpleMigrationStep;

class Version000100Date20261222000000 extends SimpleMigrationStep {
	public function changeSchema(IOutput $output, Closure $schemaClosure, array $options): ?ISchemaWrapper {
		/** @var ISchemaWrapper $schema */
		$schema = $schemaClosure();

		if ($schema->hasTable('mac_attributes')) {
			return null;
		}

		$table = $schema->createTable('mac_attributes');
		$table->addColumn('fileid', Types::BIGINT, ['notnull' => true, 'unsigned' => true]);
		$table->addColumn('attributes', Types::TEXT, ['notnull' => true]);
		$table->setPrimaryKey(['fileid']);

		return $schema;
	}
}
