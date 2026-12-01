# frozen_string_literal: true

require 'spec_helper'

RSpec.shared_context 'with a pre-v1 table' do
  let(:connection) { ActiveRecord::Base.connection }
  let(:migration_class) do
    Class.new(ActiveRecord::Migration[ActiveRecord::Migration.current_version]) { include Uuidable::V1MigrationHelpers }
  end
  let(:migration) { migration_class.new }
  let(:record_uuid) { '01234567-89ab-4cde-8fab-0123456789ab' }
  let(:reference_uuid) { 'fedcba98-7654-4321-8fed-cba987654321' }
  let(:other_uuid) { 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee' }
  let(:columns) { connection.columns(:uuidable_conversions).map { |column| [column.name, column.limit, column.null] } }
  let(:indexes) { connection.indexes(:uuidable_conversions).to_h { |index| [index.name, [index.columns, index.unique]] } }
  let(:rows) do
    connection.select_rows(<<~SQL)
      SELECT IF(OCTET_LENGTH(uuid) = 16, BIN_TO_UUID(uuid), uuid), IF(OCTET_LENGTH(reference_uuid) = 16, BIN_TO_UUID(reference_uuid), reference_uuid)
      FROM uuidable_conversions ORDER BY id
    SQL
  end

  before do
    connection.create_table(:uuidable_conversions) do |t|
      t.uuid limit: 36, index: { name: 'conversion_uuid' }
      t.uuid :reference_uuid, limit: 36, null: true, index: { name: 'conversion_reference', unique: false }
      t.string :name
    end
    connection.execute(<<~SQL)
      INSERT INTO uuidable_conversions (uuid, reference_uuid, name)
      VALUES ('#{record_uuid}', '#{reference_uuid}', 'first'), ('#{other_uuid}', NULL, 'second')
    SQL
  end

  after { connection.drop_table(:uuidable_conversions) }

  def table_columns(table = :uuidable_conversions)
    connection.columns(table).map { |column| [column.name, column.limit, column.null] }
  end
end

RSpec.describe Uuidable::V1MigrationHelpers, :mysql do
  include_context 'with a pre-v1 table'

  let(:original_rows) { [[record_uuid, reference_uuid], [other_uuid, nil]] }
  let(:original_indexes) { { 'conversion_uuid' => [['uuid'], true], 'conversion_reference' => [['reference_uuid'], false] } }

  describe '#uuidable_migrate_uuid_columns_to_v1' do
    context 'without a column list' do
      let(:old_values) { connection.select_rows('SELECT uuid__old, reference_uuid__old FROM uuidable_conversions ORDER BY id') }

      before { migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions) }

      it 'converts every UUID column and keeps the originals' do
        expect(columns).to eq([['id', 8, false], ['uuid__old', 36, false], ['uuid', 16, false],
                               ['reference_uuid__old', 36, true], ['reference_uuid', 16, true], ['name', 255, true]])
      end

      it 'keeps the values' do
        expect(rows).to eq(original_rows)
      end

      it 'keeps the original values in the old columns' do
        expect(old_values).to eq(original_rows)
      end

      it 'rebuilds the indexes on the converted columns' do
        expect(indexes).to eq(original_indexes)
      end
    end

    context 'with a column list' do
      before { migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions, { 'reference_uuid' => { null: true } }) }

      it 'converts only the listed columns' do
        expect(columns.map(&:first)).to eq(%w[id uuid reference_uuid__old reference_uuid name])
      end
    end
  end

  describe '#uuidable_rollback_uuid_columns_from_v1' do
    before do
      migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions)
      migration.uuidable_rollback_uuid_columns_from_v1(:uuidable_conversions)
    end

    it 'restores the original columns' do
      expect(columns).to eq([['id', 8, false], ['uuid', 36, false], ['reference_uuid', 36, true], ['name', 255, true]])
    end

    it 'restores the values' do
      expect(rows).to eq(original_rows)
    end

    it 'restores the indexes' do
      expect(indexes).to eq(original_indexes)
    end
  end

  describe '#uuidable_drop_all_pre_v1_uuid_columns!' do
    before do
      # The helper walks every table of the database; keep it to this spec's table.
      allow(migration).to receive(:tables).and_return(%w[uuidable_conversions])
      migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions)
      migration.uuidable_drop_all_pre_v1_uuid_columns!
    end

    it 'drops the old columns' do
      expect(columns.map(&:first)).to eq(%w[id uuid reference_uuid name])
    end

    it 'keeps the converted values' do
      expect(rows).to eq(original_rows)
    end
  end
end

RSpec.describe Uuidable::V1MigrationHelpers, 'safety', :mysql do
  include_context 'with a pre-v1 table'

  let(:original_columns) { [['id', 8, false], ['uuid', 36, false], ['reference_uuid', 36, true], ['name', 255, true]] }
  let(:original_indexes) { { 'conversion_uuid' => [['uuid'], true], 'conversion_reference' => [['reference_uuid'], false] } }

  describe '#uuidable_migrate_uuid_columns_to_v1' do
    context 'with a column comment and index options' do
      let(:comment) { connection.columns(:uuidable_conversions).find { |column| column.name == 'uuid' }.comment }
      let(:index) { connection.indexes(:uuidable_conversions).find { |item| item.name == 'conversion_reference' } }

      before do
        connection.change_column_comment(:uuidable_conversions, :uuid, 'Public UUID')
        connection.remove_index(:uuidable_conversions, name: 'conversion_reference')
        connection.add_index(:uuidable_conversions, %i[reference_uuid name], name: 'conversion_reference',
                                                                             length: { reference_uuid: 8 }, order: { name: :desc })
        migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions)
      end

      it 'keeps the comment' do
        expect(comment).to eq('Public UUID')
      end

      it 'keeps the index options' do
        expect([index.columns, index.lengths, index.orders])
          .to eq([%w[reference_uuid name], { 'reference_uuid' => 8 }, { 'name' => :desc }])
      end
    end

    context 'with functional indexes' do
      let(:index_columns) do
        connection.select_rows(<<~SQL)
          SELECT INDEX_NAME, SEQ_IN_INDEX, COALESCE(COLUMN_NAME, EXPRESSION), NON_UNIQUE FROM information_schema.STATISTICS
          WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'uuidable_conversions' AND INDEX_NAME LIKE 'conversion_f%'
        SQL
                  .map { |name, seq, part, non_unique| [name, seq.to_i, part, non_unique.to_i] }.sort
      end
      let(:original_index_columns) do
        [['conversion_function_of_uuid', 1, 'left(`uuid`,4)', 1], ['conversion_functional', 1, 'uuid', 0],
         ['conversion_functional', 2, 'lower(`name`)', 0]]
      end

      before do
        connection.execute('CREATE UNIQUE INDEX conversion_functional ON uuidable_conversions (uuid, (LOWER(name)))')
        connection.execute('CREATE INDEX conversion_function_of_uuid ON uuidable_conversions ((LEFT(uuid, 4)))')
        migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions)
      end

      it 'rebuilds them on the converted columns' do
        expect(index_columns).to eq(original_index_columns)
      end

      context 'when rolled back' do
        before { migration.uuidable_rollback_uuid_columns_from_v1(:uuidable_conversions) }

        it 'rebuilds them on the restored columns' do
          expect(index_columns).to eq(original_index_columns)
        end
      end
    end

    context 'with an empty options hash for a nullable column' do
      before { migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions, { 'reference_uuid' => {} }) }

      it 'keeps the column nullable' do
        expect(columns).to include(['reference_uuid', 16, true])
      end
    end

    context 'with a nil default in the options' do
      before do
        migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions, { 'reference_uuid' => { null: true, default: nil } })
      end

      it 'converts the column' do
        expect(columns).to include(['reference_uuid', 16, true])
      end
    end

    context 'with an empty string in a nullable column' do
      before do
        connection.execute("UPDATE uuidable_conversions SET reference_uuid = '' WHERE name = 'second'")
        migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions)
      end

      it 'converts it to NULL' do
        expect(rows).to eq([[record_uuid, reference_uuid], [other_uuid, nil]])
      end

      context 'when rolled back' do
        before { migration.uuidable_rollback_uuid_columns_from_v1(:uuidable_conversions) }

        it 'restores the empty string' do
          expect(connection.select_values('SELECT reference_uuid FROM uuidable_conversions ORDER BY id')).to eq([reference_uuid, ''])
        end
      end
    end

    context 'with an empty string in a NOT NULL column' do
      before { connection.execute("INSERT INTO uuidable_conversions (uuid) VALUES ('')") }

      it 'fails without changing the table' do
        expect { migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions) }
          .to raise_error(Uuidable::V1Conversion::Error, /1 rows of uuidable_conversions\.uuid are empty or NULL/)
        expect([columns, indexes]).to eq([original_columns, original_indexes])
      end
    end

    context 'when a nullable column becomes NOT NULL with an empty string in it' do
      before { connection.execute("UPDATE uuidable_conversions SET reference_uuid = '' WHERE name = 'second'") }

      it 'fails without changing the table' do
        expect { migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions, { 'reference_uuid' => { null: false } }) }
          .to raise_error(Uuidable::V1Conversion::Error, /reference_uuid are empty or NULL/)
        expect([columns, indexes]).to eq([original_columns, original_indexes])
      end
    end

    context 'with a limit in the options' do
      it 'fails without changing the table' do
        expect { migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions, { 'uuid' => { limit: 32 } }) }
          .to raise_error(ArgumentError, /Unsupported options for uuid: limit/)
        expect(columns).to eq(original_columns)
      end
    end

    context 'with 16 characters that are not a UUID in a text column' do
      before do
        connection.add_column(:uuidable_conversions, :legacy_uuid, :string, limit: 36)
        connection.execute("UPDATE uuidable_conversions SET legacy_uuid = 'abcdefghijklmnop'")
      end

      it 'fails without changing the table' do
        expect { migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions, { 'legacy_uuid' => {} }, skip_type_check: true) }
          .to raise_error(ActiveRecord::StatementInvalid, /Incorrect string value/)
        expect(columns.map(&:first)).to eq(%w[id uuid reference_uuid name legacy_uuid])
      end
    end

    context 'with 16 bytes in a binary column' do
      before do
        connection.execute("UPDATE uuidable_conversions SET reference_uuid = UUID_TO_BIN('#{other_uuid}') WHERE name = 'first'")
        migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions)
      end

      it 'keeps them as the UUID' do
        expect(rows).to eq([[record_uuid, other_uuid], [other_uuid, nil]])
      end
    end

    context 'with a listed column that cannot be converted' do
      before { connection.add_column(:uuidable_conversions, :legacy_uuid, :string, limit: 36) }

      it 'fails on a misspelled name without changing the table' do
        expect { migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions, { 'uuid' => {}, 'refrence_uuid' => {} }) }
          .to raise_error(Uuidable::V1Conversion::Error, /refrence_uuid in uuidable_conversions: not a pre-v1 UUID column/)
        expect(columns.map(&:first)).to eq(%w[id uuid reference_uuid name legacy_uuid])
      end

      it 'fails on a column of another type without skip_type_check' do
        expect { migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions, { 'legacy_uuid' => {} }) }
          .to raise_error(Uuidable::V1Conversion::Error, /legacy_uuid in uuidable_conversions: .*skip_type_check/)
      end

      context 'with skip_type_check' do
        before { migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions, { 'legacy_uuid' => {} }, skip_type_check: true) }

        it 'converts it' do
          expect(columns).to include(['legacy_uuid', 16, true])
        end
      end
    end

    context 'with a listed column that an earlier run converted' do
      before do
        migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions, { 'uuid' => {} })
        migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions, { 'uuid' => {}, 'reference_uuid' => {} })
      end

      it 'converts the rest' do
        expect([columns.map(&:first), rows])
          .to eq([%w[id uuid__old uuid reference_uuid__old reference_uuid name], [[record_uuid, reference_uuid], [other_uuid, nil]]])
      end
    end

    context 'with a listed column that is 16 bytes already' do
      before do
        connection.add_column(:uuidable_conversions, :external_uuid, :binary, limit: 16)
        migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions, { 'uuid' => {}, 'external_uuid' => {} })
      end

      it 'converts the rest and leaves it alone' do
        expect(columns.map(&:first)).to eq(%w[id uuid__old uuid reference_uuid name external_uuid])
      end
    end

    { 'up' => :up, 'change' => :change }.each do |kind, method_name|
      context "when a migration with #{kind} that failed halfway is run again" do
        let(:two_tables) do
          Class.new(migration_class) do
            define_method(method_name) do
              uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions)
              uuidable_migrate_uuid_columns_to_v1(:uuidable_conversion_children, { 'parent_uuid' => {} })
            end
          end.new
        end

        before do
          connection.create_table(:uuidable_conversion_children) { |t| t.uuid :parent_uuid, limit: 36, index: false }
          connection.execute("INSERT INTO uuidable_conversion_children (parent_uuid) VALUES ('not-a-uuid')")
        end

        after { connection.drop_table(:uuidable_conversion_children) }

        it 'stops after the first table' do
          expect { two_tables.migrate(:up) }.to raise_error(ActiveRecord::StatementInvalid, /Incorrect string value: 'not-a-uuid'/)
          expect([table_columns.map(&:first), table_columns(:uuidable_conversion_children).map(&:first)])
            .to eq([%w[id uuid__old uuid reference_uuid__old reference_uuid name], %w[id parent_uuid]])
        end

        context 'when run again after the data is fixed' do
          before do
            two_tables.migrate(:up)
          rescue ActiveRecord::StatementInvalid
            connection.execute("UPDATE uuidable_conversion_children SET parent_uuid = '#{record_uuid}'")
            two_tables.migrate(:up)
          end

          it 'converts the rest' do
            expect([table_columns.map(&:first), table_columns(:uuidable_conversion_children).map(&:first)])
              .to eq([%w[id uuid__old uuid reference_uuid__old reference_uuid name], %w[id parent_uuid__old parent_uuid]])
          end
        end
      end
    end

    context 'with UUIDs that differ only in case' do
      before { connection.execute("INSERT INTO uuidable_conversions (uuid) VALUES ('#{record_uuid.upcase}')") }

      it 'fails without changing the table' do
        expect { migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions) }.to raise_error(ActiveRecord::RecordNotUnique)
        expect([columns, indexes]).to eq([original_columns, original_indexes])
      end
    end

    ['abc', 'not-a-uuid-and-longer-than-16'].each do |value|
      context "with #{value.inspect} in a UUID column" do
        before { connection.execute("UPDATE uuidable_conversions SET reference_uuid = '#{value}' WHERE name = 'second'") }

        it 'fails without changing the table' do
          expect { migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions) }
            .to raise_error(ActiveRecord::StatementInvalid, /Incorrect string value/)
          expect([columns, indexes]).to eq([original_columns, original_indexes])
        end
      end
    end

    context 'with writes during the conversion' do
      let(:late_uuid) { 'bbbbbbbb-cccc-4ddd-8eee-ffffffffffff' }

      before do
        alters = 0
        allow(connection).to receive(:execute).and_wrap_original do |execute, sql, *args, **kwargs|
          alters += 1 if sql.start_with?('ALTER TABLE')
          if alters == 2 && sql.start_with?('ALTER TABLE')
            execute.call("INSERT INTO uuidable_conversions (uuid, reference_uuid) VALUES ('#{late_uuid}', '#{record_uuid}')")
            execute.call("UPDATE uuidable_conversions SET reference_uuid = '#{other_uuid}' WHERE name = 'first'")
          end
          execute.call(sql, *args, **kwargs)
        end
        migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions)
      end

      it 'converts them as well' do
        expect(rows).to eq([[record_uuid, other_uuid], [other_uuid, nil], [late_uuid, record_uuid]])
      end
    end

    context 'with a foreign key' do
      before do
        connection.create_table(:uuidable_conversion_children) { |t| t.uuid :parent_uuid, limit: 36, index: false }
        connection.add_foreign_key(:uuidable_conversion_children, :uuidable_conversions, column: :parent_uuid, primary_key: :uuid)
      end

      after { connection.drop_table(:uuidable_conversion_children) }

      it 'refuses to convert the referenced column' do
        expect { migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions) }
          .to raise_error(Uuidable::V1Conversion::Error, /foreign key/)
        expect(columns).to eq(original_columns)
      end
    end

    context 'with a primary key in a table name qualified with the database' do
      before do
        connection.create_table(:uuidable_keyed, id: false) { |t| t.uuid limit: 36, index: false, primary_key: true }
      end

      after { connection.drop_table(:uuidable_keyed) }

      it 'refuses to convert it' do
        expect { migration.uuidable_migrate_uuid_columns_to_v1("#{connection.current_database}.uuidable_keyed") }
          .to raise_error(Uuidable::V1Conversion::Error, /primary or foreign key/)
        expect(table_columns(:uuidable_keyed)).to eq([['uuid', 36, false]])
      end
    end

    context 'when a reversible migration is rolled back' do
      let(:reversible_migration) do
        Class.new(migration_class) do
          def change
            uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions)
          end
        end.new
      end

      before do
        reversible_migration.migrate(:up)
        reversible_migration.migrate(:down)
      end

      it 'restores the original columns' do
        expect([columns, rows]).to eq([original_columns, [[record_uuid, reference_uuid], [other_uuid, nil]]])
      end
    end
  end

  describe '#uuidable_rollback_uuid_columns_from_v1' do
    context 'when a row changed without the transition callbacks' do
      before do
        migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions)
        connection.execute("UPDATE uuidable_conversions SET reference_uuid = UUID_TO_BIN('#{other_uuid}') WHERE name = 'first'")
      end

      it 'refuses to lose the change' do
        expect { migration.uuidable_rollback_uuid_columns_from_v1(:uuidable_conversions) }
          .to raise_error(Uuidable::V1Conversion::Error, /1 rows of uuidable_conversions\.reference_uuid differ/)
        expect(columns.map(&:first)).to include('reference_uuid__old')
      end
    end

    context 'when a model saved a row with a NULL UUID' do
      before do
        migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions)
        define_model('UuidableConversionRecord', 'uuidable_conversions') { uuidable }
        UuidableConversionRecord.find_by!(name: 'first').update!(reference_uuid: nil)
        migration.uuidable_rollback_uuid_columns_from_v1(:uuidable_conversions)
      end

      after { remove_models('UuidableConversionRecord') }

      it 'restores it' do
        expect(rows).to eq([[record_uuid, nil], [other_uuid, nil]])
      end
    end

    context 'with a misspelled listed column' do
      before { migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions) }

      it 'fails without changing the table' do
        expect { migration.uuidable_rollback_uuid_columns_from_v1(:uuidable_conversions, :uuid, :uuid_typo) }
          .to raise_error(Uuidable::V1Conversion::Error, /uuid_typo in uuidable_conversions: no such column/)
        expect(columns.map(&:first)).to eq(%w[id uuid__old uuid reference_uuid__old reference_uuid name])
      end
    end

    context 'with a listed column that an earlier run restored' do
      before do
        migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions)
        migration.uuidable_rollback_uuid_columns_from_v1(:uuidable_conversions, :uuid)
        migration.uuidable_rollback_uuid_columns_from_v1(:uuidable_conversions, :uuid, :reference_uuid)
      end

      it 'restores the rest' do
        expect([columns, rows]).to eq([original_columns, [[record_uuid, reference_uuid], [other_uuid, nil]]])
      end
    end

    context 'when a reversible rollback of a column of another type is reverted' do
      let(:reversible_migration) do
        Class.new(migration_class) do
          def change
            uuidable_rollback_uuid_columns_from_v1(:uuidable_conversions, :legacy_uuid)
          end
        end.new
      end

      before do
        connection.add_column(:uuidable_conversions, :legacy_uuid, :string, limit: 36)
        connection.execute("UPDATE uuidable_conversions SET legacy_uuid = '#{other_uuid}'")
        migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions, { 'legacy_uuid' => {} }, skip_type_check: true)
        reversible_migration.migrate(:up)
      end

      it 'restores the column' do
        expect(connection.columns(:uuidable_conversions).find { |column| column.name == 'legacy_uuid' }.type).to eq(:string)
      end

      context 'when migrated down' do
        before { reversible_migration.migrate(:down) }

        it 'converts it again' do
          expect(columns.last(2)).to eq([['legacy_uuid__old', 36, true], ['legacy_uuid', 16, true]])
        end
      end
    end

    context 'with a column that was created with 16 bytes' do
      before do
        connection.add_column(:uuidable_conversions, :external_uuid, :binary, limit: 16)
        migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions)
        migration.uuidable_rollback_uuid_columns_from_v1(:uuidable_conversions)
      end

      it 'leaves it alone' do
        expect(columns).to eq(original_columns + [['external_uuid', 16, true]])
      end

      context 'when a reversible rollback that lists it is migrated down' do
        let(:reversible_migration) do
          Class.new(migration_class) do
            def change
              uuidable_rollback_uuid_columns_from_v1(:uuidable_conversions, :external_uuid)
            end
          end.new
        end

        before do
          reversible_migration.migrate(:up)
          reversible_migration.migrate(:down)
        end

        it 'leaves it alone' do
          expect(columns).to eq(original_columns + [['external_uuid', 16, true]])
        end
      end
    end
  end

  describe 'a call without a column list on a partly converted table' do
    let(:change_migration) do
      Class.new(migration_class) do
        def change
          uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions)
        end
      end.new
    end
    let(:up_down_migration) do
      Class.new(migration_class) do
        def up
          uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions)
        end
      end.new
    end

    before { migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions, { 'uuid' => {} }) }

    it 'refuses to convert in change, as reverting it would restore the other columns too' do
      expect { change_migration.migrate(:up) }
        .to raise_error(Uuidable::V1Conversion::Error, /uuidable_conversions is partly converted \(uuid\)/)
      expect(columns.map(&:first)).to eq(%w[id uuid__old uuid reference_uuid name])
    end

    context 'when a migration with up converts it' do
      before { up_down_migration.migrate(:up) }

      it 'converts the remaining columns' do
        expect(columns.map(&:first)).to eq(%w[id uuid__old uuid reference_uuid__old reference_uuid name])
      end
    end
  end

  describe '#uuidable_drop_all_pre_v1_uuid_columns!' do
    before do
      allow(migration).to receive(:tables).and_return(%w[uuidable_conversions])
      connection.add_column(:uuidable_conversions, :notes__old, :string)
      migration.uuidable_migrate_uuid_columns_to_v1(:uuidable_conversions)
      migration.uuidable_drop_all_pre_v1_uuid_columns!
    end

    it 'keeps columns that are not UUIDs' do
      expect(columns.map(&:first)).to eq(%w[id uuid reference_uuid name notes__old])
    end

    context 'when a migration with change that called it is rolled back' do
      let(:change_migration) do
        Class.new(migration_class) do
          def change
            uuidable_drop_all_pre_v1_uuid_columns!
          end
        end.new
      end

      it 'fails' do
        expect { change_migration.migrate(:down) }.to raise_error(ActiveRecord::IrreversibleMigration)
      end
    end
  end
end
