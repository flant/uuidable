# frozen_string_literal: true

module Uuidable
  # Temporary helpers for transition period when migrating to v1
  module V1ModelMigration
    extend ActiveSupport::Concern

    def self.old_uuid_column?(name)
      name.end_with?(V1MigrationHelpers::OLD_POSTFIX) && name.include?('uuid')
    end

    # Saves that skip validation, such as save!(validate: false), still copy. The module is included
    # when the schema loads, so these run after the model's before_save callbacks and after its
    # before_create and before_update callbacks declared before that.
    included do
      before_create :uuidable_copy_uuids_to_old_columns
      before_update :uuidable_copy_uuids_to_old_columns
    end

    private

    # Copies only UUIDs that are written, so other saves keep the original text for a rollback.
    # An old column that was not loaded is written as well.
    def uuidable_copy_uuids_to_old_columns
      self.class.columns_hash.each_value do |old_column|
        next unless V1ModelMigration.old_uuid_column?(old_column.name)

        source = old_column.name.delete_suffix(V1MigrationHelpers::OLD_POSTFIX)
        next unless self.class.columns_hash.key?(source) && (new_record? || will_save_change_to_attribute?(source))

        value = self[source]
        # A NOT NULL old column keeps an empty string for no UUID, which converts to NULL.
        self[old_column.name] = value.nil? && !old_column.null ? '' : value
      end
    end
  end
end
