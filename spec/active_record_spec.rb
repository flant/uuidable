# frozen_string_literal: true

require 'spec_helper'

RSpec.shared_context 'with UUID models' do |limit|
  let(:connection) { ActiveRecord::Base.connection }
  let(:known_uuid) { '01234567-89ab-4cde-8fab-0123456789ab' }
  let(:other_uuid) { 'fedcba98-7654-4321-8fed-cba987654321' }
  let(:model) { Object.const_get("UuidableRecord#{limit}") }
  let(:reference_model) { Object.const_get("UuidableReference#{limit}") }

  before(:all) do
    ActiveRecord::Base.connection.create_table(:uuidable_records) { |t| t.uuid limit: limit }
    ActiveRecord::Base.connection.create_table(:uuidable_references) do |t|
      t.uuid :record_uuid, limit: limit, null: true, index: false
    end

    define_model("UuidableRecord#{limit}", 'uuidable_records') { uuidable }
    define_model("UuidableReference#{limit}", 'uuidable_references') do
      uuidable as_param: false
      belongs_to :record, class_name: "UuidableRecord#{limit}", primary_key: :uuid, foreign_key: :record_uuid, optional: true
    end
  end

  after(:all) do
    remove_models("UuidableRecord#{limit}", "UuidableReference#{limit}")
    ActiveRecord::Base.connection.drop_table(:uuidable_references)
    ActiveRecord::Base.connection.drop_table(:uuidable_records)
  end

  rollback_each_example
end

RSpec.shared_examples 'a UUID model' do |limit|
  include_context 'with UUID models', limit

  describe 'a new record' do
    subject(:record) { model.new }

    it 'gets a generated UUID' do
      expect(record.uuid).to match(UUIDTools::UUID_REGEXP)
    end
  end

  describe 'a saved record' do
    subject!(:record) { model.create!(uuid: known_uuid) }

    let(:stored_size) { connection.select_value("SELECT OCTET_LENGTH(uuid) FROM uuidable_records WHERE id = #{record.id}") }

    it 'reloads the same UUID string' do
      expect(record.reload.uuid).to eq(known_uuid)
    end

    it "stores #{limit} bytes" do
      expect(stored_size).to eq(limit)
    end

    it 'is found by its UUID' do
      expect(model.find(known_uuid)).to eq(record)
    end

    it 'is found by its id' do
      expect(model.find(record.id)).to eq(record)
    end

    it 'uses the UUID as a route parameter' do
      expect(record.to_param).to eq(known_uuid)
    end

    it 'shortens the UUID' do
      expect(record.short_uuid).to eq(known_uuid.delete('-'))
    end

    it 'refuses to change the UUID' do
      expect { record.uuid = other_uuid }.to raise_error(Uuidable::ActiveRecord::UuidChangeError)
    end
  end

  describe 'a record with a duplicate UUID' do
    subject(:duplicate) { model.new(uuid: known_uuid) }

    before { model.create!(uuid: known_uuid) }

    it { is_expected.not_to be_valid }
  end

  describe 'a reference by UUID' do
    subject!(:reference) { reference_model.create!(record_uuid: known_uuid).reload }

    let!(:record) { model.create!(uuid: known_uuid) }

    it 'reads the referenced UUID' do
      expect(reference.record_uuid).to eq(known_uuid)
    end

    it 'resolves the association' do
      expect(reference.record).to eq(record)
    end

    it 'joins on the UUID' do
      expect(reference_model.joins(:record).pluck(:id)).to eq([reference.id])
    end

    it 'uses the id as a route parameter when as_param is disabled' do
      expect(reference.to_param).to eq(reference.id.to_s)
    end
  end
end

RSpec.describe Uuidable::ActiveRecord, :mysql do
  context 'with 36-byte text UUIDs' do
    it_behaves_like 'a UUID model', 36
  end

  context 'with 16-byte binary UUIDs' do
    it_behaves_like 'a UUID model', 16
  end

  context 'with a retained pre-v1 column' do
    subject(:record) { UuidableTransitionRecord.create!(uuid: '01234567-89ab-4cde-8fab-0123456789ab').reload }

    before(:all) do
      ActiveRecord::Base.connection.create_table(:uuidable_transition_records) do |t|
        t.uuid
        t.binary :uuid__old, limit: 36, null: false
        t.uuid :parent_uuid, null: true, index: false
        t.binary :parent_uuid__old, limit: 36
        t.uuid :owner_uuid, null: true, index: false
        t.binary :owner_uuid__old, limit: 36, null: false
        t.string :name
        t.string :import_uuid__old
        t.uuid :creator_uuid, null: true, index: false
        t.binary :creator_uuid__old, limit: 36
      end
      define_model('UuidableTransitionRecord', 'uuidable_transition_records') do
        uuidable
        before_create { self.creator_uuid ||= 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee' }
      end
    end

    after(:all) do
      remove_models('UuidableTransitionRecord')
      ActiveRecord::Base.connection.drop_table(:uuidable_transition_records)
    end

    rollback_each_example

    it 'keeps writing the old column' do
      expect(record.uuid__old).to eq(record.uuid)
    end

    it 'keeps NULL in a nullable old column' do
      expect(record.parent_uuid__old).to be_nil
    end

    it 'writes an empty string to a NOT NULL old column' do
      expect(record.owner_uuid__old).to eq('')
    end

    it 'copies a UUID that a callback of the model sets' do
      expect(record.creator_uuid__old).to eq('aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee')
    end

    context 'when a new record is saved without validations' do
      subject(:record) do
        UuidableTransitionRecord.find_or_initialize_by(uuid: '01234567-89ab-4cde-8fab-0123456789ab').tap do |new_record|
          new_record.save!(validate: false)
        end.reload
      end

      it 'copies the UUID' do
        expect(record.uuid__old).to eq('01234567-89ab-4cde-8fab-0123456789ab')
      end
    end

    context 'when a save skips validations' do
      before do
        record.parent_uuid = '01234567-89ab-4cde-8fab-0123456789ac'
        record.save!(validate: false)
      end

      it 'copies the UUID' do
        expect(record.reload.parent_uuid__old).to eq('01234567-89ab-4cde-8fab-0123456789ac')
      end
    end

    context 'when a save changes the UUID' do
      before { record.update!(parent_uuid: '01234567-89ab-4cde-8fab-0123456789ac') }

      it 'copies it' do
        expect(record.reload.parent_uuid__old).to eq('01234567-89ab-4cde-8fab-0123456789ac')
      end
    end

    context 'when a save leaves the UUID unchanged' do
      before do
        record.update_columns(uuid__old: record.uuid.upcase, import_uuid__old: 'legacy')
        record.update!(name: 'edited')
      end

      it 'keeps the original text of the old column' do
        expect(record.reload.uuid__old).to eq(record.uuid.upcase)
      end

      it 'keeps an old column without a pair' do
        expect(record.reload.import_uuid__old).to eq('legacy')
      end
    end

    context 'when a validated UUID change is undone before the save' do
      before do
        record.parent_uuid = '01234567-89ab-4cde-8fab-0123456789ac'
        record.valid?
        record.parent_uuid = nil
        record.update!(name: 'edited')
      end

      it 'keeps the old column' do
        expect(record.reload.parent_uuid__old).to be_nil
      end
    end

    context 'when a record is loaded without the old column' do
      before do
        partial = UuidableTransitionRecord.select(:id, :uuid, :parent_uuid).find(record.id)
        partial.update!(parent_uuid: '01234567-89ab-4cde-8fab-0123456789ac')
      end

      it 'copies the UUID' do
        expect(record.reload.parent_uuid__old).to eq('01234567-89ab-4cde-8fab-0123456789ac')
      end
    end
  end
end

RSpec.describe Uuidable::ActiveRecord, '.uuidable', :mysql do
  let(:connection) { ActiveRecord::Base.connection }
  let(:known_uuid) { '01234567-89ab-4cde-8fab-0123456789ab' }

  after do
    remove_models('UuidableEarlyRecord', 'UuidableUnreachableRecord', 'UuidableTypedRecord', 'UuidableDefaultRecord',
                  'UuidableLateRecord', 'UuidableNotesRecord', 'UuidableOtherAdapterRecord')
    connection.drop_table(:uuidable_late_records, if_exists: true)
  end

  context 'when the model is defined before its table exists' do
    subject(:record) { UuidableEarlyRecord.create!(uuid: known_uuid).reload }

    before do
      define_model('UuidableEarlyRecord', 'uuidable_late_records') { uuidable }
      connection.create_table(:uuidable_late_records, &:uuid)
    end

    it 'reads the binary UUID as a string' do
      expect(record.uuid).to eq(known_uuid)
    end
  end

  context 'when the database is unreachable' do
    subject(:definition) do
      lambda do
        define_model('UuidableUnreachableRecord', 'uuidable_unreachable_records') do
          establish_connection(adapter: 'mysql2', host: '127.0.0.1', port: 1, database: 'uuidable_unreachable_test')
          uuidable
        end
      end
    end

    after { UuidableUnreachableRecord.remove_connection if Object.const_defined?(:UuidableUnreachableRecord) }

    it 'still defines the model' do
      expect(&definition).not_to raise_error
    end
  end

  context 'when the model declares its own type for a UUID column' do
    subject(:type) { UuidableTypedRecord.type_for_attribute('uuid') }

    before do
      connection.create_table(:uuidable_late_records, &:uuid)
      define_model('UuidableTypedRecord', 'uuidable_late_records') do
        uuidable
        attribute :uuid, ActiveModel::Type::Binary.new
      end
    end

    it 'keeps the declared type' do
      expect(type).to be_an_instance_of(ActiveModel::Type::Binary)
    end
  end

  context 'when the model declares a default for a UUID column' do
    subject(:record) { UuidableDefaultRecord.create!.reload }

    before do
      connection.create_table(:uuidable_late_records, &:uuid)
      define_model('UuidableDefaultRecord', 'uuidable_late_records') do
        uuidable
        attribute :uuid, default: -> { '01234567-89ab-4cde-8fab-0123456789ab' }
      end
    end

    it 'reads the binary UUID as a string', :aggregate_failures do
      expect(UuidableDefaultRecord.type_for_attribute('uuid')).to be_an_instance_of(MySQLBinUUID::Type)
      expect(record.uuid).to eq(known_uuid)
    end
  end

  context 'when uuidable is declared after the schema is loaded' do
    subject(:record) { UuidableLateRecord.create!(uuid: known_uuid).reload }

    before do
      connection.create_table(:uuidable_late_records, &:uuid)
      define_model('UuidableLateRecord', 'uuidable_late_records').columns_hash
      UuidableLateRecord.uuidable
    end

    it 'reads the binary UUID as a string' do
      expect(record.uuid).to eq(known_uuid)
    end
  end

  context 'with a pre-v1 suffix on a column that is not a UUID' do
    subject(:record) { UuidableNotesRecord.create!(uuid: known_uuid, notes: 'edited', notes__old: 'legacy').reload }

    before do
      connection.create_table(:uuidable_late_records) do |t|
        t.uuid
        t.binary :uuid__old, limit: 36, null: false
        t.string :notes
        t.string :notes__old
        t.string :uuid__old_note
      end
      define_model('UuidableNotesRecord', 'uuidable_late_records') { uuidable }
    end

    it 'copies only the UUID column', :aggregate_failures do
      expect(record.uuid__old).to eq(known_uuid)
      expect(record.notes__old).to eq('legacy')
      expect(record.uuid__old_note).to be_nil
    end
  end

  context 'with a non-MySQL adapter' do
    subject(:model) { define_model('UuidableOtherAdapterRecord', 'uuidable_late_records') { uuidable } }

    before do
      connection.create_table(:uuidable_late_records) do |t|
        t.uuid
        t.binary :uuid__old, limit: 36
      end
      allow(connection).to receive(:adapter_name).and_return('PostgreSQL')
      model.columns_hash
    end

    it 'does not set up the pre-v1 callbacks' do
      expect(model).not_to include(Uuidable::V1ModelMigration)
    end
  end
end
