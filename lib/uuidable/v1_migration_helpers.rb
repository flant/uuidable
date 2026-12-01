# frozen_string_literal: true

require 'uuidable/v1_conversion'

module Uuidable
  # Migration helpers that convert pre-v1 36-byte UUID columns to 16 bytes. Needs MySQL 8.
  # Converting and rolling back are each other's inverse, so either works inside `change`.
  module V1MigrationHelpers
    NEW_POSTFIX = '__new'
    OLD_POSTFIX = '__old'

    # Converts UUID columns to 16 bytes and keeps the original values in *__old columns.
    # @param columns_options [Hash{String, Symbol => Hash}] columns to convert, with :null or :comment overrides
    # @param opts [Hash] :limit and :skip_type_check for selecting columns, see #valid_column_for_migration?
    def uuidable_migrate_uuid_columns_to_v1(table_name, columns_options = {}, **opts)
      columns_options = columns_options.transform_keys(&:to_s)
      reversible do |direction|
        direction.up { uuidable_convert_to_v1(table_name, columns_options, opts) }
        direction.down { uuidable_restore_from_v1(table_name, columns_options.keys) }
      end
    end

    # Restores the original values from *__old columns. Refuses to run if rows changed
    # without the V1ModelMigration callbacks, because the old columns would not have them.
    def uuidable_rollback_uuid_columns_from_v1(table_name, *columns)
      columns = columns.map(&:to_s)
      reversible do |direction|
        direction.up { uuidable_restore_from_v1(table_name, columns) }
        # Listed columns had *__old pairs, so they are UUID columns whatever type they are restored to.
        direction.down { uuidable_convert_to_v1(table_name, columns.to_h { |name| [name, {}] }, { skip_type_check: columns.any? }) }
      end
    end

    def uuidable_migrate_all_pre_v1_uuid_columns!
      tables.each do |table_name|
        uuidable_migrate_uuid_columns_to_v1 table_name
      end
    end

    def uuidable_rollback_all_pre_v1_uuid_columns!
      tables.each do |table_name|
        uuidable_rollback_uuid_columns_from_v1 table_name
      end
    end

    # WARNING: this is irreversible migration! It will drop all *uuid__old columns and their indexes in all tables!
    def uuidable_drop_all_pre_v1_uuid_columns!
      raise ::ActiveRecord::IrreversibleMigration, 'the dropped *__old columns cannot be restored' if reverting?

      tables.each do |table_name|
        indexes = indexes(table_name)
        change_table table_name, bulk: true do |t|
          connection.columns(table_name).each do |column|
            next unless column.name.include?('uuid') && column.name.end_with?(OLD_POSTFIX)

            indexes.each do |ind|
              next unless ind.columns.include?(column.name)

              t.remove_index name: ind.name
            end

            t.remove column.name
          end
        end
      end
    end

    def valid_column_for_migration?(column, limit: 36, skip_type_check: false)
      column.name.include?('uuid') &&
        !column.name.include?(NEW_POSTFIX) &&
        !column.name.include?(OLD_POSTFIX) &&
        (skip_type_check || (column.type == :binary && column.limit == limit))
    end

    def indexes_with_columns(table_name, columns)
      indexes(table_name).select { |ind| (ind.columns & columns.map(&:name)).any? }
    end

    private

    # Columns an earlier run converted are skipped, so a migration that stopped halfway can run again.
    # A listed column that is 16 bytes already, as in a database built by running the migrations on 1.x, is not refused.
    def uuidable_convert_to_v1(table_name, columns_options, opts)
      converted = converted_column_names(table_name)
      all_columns = connection.columns(table_name)
      columns = all_columns.select { |column| convertible?(column, columns_options, converted, opts) }
      binary = all_columns.select { |column| valid_column_for_migration?(column, limit: 16) }.map(&:name)
      refuse_missing!(table_name, columns_options.keys - binary - columns.map(&:name),
                      'not a pre-v1 UUID column; check the name, or pass skip_type_check: true for a column of another type')
      refuse_partly_converted!(table_name, converted) if columns_options.empty? && columns.any?
      V1Conversion.new(connection, table_name).migrate(columns, columns_options)
    end

    def convertible?(column, columns_options, converted, opts)
      (columns_options.empty? || columns_options.key?(column.name)) && !converted.include?(column.name) &&
        valid_column_for_migration?(column, **opts)
    end

    def uuidable_restore_from_v1(table_name, names)
      converted = converted_column_names(table_name)
      columns = connection.columns(table_name)
      refuse_missing!(table_name, names - columns.map(&:name), 'no such column')
      columns = columns.select { |column| converted.include?(column.name) && (names.empty? || names.include?(column.name)) }
      V1Conversion.new(connection, table_name).rollback(columns)
    end

    # 16-byte UUID columns that have an *__old pair.
    def converted_column_names(table_name)
      columns = connection.columns(table_name)
      names = columns.map(&:name)
      columns.select { |column| valid_column_for_migration?(column, limit: 16) && names.include?("#{column.name}#{OLD_POSTFIX}") }
             .map(&:name)
    end

    def refuse_missing!(table_name, names, reason)
      raise V1Conversion::Error, "#{names.join(', ')} in #{table_name}: #{reason}" if names.any?
    end

    # In `change`, a call without a list is reverted by a rollback without a list, which would also
    # restore the columns that earlier migrations converted.
    def refuse_partly_converted!(table_name, converted)
      return unless converted.any? && respond_to?(:change)

      raise V1Conversion::Error, "#{table_name} is partly converted (#{converted.join(', ')}); list the columns to convert in change"
    end
  end
end
