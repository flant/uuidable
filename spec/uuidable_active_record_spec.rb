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
    shared_examples 'a model without uuid column types' do
      before do
        allow(model).to receive(:connection).and_raise(error)
        model.uuidable
      end

      it 'defines the model without uuid column types', :aggregate_failures do
        expect(model).not_to have_received(:attribute)
        expect(model.validators_on(:uuid)).not_to be_empty
      end
    end

    context 'with ActiveRecord::ConnectionNotEstablished' do
      let(:error) { ActiveRecord::ConnectionNotEstablished }

      it_behaves_like 'a model without uuid column types'
    end

    context 'with ActiveRecord::DatabaseConnectionError' do
      let(:error) { ActiveRecord::DatabaseConnectionError }

      it_behaves_like 'a model without uuid column types'
    end

    context 'with ActiveRecord::NoDatabaseError' do
      let(:error) { ActiveRecord::NoDatabaseError }

      it_behaves_like 'a model without uuid column types'
    end

    context 'with a connection error of the loaded mysql2 driver' do
      let(:error) { stub_const('Mysql2::Error::ConnectionError', Class.new(StandardError)) }

      it_behaves_like 'a model without uuid column types'
    end
  end

  context 'when the schema query fails for another reason' do
    before do
      allow(model).to receive(:connection).and_raise(ActiveRecord::StatementInvalid)
    end

    it 'raises the original error' do
      expect { model.uuidable }.to raise_error(ActiveRecord::StatementInvalid)
    end
  end

  context 'when MySQL is available' do
    let(:connection) { instance_double(ActiveRecord::ConnectionAdapters::AbstractAdapter, data_source_exists?: table_exists) }
    let(:table_exists) { true }

    before do
      allow(model).to receive(:connection).and_return(connection)
      allow(model).to receive(:columns).and_return(
        [column('id', :integer, 8), column('uuid', :binary, 16), column('owner_uuid', :binary, 16),
         column('uuid_text', :string, 36), column('uuid_hash', :binary, 32), column('name', :binary, 16)]
      )
      model.uuidable
    end

    it 'assigns MySQLBinUUID type to 16-byte binary uuid columns only', :aggregate_failures do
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
