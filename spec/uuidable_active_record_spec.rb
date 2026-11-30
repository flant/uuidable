# frozen_string_literal: true

require 'spec_helper'
require 'active_record'

describe Uuidable::ActiveRecord do
  let(:model) { Class.new(ActiveRecord::Base) { self.table_name = 'things' } }
  let(:adapter) { 'mysql2' }
  let(:db_config) { ActiveRecord::DatabaseConfigurations::HashConfig.new('test', 'primary', adapter: adapter) }

  def column(name, type, limit)
    instance_double(ActiveRecord::ConnectionAdapters::Column, name: name, type: type, limit: limit)
  end

  before do
    allow(model).to receive(:connection_db_config).and_return(db_config)
    allow(model).to receive(:attribute)
  end

  context 'when MySQL is unavailable' do
    errors = [ActiveRecord::ConnectionNotEstablished, ActiveRecord::NoDatabaseError]
    errors << ActiveRecord::DatabaseConnectionError if defined?(ActiveRecord::DatabaseConnectionError)

    errors.each do |error|
      context "with #{error}" do
        before { allow(model).to receive(:connection).and_raise(error) }

        it 'defines the model' do
          expect { model.uuidable }.not_to raise_error
        end

        context 'when uuidable is declared' do
          before { model.uuidable }

          it 'skips uuid column types' do
            expect(model).not_to have_received(:attribute)
          end

          it 'still adds uuid validations' do
            expect(model.validators_on(:uuid)).not_to be_empty
          end
        end
      end
    end
  end

  context 'when MySQL is available' do
    let(:connection) { instance_double(ActiveRecord::ConnectionAdapters::AbstractAdapter, data_source_exists?: table_exists) }
    let(:table_exists) { true }

    before do
      allow(model).to receive(:connection).and_return(connection)
      allow(model).to receive(:columns).and_return(
        [column('id', :integer, 8), column('uuid', :binary, 16), column('owner_uuid', :binary, 16),
         column('uuid_text', :string, 36), column('name', :binary, 16)]
      )
      model.uuidable
    end

    it 'assigns MySQLBinUUID type to 16-byte binary uuid columns only' do
      expect(model).to have_received(:attribute).with(:uuid, instance_of(MySQLBinUUID::Type))
      expect(model).to have_received(:attribute).with(:owner_uuid, instance_of(MySQLBinUUID::Type))
      expect(model).to have_received(:attribute).twice
    end

    context 'when the table does not exist yet' do
      let(:table_exists) { false }

      it 'skips uuid column types' do
        expect(model).not_to have_received(:attribute)
      end
    end
  end

  context 'with a non-MySQL adapter' do
    let(:adapter) { 'postgresql' }

    before do
      allow(model).to receive(:connection)
      model.uuidable
    end

    it 'does not touch the connection' do
      expect(model).not_to have_received(:connection)
    end
  end
end
