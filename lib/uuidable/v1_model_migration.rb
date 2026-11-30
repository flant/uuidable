# frozen_string_literal: true

module Uuidable
  # Temporary helpers for transition period when migrating to v1
  module V1ModelMigration
    extend ActiveSupport::Concern

    def self.old_uuid_column?(name)
      name.end_with?(V1MigrationHelpers::OLD_POSTFIX) && name.include?('uuid')
    end

    included do
      before_validation do
        attributes.each_key do |attr_name|
          next unless V1ModelMigration.old_uuid_column?(attr_name)

          value = attributes[attr_name.delete_suffix(V1MigrationHelpers::OLD_POSTFIX)]
          # A rollback restores NULL as NULL; a NOT NULL old column gets an empty string, which converts to NULL.
          value = value.to_s unless value || self.class.columns_hash[attr_name]&.null
          public_send("#{attr_name}=", value)
        end
      end
    end
  end
end
