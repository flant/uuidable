# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Uuidable::ActiveRecord, '.uuidable without a database' do
  let(:model) { Class.new(ActiveRecord::Base) { self.table_name = 'things' } }

  before do
    %i[connection lease_connection with_connection].each do |method|
      allow(model).to receive(method).and_raise(ActiveRecord::ConnectionNotEstablished) if model.respond_to?(method)
    end
  end

  it 'defines the model' do
    expect { model.uuidable }.not_to raise_error
  end

  context 'when uuidable is declared' do
    before { model.uuidable }

    it 'adds the uuid validations' do
      expect(model.validators_on(:uuid)).not_to be_empty
    end
  end
end
