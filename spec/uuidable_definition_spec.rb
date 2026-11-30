# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Uuidable::ActiveRecord, '.uuidable without a database' do
  let(:model) { Class.new(ActiveRecord::Base) { self.table_name = 'things' } }
  let(:connection_calls) { [] }

  before do
    %i[connection lease_connection with_connection].each do |method|
      next unless model.respond_to?(method)

      allow(model).to receive(method) do
        connection_calls << method
        raise ActiveRecord::ConnectionNotEstablished
      end
    end
    model.uuidable
  end

  it 'does not touch the connection' do
    expect(connection_calls).to be_empty
  end

  it 'adds the uuid validations' do
    expect(model.validators_on(:uuid)).not_to be_empty
  end
end
