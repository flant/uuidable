# frozen_string_literal: true

module Uuidable
  # Converts UUID columns from the pre-v1 36-byte text form to 16 bytes and back,
  # keeping the text in *__old columns between the two. Needs MySQL 8.
  #
  # Each step is a single ALTER TABLE, which MySQL applies completely or not at all:
  # 1. add each converted column as a stored generated column, so rows written
  #    during the conversion are converted too;
  # 2. in one statement, rename the original to *__old, turn the generated column
  #    into a regular one under the original name and rebuild the indexes.
  class V1Conversion # rubocop:disable Metrics/ClassLength
    class Error < StandardError; end

    INDEX_ATTRIBUTES = { length: :lengths, order: :orders, type: :type, using: :using, comment: :comment }.freeze

    def initialize(connection, table_name)
      @connection = connection
      @table_name = table_name.to_s
      @quoted_table = connection.quote_table_name(@table_name)
    end

    # @param columns [Array<ActiveRecord::ConnectionAdapters::Column>] 36-byte UUID columns
    # @param columns_options [Hash{String => Hash}] :null and :comment for converted columns
    def migrate(columns, columns_options = {})
      return if columns.empty?

      options = columns.to_h { |column| [column.name, column_options(column, columns_options[column.name])] }
      refuse_keys!(columns)
      refuse_empty_values!(columns.reject { |column| options[column.name][:null] })
      add_converted_columns(columns)
      remove_converted_columns_on_failure(columns) do
        alter_table(indexes_on(columns)) { columns.flat_map { |column| convert_clauses(column, options[column.name]) } }
      end
    end

    # @param columns [Array<ActiveRecord::ConnectionAdapters::Column>] converted columns that have an *__old column
    def rollback(columns)
      return if columns.empty?

      refuse_keys!(columns)
      refuse_stale_old_values!(columns)
      alter_table(indexes_on(columns)) do
        columns.flat_map do |column|
          ["DROP COLUMN #{quote(column.name)}", "RENAME COLUMN #{quote(old_name(column))} TO #{quote(column.name)}"]
        end
      end
    end

    private

    # Renaming a column moves its keys to the *__old column, which would silently drop them from the converted one.
    def refuse_keys!(columns)
      keyed = @connection.select_values(<<~SQL) & columns.map(&:name)
        SELECT COLUMN_NAME FROM information_schema.KEY_COLUMN_USAGE
        WHERE #{table_condition} AND (REFERENCED_TABLE_NAME IS NOT NULL OR CONSTRAINT_NAME = 'PRIMARY')
        UNION
        SELECT REFERENCED_COLUMN_NAME FROM information_schema.KEY_COLUMN_USAGE WHERE #{table_condition('REFERENCED_')}
      SQL
      raise Error, "#{keyed.join(', ')} in #{@table_name}: part of a primary or foreign key; drop the key first" if keyed.any?
    end

    # information_schema keeps the database of a qualified table name, such as app.projects, in a column of its own.
    def table_condition(prefix = '')
      *database, table = @table_name.split('.', 2)
      database = database.empty? ? 'DATABASE()' : @connection.quote(database.first)
      "#{prefix}TABLE_SCHEMA = #{database} AND #{prefix}TABLE_NAME = #{@connection.quote(table)}"
    end

    # A rollback restores *__old, so it would lose rows written without the V1ModelMigration callbacks.
    def refuse_stale_old_values!(columns)
      old_columns = @connection.columns(@table_name).index_by(&:name)
      columns.each do |column|
        old_value = converted_value(old_columns.fetch(old_name(column)))
        stale = @connection.select_value(<<~SQL).to_i
          SELECT COUNT(*) FROM #{@quoted_table} WHERE NOT (#{quote(column.name)} <=> #{old_value})
        SQL
        raise Error, "#{stale} rows of #{@table_name}.#{column.name} differ from #{old_name(column)}; copy them first" unless stale.zero?
      end
    end

    # An empty string converts to NULL, which a NOT NULL column cannot take.
    def refuse_empty_values!(columns)
      columns.each do |column|
        empty = @connection.select_value("SELECT COUNT(*) FROM #{@quoted_table} WHERE #{converted_value(column)} IS NULL").to_i
        raise Error, "#{empty} rows of #{@table_name}.#{column.name} are empty or NULL; fill them or pass null: true" unless empty.zero?
      end
    end

    def convert_clauses(column, options)
      ["RENAME COLUMN #{quote(column.name)} TO #{quote(old_name(column))}",
       "CHANGE COLUMN #{quote(new_name(column))} #{quote(column.name)} #{definition(options)}"]
    end

    def add_converted_columns(columns)
      @connection.change_table(@table_name, bulk: true) do |table|
        columns.each do |column|
          table.virtual new_name(column), type: :binary, limit: 16, as: converted_value(column), stored: true, after: column.name
        end
      end
    end

    def remove_converted_columns_on_failure(columns)
      yield
    rescue StandardError => e
      begin
        @connection.remove_columns(@table_name, *columns.map { |column| new_name(column) })
      rescue StandardError => cleanup_error
        warn "uuidable: could not remove the converted columns of #{@table_name}: #{cleanup_error.message}; " \
             "drop the *#{V1MigrationHelpers::NEW_POSTFIX} columns before running the migration again"
      end
      raise e
    end

    # An empty string means no UUID, and 16 bytes in a binary column are a UUID already. Anything
    # else that is not a UUID makes UUID_TO_BIN fail the ALTER.
    def converted_value(column)
      name = quote(column.name)
      converted = "UUID_TO_BIN(NULLIF(#{name}, ''))"
      column.type == :binary ? "IF(OCTET_LENGTH(#{name}) = 16, #{name}, #{converted})" : converted
    end

    # Released versions passed the options to the new column, so existing migrations may give `default: nil`,
    # which a converted column has anyway.
    def column_options(column, options)
      options = (options || {}).transform_keys(&:to_sym)
      options.delete(:default) if options[:default].nil?
      options = { null: column.null, comment: column.comment }.merge(options)
      unknown = options.keys - %i[null comment]
      raise ArgumentError, "Unsupported options for #{column.name}: #{unknown.join(', ')}" if unknown.any?

      options
    end

    def definition(options)
      [@connection.type_to_sql(:binary, limit: 16), ('NOT NULL' unless options[:null]),
       ("COMMENT #{@connection.quote(options[:comment])}" if options[:comment])].compact.join(' ')
    end

    def indexes_on(columns)
      names = columns.map(&:name)
      @connection.indexes(@table_name).select do |index|
        # Rails gives the parts of an index with an expression as one SQL string.
        index.columns.is_a?(String) ? names.any? { |name| index.columns.include?(quote(name)) } : (index.columns & names).any?
      end
    end

    # Drops the indexes, applies the column changes and adds the indexes back in one statement.
    def alter_table(indexes)
      clauses = indexes.map { |index| "DROP INDEX #{quote(index.name)}" } + yield + indexes.map { |index| add_index_clause(index) }
      @connection.execute("ALTER TABLE #{@quoted_table} #{clauses.join(', ')}")
    end

    # Rails builds the clause it would use in change_table(bulk: true); its public API cannot be
    # combined with CHANGE COLUMN in a single statement.
    def add_index_clause(index)
      options = INDEX_ATTRIBUTES.transform_values { |reader| index.public_send(reader) }.reject { |_, value| value.nil? || value == {} }
      @connection.send(:add_index_for_alter, @table_name, index.columns, name: index.name, unique: index.unique, **options)
    end

    def new_name(column)
      "#{column.name}#{V1MigrationHelpers::NEW_POSTFIX}"
    end

    def old_name(column)
      "#{column.name}#{V1MigrationHelpers::OLD_POSTFIX}"
    end

    def quote(name)
      @connection.quote_column_name(name)
    end
  end
end
