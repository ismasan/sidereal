# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Sidereal::Query do
  let(:query_class) do
    described_class.define('query_spec.search') do
      attribute :shop_id, String
      filter? :q, String
      filter :sort, Sidereal::Types::String.default('name')
      filter? :from, Sidereal::Types::Date.nullable
    end
  end

  it 'is a message, resolved from the shared root registry' do
    query_class

    query = Sourced::Message.from(type: 'query_spec.search', payload: { shop_id: '1', q: 'tea' })

    expect(query).to be_a(query_class)
    expect(query.payload.to_h).to eq({ shop_id: '1', q: 'tea', sort: 'name', from: nil })
  end

  it 'round-trips through the transport codec' do
    codec = Sourced::Message::JSONCodec.new(registry: Sidereal::FormsCodec::OneMessage.new(query_class)).compile!
    query = query_class.new(payload: { shop_id: '1', from: Date.new(2026, 1, 2) })

    expect(codec.decode(codec.encode(query))).to eq(query)
  end

  describe '.filter_names' do
    it 'lists the attributes declared with filter and filter?' do
      expect(query_class.filter_names).to eq(%i[q sort from])
    end

    it 'is empty without filters or a payload' do
      expect(described_class.define('query_spec.fixed') { attribute :id, String }.filter_names).to eq([])
      expect(described_class.define('query_spec.blank').filter_names).to eq([])
    end
  end

  describe '.schema' do
    it 'is the schema the block declares, filters included, without registering a message' do
      types = Sourced::Message.registry.all.map(&:type)

      schema = described_class.schema do
        attribute :id, String
        filter? :q, String
      end

      expect(schema.to_h.keys.map(&:to_sym)).to eq(%i[id q])
      expect(described_class.filters_in(schema)).to eq([:q])
      expect(Sourced::Message.registry.all.map(&:type)).to eq(types)
    end
  end
end
