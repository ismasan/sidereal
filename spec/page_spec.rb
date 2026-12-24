# frozen_string_literal: true

require 'spec_helper'

PageTestItemAdded = Sidereal::Message.define('page_test.item_added') do
  attribute :title, Sidereal::Types::String
end

PageTestNotification = Sidereal::Message.define('page_test.notification') do
  attribute :text, Sidereal::Types::String
end

# Named, to resolve Query from a class body.
class PageTestSearch < Sidereal::Page
  path '/page_test/search'
  query_schema { filter? :q, String }

  on Query do |query|
    browser.patch_elements query.payload.q
  end
end

class FakeSSE
  attr_reader :patches, :signals

  def initialize(signals = {})
    @signals = signals
    @patches = []
  end

  def patch_elements(component, options = {})
    @patches << { component: component, options: options }
  end

  def patch_signals(signals) = patched_signals << signals

  def patched_signals = @patched_signals ||= []

  def scripts = @scripts ||= []

  def execute_script(script, options = {})
    scripts << script
  end
end

RSpec.describe Sidereal::Page do
  describe '.path' do
    it 'sets and returns the path' do
      page_class = Class.new(Sidereal::Page) { path '/todos' }
      expect(page_class.path).to eq('/todos')
    end

    it 'returns nil when no path is set' do
      page_class = Class.new(Sidereal::Page)
      expect(page_class.path).to be_nil
    end
  end

  describe '.query_schema' do
    it 'is empty for a page with no path segments and no schema' do
      page_class = Class.new(Sidereal::Page) { path '/todos' }

      expect(page_class.query_schema._schema).to be_empty
      expect(page_class.parse_params({ q: 'x' }).value).to eq({})
    end

    it 'types path segments as Strings by default' do
      page_class = Class.new(Sidereal::Page) { path '/accounts/:account_id/expenses/:id' }

      expect(page_class.query_schema.inspect).to eq('Hash[account_id: Sidereal::Types::String, id: Sidereal::Types::String]')
      expect(page_class.parse_params({ account_id: 'a', id: 'b', q: 'x' }).value).to eq({ account_id: 'a', id: 'b' })
    end

    it 'decodes declared params from their String form and drops undeclared ones' do
      page_class = Class.new(Sidereal::Page) do
        path '/accounts/:id/expenses'
        query_schema(
          id: Sidereal::Types::UUID::V4,
          from?: Sidereal::Types::Date,
          archived?: Sidereal::Types::Boolean
        )
      end
      id = SecureRandom.uuid

      result = page_class.parse_params({ 'id' => id, 'from' => '2026-11-01', 'archived' => 'true', 'other' => 'x' })

      expect(result).to be_valid
      expect(result.value).to eq({ id:, from: Date.new(2026, 11, 1), archived: true })
    end

    it 'leaves optional params out when absent' do
      page_class = Class.new(Sidereal::Page) do
        path '/expenses'
        query_schema(from?: Sidereal::Types::Date)
      end

      expect(page_class.parse_params(nil).value).to eq({})
    end

    it 'keeps undeclared path segments as Strings alongside the declared schema' do
      page_class = Class.new(Sidereal::Page) do
        path '/accounts/:id/expenses'
        query_schema(from?: Sidereal::Types::Date)
      end

      expect(page_class.parse_params({ id: '1', from: '2026-11-01' }).value).to eq({ id: '1', from: Date.new(2026, 11, 1) })
    end

    it 'picks up path segments declared after the schema' do
      page_class = Class.new(Sidereal::Page) do
        query_schema(page?: Sidereal::Types::Integer)
        path '/items/:id'
      end

      expect(page_class.parse_params({ id: '1', page: '2' }).value).to eq({ id: '1', page: 2 })
    end

    it 'accepts a ready Hash schema' do
      page_class = Class.new(Sidereal::Page) do
        path '/items/:id'
        query_schema Sidereal::Types::Hash[id: Sidereal::Types::Integer]
      end

      expect(page_class.parse_params({ id: '3' }).value).to eq({ id: 3 })
    end

    it 'reports invalid params as errors keyed by param' do
      page_class = Class.new(Sidereal::Page) do
        path '/items/:id'
        query_schema(id: Sidereal::Types::Integer, from?: Sidereal::Types::Date)
      end

      result = page_class.parse_params({ id: 'nope', from: 'bad' })

      expect(result).not_to be_valid
      expect(result.errors.keys).to contain_exactly(:id, :from)
    end

    it 'merges a subclass schema into its superclass schema' do
      parent = Class.new(Sidereal::Page) { query_schema(from: Sidereal::Types::Date) }
      child = Class.new(parent) { query_schema(id: Sidereal::Types::UUID::V4) }

      expect(child.query_schema.inspect).to eq('Hash[from: Sidereal::Types::Date, id: Sidereal::Types::UUID::V4]')
      expect(parent.query_schema.inspect).to eq('Hash[from: Sidereal::Types::Date]')
    end

    it 'inherits the superclass schema, merged with the subclass path segments' do
      parent = Class.new(Sidereal::Page) { query_schema(from?: Sidereal::Types::Date) }
      child = Class.new(parent) { path '/items/:id' }

      expect(child.parse_params({ id: '1', from: '2026-11-01' }).value).to eq({ id: '1', from: Date.new(2026, 11, 1) })
    end

    it 'lets a subclass redeclare an inherited field' do
      parent = Class.new(Sidereal::Page) { query_schema(page: Sidereal::Types::String) }
      child = Class.new(parent) { query_schema(page: Sidereal::Types::Integer) }

      expect(child.parse_params({ page: '2' }).value).to eq({ page: 2 })
    end

    it 'merges repeated declarations in one class' do
      page_class = Class.new(Sidereal::Page) do
        query_schema(from?: Sidereal::Types::Date)
        query_schema(page?: Sidereal::Types::Integer)
      end

      expect(page_class.parse_params({ from: '2026-11-01', page: '2' }).value).to eq({ from: Date.new(2026, 11, 1), page: 2 })
    end

    it 'raises at definition for a type the Forms codec cannot carry' do
      expect {
        Class.new(Sidereal::Page) { query_schema(at: Class.new) }
      }.to raise_error(Plumb::TypeError)
    end
  end

  describe '.query_schema with a block' do
    let(:page_class) do
      Class.new(Sidereal::Page) do
        path '/shops/:id/search'
        query_schema do
          attribute :account_id, Sidereal::Types::Integer
          filter? :q, String
          filter :sort, Sidereal::Types::String.default('name')
          filter? :from, Sidereal::Types::Date.nullable
        end
      end
    end

    it 'decodes params as the other forms do' do
      result = page_class.parse_params({ 'id' => '1', 'account_id' => '2', 'from' => '2026-01-02', 'other' => 'x' })

      expect(result.value).to eq({ id: '1', account_id: 2, sort: 'name', from: Date.new(2026, 1, 2) })
      expect(page_class.parse_params({ id: '1', account_id: 'x' }).errors.keys).to eq([:account_id])
    end

    it 'defines a query class with all the params, as the Query constant' do
      expect(page_class.query_class).to be < Sidereal::Query
      expect(page_class::Query).to equal(page_class.query_class)
      expect(page_class.query_class.type).to eq('sidereal.queries./shops/:id/search')
      expect(page_class.query_class.payload_attribute_names).to contain_exactly(:id, :account_id, :q, :sort, :from)
      expect(page_class.query_class.filter_names).to eq(%i[q sort from])
    end

    it 'names the query class after a named page, and lets its class body react to Query' do
      expect(PageTestSearch.query_class.type).to eq('sidereal.queries.PageTestSearch')
      expect(PageTestSearch.query_class.name).to eq('PageTestSearch::Query')
      expect(PageTestSearch.reactions).to have_key(PageTestSearch.query_class)
    end

    it 'defines no query class for a page without filters' do
      fixed = Class.new(Sidereal::Page) do
        path '/items/:id'
        query_schema { attribute? :page, Sidereal::Types::Integer }
      end

      expect(fixed.query_class).to be_nil
      expect(fixed.query_codec).to be_nil
      expect(fixed.const_defined?(:Query, false)).to be(false)
      expect(fixed.parse_params({ id: '1', page: '2' }).value).to eq({ id: '1', page: 2 })
    end

    it 'takes the path after the schema' do
      late = Class.new(Sidereal::Page) do
        query_schema { filter? :q, String }
        path '/items/:id'
      end

      expect(late.query_class.payload_attribute_names).to contain_exactly(:id, :q)
    end

    it 'merges with fields declared before and after it' do
      merged = Class.new(Sidereal::Page) do
        path '/items'
        query_schema(page?: Sidereal::Types::Integer)
        query_schema { filter? :q, String }
        query_schema(sort?: String)
      end

      expect(merged.query_class.payload_attribute_names).to contain_exactly(:page, :q, :sort)
      expect(merged.query_class.filter_names).to eq([:q])
    end

    it 'raises for a filter that is a path segment, whichever comes first' do
      message = /:id is a segment of .* so it can't be a filter/

      expect { Class.new(Sidereal::Page) { path '/items/:id'; query_schema { filter :id, String } } }
        .to raise_error(ArgumentError, message)
      expect { Class.new(Sidereal::Page) { query_schema { filter :id, String }; path '/items/:id' } }
        .to raise_error(ArgumentError, message)
    end

    it 'raises when given fields as well' do
      expect { Class.new(Sidereal::Page) { query_schema(page?: String) { filter? :q, String } } }
        .to raise_error(ArgumentError, /fields or a block/)
    end

    it 'gives a subclass its own query class, with the inherited filters' do
      child = Class.new(page_class) do
        path '/child/:id'
        query_schema do
          attribute :sort, String
          filter? :size, Sidereal::Types::Integer
        end
      end

      expect(child.query_class).not_to equal(page_class.query_class)
      expect(child::Query.type).to eq('sidereal.queries./child/:id')
      expect(child.query_class.filter_names).to contain_exactly(:q, :from, :size)
      expect(page_class.query_class.filter_names).to eq(%i[q sort from])
    end

    it 'keeps a reaction to Query when the class is replaced or inherited' do
      reaction = proc { |query| query }
      page = Class.new(Sidereal::Page) do
        path '/items'
        query_schema { filter? :q, String }
        on self::Query, &reaction
        query_schema { filter? :size, String }
      end
      child = Class.new(page) { path '/child' }

      expect(page.reactions.select { |klass, _| klass < Sidereal::Query }).to eq({ page.query_class => reaction })
      expect(child.reactions.select { |klass, _| klass < Sidereal::Query }).to eq({ child.query_class => reaction })
    end

    it 'decodes a form into a query payload with the query codec, and reports errors by field' do
      codec = page_class.query_codec

      expect(codec.resolve(page_class.query_class.type, { id: '1', account_id: '2', q: 'tea' }).value.q).to eq('tea')
      expect(codec.resolve(page_class.query_class.type, { id: '1', account_id: '2', from: 'bad' }).errors.keys).to eq([:from])
    end

    it 'gives load the same params from a query as from a request' do
      [{ id: '1', account_id: '2' }, { id: '1', account_id: '2', q: '', sort: 'size', from: '2026-01-02' }].each do |raw|
        payload = page_class.query_codec.resolve(page_class.query_class.type, raw).value
        query = page_class.query_class.new(payload:)

        expect(page_class.query_params(query)).to eq(page_class.parse_params(raw).value)
      end
    end
  end

  describe '.page_key' do
    it 'returns the path when set' do
      page_class = Class.new(Sidereal::Page) { path '/items' }
      expect(page_class.page_key).to eq('/items')
    end

    it 'falls back to class name when no path is set' do
      page_class = Class.new(Sidereal::Page)
      expect(page_class.page_key).to eq(page_class.name)
    end
  end

  describe '#channel_names' do
    it 'subscribes to the system channel by default' do
      page_class = Class.new(Sidereal::Page) { path '/default-channels' }
      expect(page_class.new.channel_names).to eq(['system'])
    end
  end

  describe '.stream_token and .resolve_stream' do
    let(:page_class) do
      Class.new(Sidereal::Page) do
        path '/orders/:id'
        query_schema(id: Sidereal::Types::Integer)

        def initialize(account_id: 'a1') = @account_id = account_id
        def channel_names = ['orders.>', "accounts.#{@account_id}"]
      end
    end

    # An app-like context whose request carries +session+ as its rack.session.
    def context_with(session: nil)
      env = session ? { 'rack.session' => session } : {}
      Struct.new(:request).new(Rack::Request.new(env))
    end

    # The channel of a stream without a session.
    def own_channel = a_string_matching(/\Asidereal\.streams\.\h{32}\z/)

    def session_with_id(id) = double(:session, id: Rack::Session::SessionId.new(id))

    # Rebuild the components with live reload on, and the same signer.
    def enable_live_reload!
      Sidereal.reset_config!
      Sidereal.config.config!('sidereal.signer') { Sidereal::Signer.new('k' * 32) }
      Sidereal.config.config!('sidereal.assets.live_reload') { true }
      Sidereal.config.build!
    end

    before do
      Sidereal.config.config!('sidereal.signer') { Sidereal::Signer.new('k' * 32) }
      Sidereal.config.build!
      Sidereal::Page.register(page_class)
    end

    it "resolves a token to the page class, its decoded params, the channels the instance named, and the session's and stream's channels" do
      ctx = context_with(session: session_with_id('s1'))
      token = described_class.stream_token(page_class.new(account_id: 'a9'), { id: '42' }, ctx)

      stream = described_class.resolve_stream(token, ctx)

      expect(stream.id).to match(/\A\h{32}\z/)
      expect(stream).to eq(
        Sidereal::Page::Stream.new(
          page_class:, params: { id: 42 }, id: stream.id, page_channels: ['orders.>', 'accounts.a9'],
          channels: ['orders.>', 'accounts.a9', described_class.session_channel(ctx), "#{described_class.session_channel(ctx)}.#{stream.id}"]
        )
      )
      expect(described_class.session_channel(ctx)).to match(/\Asidereal\.sessions\.\h{32}\z/)
    end

    it 'subscribes to the assets channel when live reload is on' do
      enable_live_reload!
      ctx = context_with
      token = described_class.stream_token(page_class.new, { id: '42' }, ctx)

      expect(described_class.resolve_stream(token, ctx).channels).to match(['orders.>', 'accounts.a1', own_channel, Sidereal::Assets::CHANNEL])
    end

    it 'gives each render a stream of its own, which reconnects keep' do
      [context_with, context_with(session: session_with_id('s1'))].each do |ctx|
        first, second = Array.new(2) { described_class.stream_token(page_class.new, { id: '42' }, ctx) }

        expect(described_class.resolve_stream(first, ctx)).to eq(described_class.resolve_stream(first, ctx))
        only_first = described_class.resolve_stream(first, ctx).channels - described_class.resolve_stream(second, ctx).channels
        stream = described_class.resolve_stream(first, ctx)
        expect(only_first).to eq([described_class.stream_channel_for(stream.id, session: described_class.session_digest(ctx))])
      end
    end

    it "streams a token without a stream id, as from before a deploy, without the stream's own channel" do
      token = Sidereal.signer.generate(
        { 'page' => '/orders/:id', 'params' => { 'id' => '1' }, 'channels' => ['orders.1'], 'session' => nil },
        purpose: Sidereal::Page::STREAM_PURPOSE
      )

      stream = described_class.resolve_stream(token, context_with)
      expect(stream.channels).to eq(['orders.1'])
      expect(stream.id).to be_nil
    end

    it "names a session's channel from its digest, as messages carry it" do
      ctx = context_with(session: session_with_id('s1'))
      digest = described_class.session_digest(ctx)

      expect(digest).to match(/\A\h{32}\z/)
      expect(described_class.session_channel_for(digest)).to eq("sidereal.sessions.#{digest}")
      expect(described_class.session_channel_for(digest)).to eq(described_class.session_channel(ctx))
    end

    it 'subscribes to no session channel without a session' do
      token = described_class.stream_token(page_class.new(account_id: 'a9'), { id: '42' }, context_with)

      expect(described_class.resolve_stream(token, context_with).channels).to match(['orders.>', 'accounts.a9', own_channel])
      expect(described_class.session_channel(context_with)).to be_nil
    end

    it 'gives a session without an id one, by storing in it, before signing' do
      page = page_class.new
      id_before = token = ctx = nil
      Rack::Session::Cookie.new(->(env) {
        ctx = Struct.new(:request).new(Rack::Request.new(env))
        id_before = env['rack.session'].id
        token = described_class.stream_token(page, { id: '42' }, ctx)
        [200, {}, []]
      }, secret: 'a' * 64).call(Rack::MockRequest.env_for('/'))

      expect(id_before).to be_nil
      expect(ctx.request.env['rack.session'][Sidereal::Page::SESSION_KEY]).to be(true)
      expect(described_class.resolve_stream(token, ctx).channels).to include(described_class.session_channel(ctx))
    end

    it 'accepts a single channel as a String' do
      single = Class.new(Sidereal::Page) do
        path '/single-channel'
        def channel_names = 'orders.1'
      end
      Sidereal::Page.register(single)
      token = described_class.stream_token(single.new, {}, context_with)

      expect(described_class.resolve_stream(token, context_with).channels).to match(['orders.1', own_channel])
    end

    it 'signs no stream for a page whose channels are nil or empty' do
      [nil, []].each do |none|
        silent = Class.new(Sidereal::Page) do
          path '/no-channels'
          define_method(:channel_names) { none }
        end
        Sidereal::Page.register(silent)

        expect(described_class.stream_token(silent.new, {}, context_with)).to be_nil
      end
    end

    it 'streams only the assets of a page whose channels are nil or empty, when live reload is on' do
      enable_live_reload!
      ctx = context_with(session: session_with_id('s1'))
      [nil, []].each do |none|
        silent = Class.new(Sidereal::Page) do
          path '/no-channels'
          define_method(:channel_names) { none }
        end
        Sidereal::Page.register(silent)
        token = described_class.stream_token(silent.new, {}, ctx)

        stream = described_class.resolve_stream(token, ctx)
        expect(stream.channels).to eq([Sidereal::Assets::CHANNEL])
        expect(stream.live).to be(false)
        expect(stream.id).to be_nil
      end
    end

    it "signs a page without channels into a token that's the same in every session, starts none, and resolves in any" do
      enable_live_reload!
      silent = Class.new(Sidereal::Page) do
        path '/no-channels'
        def channel_names = []
      end
      Sidereal::Page.register(silent)
      response = Rack::Session::Cookie.new(->(env) {
        described_class.stream_token(silent.new, {}, Struct.new(:request).new(Rack::Request.new(env)))
        [200, {}, []]
      }, secret: 'a' * 64).call(Rack::MockRequest.env_for('/'))

      first = described_class.stream_token(silent.new, {}, context_with(session: session_with_id('s1')))
      second = described_class.stream_token(silent.new, {}, context_with(session: session_with_id('s2')))

      expect(first).to eq(second)
      expect(response[1]).not_to have_key('set-cookie')
      expect(described_class.resolve_stream(first, context_with(session: session_with_id('s3'))).channels)
        .to eq([Sidereal::Assets::CHANNEL])
    end

    it 'resolves no stream for a page without channels once live reload is off' do
      silent = Class.new(Sidereal::Page) do
        path '/no-channels'
        def channel_names = []
      end
      Sidereal::Page.register(silent)
      token = Sidereal::Signer.new('k' * 32).generate(
        { 'page' => '/no-channels', 'params' => {}, 'channels' => [], 'session' => nil },
        purpose: Sidereal::Page::STREAM_PURPOSE
      )

      expect(described_class.resolve_stream(token, context_with)).to be_nil
    end

    it 'resolves without a session when the page rendered without one' do
      token = described_class.stream_token(page_class.new, { id: '42' }, context_with)

      expect(described_class.resolve_stream(token, context_with)).not_to be_nil
    end

    it 'treats a rack.session without an id, such as a plain Hash, as no session' do
      token = described_class.stream_token(page_class.new, { id: '42' }, context_with(session: { 'user' => 'ada' }))

      expect(described_class.resolve_stream(token, context_with)).not_to be_nil
    end

    it 'binds a token to the session id however the store hands it back' do
      token = described_class.stream_token(page_class.new, { id: '42' }, context_with(session: session_with_id('s1')))

      expect(described_class.resolve_stream(token, context_with(session: double(:session, id: 's1')))).not_to be_nil
    end

    it 'rejects a token from another session' do
      token = described_class.stream_token(page_class.new, { id: '42' }, context_with(session: session_with_id('s1')))

      expect(described_class.resolve_stream(token, context_with(session: session_with_id('s2')))).to be_nil
    end

    it "streams a token from a session to a request with none, as from a browser that refuses cookies, without the session's channel" do
      token = described_class.stream_token(page_class.new(account_id: 'a9'), { id: '42' }, context_with(session: session_with_id('s1')))

      expect(described_class.resolve_stream(token, context_with).channels).to match(['orders.>', 'accounts.a9', own_channel])
      expect(described_class.resolve_stream(token, context_with(session: { 'user' => 'ada' })).channels)
        .to match(['orders.>', 'accounts.a9', own_channel])
    end

    it 'rejects a token from no session in a request with one' do
      token = described_class.stream_token(page_class.new, { id: '42' }, context_with)

      expect(described_class.resolve_stream(token, context_with(session: session_with_id('s1')))).to be_nil
    end

    it 'rejects a token signed with another secret' do
      other = Sidereal::Signer.new('b' * 64)
      token = described_class.stream_token(page_class.new, { id: '42' }, context_with, signer: other)

      expect(described_class.resolve_stream(token, context_with)).to be_nil
    end

    it 'rejects a token whose channels were tampered with' do
      token = described_class.stream_token(page_class.new, { id: '42' }, context_with)
      payload, signature = token.split('.')
      data = JSON.parse(Base64.urlsafe_decode64(payload))
      forged = Base64.urlsafe_encode64(JSON.generate(data.merge('channels' => ['>'])), padding: false)

      expect(described_class.resolve_stream("#{forged}.#{signature}", context_with)).to be_nil
    end

    it 'rejects data the signer signed for another purpose' do
      token = Sidereal.signer.generate({ 'page' => '/orders/:id', 'params' => { 'id' => '1' }, 'channels' => ['>'], 'session' => nil })

      expect(described_class.resolve_stream(token, context_with)).to be_nil
    end

    it 'rejects a token for a page key no class is registered under' do
      gone = Class.new(Sidereal::Page) { path '/gone-page' }
      Sidereal::Page.register(gone)
      token = described_class.stream_token(gone.new, {}, context_with)
      Sidereal::Page.registry.delete('/gone-page')

      expect(described_class.resolve_stream(token, context_with)).to be_nil
    end

    it 'rejects a token whose params no longer decode' do
      token = described_class.stream_token(page_class.new, { id: '42' }, context_with)
      Sidereal::Page.register(Class.new(Sidereal::Page) do
        path '/orders/:id'
        query_schema(id: Sidereal::Types::UUID::V4)
      end)

      expect(described_class.resolve_stream(token, context_with)).to be_nil
    end

    it 'refuses to sign a channel built from a value that is not one plain segment' do
      segment_page = Class.new(Sidereal::Page) do
        path '/segments/:id'
        def initialize(id:) = @id = id
        def channel_names = ["orders.#{channel_segment(@id)}"]
      end
      Sidereal::Page.register(segment_page)

      ['>', '*', 'a.b', '', nil].each do |id|
        expect { described_class.stream_token(segment_page.new(id:), { id: id.to_s }, context_with) }
          .to raise_error(ArgumentError, /not a single plain channel name segment/)
      end
      expect(Sidereal.signer.verify(described_class.stream_token(segment_page.new(id: 'a*b'), { id: 'a*b' }, context_with), purpose: Sidereal::Page::STREAM_PURPOSE))
        .to include('channels' => ['orders.a*b'])
    end

    it 'rejects a token whose data has the wrong shape' do
      signer = Sidereal.signer
      valid = { 'page' => '/orders/:id', 'params' => { 'id' => '1' }, 'channels' => ['orders.1'], 'session' => nil }
      [
        valid.merge('channels' => [1]),
        valid.merge('channels' => [nil]),
        valid.merge('channels' => ['orders..1']),
        valid.merge('channels' => ['>.orders']),
        valid.merge('channels' => 'orders.1'),
        valid.merge('channels' => []),
        valid.merge('page' => ['/orders/:id']),
        valid.merge('params' => 'id=1'),
        valid.merge('params' => [1]),
        valid.merge('stream' => 1)
      ].each do |data|
        token = signer.generate(data, purpose: Sidereal::Page::STREAM_PURPOSE)
        expect(described_class.resolve_stream(token, context_with, signer:)).to be_nil, "accepted #{data.inspect}"
      end
      token = signer.generate(valid, purpose: Sidereal::Page::STREAM_PURPOSE)
      expect(described_class.resolve_stream(token, context_with, signer:)).not_to be_nil
    end

    it 'rejects garbage' do
      expect(described_class.resolve_stream('nope', context_with)).to be_nil
      expect(described_class.resolve_stream('a.b.c', context_with)).to be_nil
    end
  end

  describe '.on' do
    it 'registers a reaction handler for a message class' do
      page_class = Class.new(Sidereal::Page) do
        on PageTestItemAdded do |evt|
          # handle
        end
      end

      expect(page_class.reactions).to have_key(PageTestItemAdded)
    end

    it 'registers the same reaction handler for multiple message classes' do
      page_class = Class.new(Sidereal::Page) do
        on PageTestItemAdded, PageTestNotification do |evt|
          # handle
        end
      end

      expect(page_class.reactions.keys).to include(PageTestItemAdded, PageTestNotification)
      expect(page_class.reactions[PageTestItemAdded]).to eq(page_class.reactions[PageTestNotification])
    end

    it 'registers the message type to reload on when given no block' do
      page_class = Class.new(Sidereal::Page) do
        on PageTestItemAdded, PageTestNotification
      end

      expect(page_class.correlation_types).to include(PageTestItemAdded.type, PageTestNotification.type)
      expect(page_class.reactions).not_to have_key(PageTestItemAdded)
    end

    it 'expands a source that answers sidereal_events into its message classes' do
      source = Module.new do
        def self.sidereal_events = [PageTestItemAdded, PageTestNotification]
      end
      reloading = Class.new(Sidereal::Page) { on source }
      handling = Class.new(Sidereal::Page) { on(source) { |evt| } }

      expect(reloading.correlation_types).to include(PageTestItemAdded.type, PageTestNotification.type)
      expect(handling.reactions.keys).to include(PageTestItemAdded, PageTestNotification)
      expect(handling.reactions[PageTestItemAdded]).to eq(handling.reactions[PageTestNotification])
    end

    it 'rejects a source whose sidereal_events is empty' do
      source = Module.new { def self.sidereal_events = [] }

      expect { Class.new(Sidereal::Page) { on source } }
        .to raise_error(ArgumentError, /answers sidereal_events with nothing/)
    end

    it 'requires at least one message class' do
      expect do
        Class.new(Sidereal::Page) do
          on do |evt|
            # handle
          end
        end
      end.to raise_error(ArgumentError, 'at least one message class is required')
    end

    it 'inherits reactions from the parent page' do
      parent = Class.new(Sidereal::Page) do
        on PageTestItemAdded do |evt|
        end
      end

      child = Class.new(parent) do
        on PageTestNotification do |evt|
        end
      end

      expect(child.reactions.keys).to include(PageTestItemAdded, PageTestNotification)
      expect(parent.reactions.keys).to include(PageTestItemAdded)
      expect(parent.reactions.keys).not_to include(PageTestNotification)
    end

    it 'inherits correlation types from the parent page' do
      parent = Class.new(Sidereal::Page) do
        on PageTestItemAdded
      end
      child = Class.new(parent) do
        on PageTestNotification
      end

      expect(child.correlation_types).to include(PageTestItemAdded.type, PageTestNotification.type)
      expect(parent.correlation_types).to include(PageTestItemAdded.type)
      expect(parent.correlation_types).not_to include(PageTestNotification.type)
    end

    it 'does not share reactions between page subclasses' do
      page_a = Class.new(Sidereal::Page) do
        on PageTestItemAdded do |evt|
        end
      end

      page_b = Class.new(Sidereal::Page) do
        on PageTestNotification do |evt|
        end
      end

      expect(page_a.reactions.keys).to include(PageTestItemAdded)
      expect(page_a.reactions.keys).not_to include(PageTestNotification)
      expect(page_b.reactions.keys).to include(PageTestNotification)
      expect(page_b.reactions.keys).not_to include(PageTestItemAdded)
    end
  end

  describe 'rendering' do
    it 'renders view_template as HTML' do
      page_class = Class.new(Sidereal::Page) do
        def initialize(items: [])
          @items = items
        end

        def view_template
          ul do
            @items.each { |item| li { item } }
          end
        end
      end

      page = page_class.new(items: ['Buy milk', 'Walk dog'])
      html = page.call
      expect(html).to include('<li>Buy milk</li>')
      expect(html).to include('<li>Walk dog</li>')
    end

    it 'renders an empty page' do
      page_class = Class.new(Sidereal::Page) do
        def view_template
          div { 'Empty' }
        end
      end

      html = page_class.new.call
      expect(html).to include('<div>Empty</div>')
    end
  end

  describe 'rendered command forms' do
    # A command form encodes its values through the codec of the app that
    # exposed the command, reached as +context.forms_codec+.
    let(:app) { Class.new(Sidereal::App) { handle PageTestItemAdded, PageTestNotification } }
    let(:context) do
      Class.new do
        def initialize(forms_codec) = @forms_codec = forms_codec
        def url(addr = nil, *) = addr.to_s
        attr_reader :forms_codec
      end.new(app.forms_codec)
    end

    let(:item_form) do
      Class.new(Sidereal::Components::BaseComponent) do
        def view_template
          command PageTestItemAdded do |f|
            f.text_field :title
          end
        end
      end
    end

    it 'register the command type on the page being rendered' do
      page = Class.new(Sidereal::Page) do
        def view_template
          command PageTestNotification do |f|
            f.text_field :text
          end
        end
      end

      expect(page.correlation_types).to be_empty
      page.new.call(context:)

      expect(page.correlation_types).to include(PageTestNotification.type)
    end

    it 'register from any depth of the component tree' do
      form = item_form
      page = Class.new(Sidereal::Page) do
        define_method(:view_template) { div { render form.new } }
      end

      page.new.call(context:)

      expect(page.correlation_types).to include(PageTestItemAdded.type)
    end

    it 'register nothing on a page that disabled causal reactivity' do
      page = Class.new(Sidereal::Page) do
        disable_causal_reactivity!
        on PageTestItemAdded

        def view_template
          command PageTestNotification do |f|
            f.text_field :text
          end
        end
      end

      expect(page.causal_reactivity?).to be false
      page.new.call(context:)

      expect(page.correlation_types).to include(PageTestItemAdded.type)
      expect(page.correlation_types).not_to include(PageTestNotification.type)
    end

    it 'inherit a disabled causal reactivity' do
      parent = Class.new(Sidereal::Page) { disable_causal_reactivity! }
      child = Class.new(parent)
      form = item_form
      grandchild = Class.new(child) do
        define_method(:view_template) { render form.new }
      end

      grandchild.new.call(context:)

      expect(Sidereal::Page.causal_reactivity?).to be true
      expect(child.causal_reactivity?).to be false
      expect(grandchild.correlation_types).to be_empty
    end

    it 'do not leak the rendering page past the render' do
      page = Class.new(Sidereal::Page) do
        def view_template = div { 'plain' }
      end

      page.new.call(context:)

      expect(Sidereal::Page.rendering).to be_nil
    end

    it 'register nothing when rendered outside a page' do
      html = item_form.new.call(context:)

      expect(html).to include('page_test.item_added')
      expect(Sidereal::Page.correlation_types).to be_empty
    end
  end

  describe 'PageContext reactions' do
    let(:page_context_class) { Sidereal::Page::PageContext }

    let(:page_class) do
      Class.new(Sidereal::Page) do
        path '/reactive'

        def self.load(_params, _ctx)
          new
        end

        def view_template
          div { 'loaded' }
        end

        on PageTestItemAdded do |evt|
          browser.patch_elements load(params)
        end
      end
    end

    it 'reacts to registered events by patching elements' do
      sse = FakeSSE.new('page_key' => '/reactive', 'params' => {})
      page_context = page_context_class.new(sse, nil, page_class, params: {})

      evt = PageTestItemAdded.new(payload: { title: 'hello' })
      page_context.react(evt)

      expect(sse.patches.size).to eq(1)
    end

    it 'reloads and patches the page when registered without a block' do
      loaded_with = :unset
      blockless_page = Class.new(Sidereal::Page) do
        path '/blockless/:id'

        def initialize(params)
          @params = params
        end

        def view_template
          div { 'reloaded' }
        end

        on PageTestItemAdded
      end
      blockless_page.define_singleton_method(:load) do |params, _ctx|
        loaded_with = params
        new(params)
      end

      sse = FakeSSE.new('page_key' => '/blockless/:id', 'params' => { 'id' => '7' })
      page_context = page_context_class.new(sse, nil, blockless_page, params: { id: '7' })

      page_context.react(PageTestItemAdded.new(payload: { title: 'hello' }))

      expect(loaded_with).to eq({ id: '7' })
      expect(sse.patches.size).to eq(1)
      expect(sse.patches.first[:component]).to be_a(blockless_page)
    end

    it 'reloads on a message produced as a consequence of a registered type' do
      page = Class.new(Sidereal::Page) do
        path '/consequence'
        def self.load(_params, _ctx) = new
        def view_template = div { 'reloaded' }
        on PageTestItemAdded
      end

      sse = FakeSSE.new('page_key' => '/consequence', 'params' => {})
      page_context = page_context_class.new(sse, nil, page, params: {})

      cmd = PageTestItemAdded.new(payload: { title: 'hello' })
      evt = cmd.correlate(PageTestNotification.new(payload: { text: 'added' }))
      page_context.react(evt)

      expect(evt.correlation_type).to eq(PageTestItemAdded.type)
      expect(sse.patches.size).to eq(1)
      expect(sse.patches.first[:component]).to be_a(page)
    end

    it 'reloads on a registered type that arrives with another chain root' do
      page = Class.new(Sidereal::Page) do
        path '/own-type'
        def self.load(_params, _ctx) = new
        def view_template = div { 'reloaded' }
        on PageTestNotification
      end

      sse = FakeSSE.new('page_key' => '/own-type', 'params' => {})
      page_context = page_context_class.new(sse, nil, page, params: {})

      cmd = PageTestItemAdded.new(payload: { title: 'hello' })
      evt = cmd.correlate(PageTestNotification.new(payload: { text: 'added' }))
      page_context.react(evt)

      expect(evt.correlation_type).to eq(PageTestItemAdded.type)
      expect(sse.patches.size).to eq(1)
    end

    it 'prefers the handler for the exact message class over a correlation match' do
      handled = []
      page = Class.new(Sidereal::Page) do
        path '/precedence'
        def self.load(_params, _ctx) = new
        def view_template = div { 'reloaded' }
        on PageTestItemAdded
        on PageTestNotification do |evt|
          handled << evt
        end
      end

      sse = FakeSSE.new('page_key' => '/precedence', 'params' => {})
      page_context = page_context_class.new(sse, nil, page, params: {})

      cmd = PageTestItemAdded.new(payload: { title: 'hello' })
      evt = cmd.correlate(PageTestNotification.new(payload: { text: 'added' }))
      page_context.react(evt)

      expect(handled).to eq([evt])
      expect(sse.patches).to be_empty
    end

    it 'ignores events without a registered handler' do
      sse = FakeSSE.new('page_key' => '/reactive', 'params' => {})
      page_context = page_context_class.new(sse, nil, page_class, params: {})

      evt = PageTestNotification.new(payload: { text: 'hi' })
      page_context.react(evt)

      expect(sse.patches).to be_empty
    end

    it 'gives reactions the params it was built with' do
      captured_params = nil
      page_with_params = Class.new(Sidereal::Page) do
        path '/with-params/:id'
        query_schema(id: Sidereal::Types::Integer, filter?: Sidereal::Types::String)
        on PageTestItemAdded do |evt|
          captured_params = params
        end
      end

      sse = FakeSSE.new('page_key' => '/with-params/:id', 'params' => { 'id' => '1' })
      page_context = page_context_class.new(sse, nil, page_with_params, params: { id: 42, filter: 'active' })

      page_context.react(PageTestItemAdded.new(payload: { title: 'test' }))

      expect(captured_params).to eq({ id: 42, filter: 'active' })
    end
  end

  describe '.stream' do
    let(:pubsub) { Sidereal::PubSub::Memory.new }

    it 'renders the page from the given params, then reacts to messages on the channel' do
      loaded = []
      page_class = Class.new(Sidereal::Page) do
        path '/stream/:id'

        define_singleton_method(:load) do |params, _ctx|
          loaded << params
          new
        end

        def view_template = div { 'loaded' }

        on PageTestNotification do |evt|
          browser.patch_elements evt.payload.text
        end
      end
      sse = FakeSSE.new

      Sync do |task|
        channel = pubsub.subscribe('stream.a', 'stream.b')
        runner = task.async { page_class.stream(channel, sse, { id: '42' }, nil) }
        pubsub.publish('stream.b', PageTestNotification.new(payload: { text: 'hello' }))
        channel.stop
        runner.wait
      end

      expect(loaded).to eq([{ id: '42' }])
      expect(sse.patches.map { |patch| patch[:component] }).to match([an_instance_of(page_class), 'hello'])
    end
  end

  describe '.stream, with live reload' do
    let(:pubsub) { Sidereal::PubSub::Memory.new }
    let(:registry) { Sidereal::Assets.new }
    let(:renders) { [] }
    let(:page_class) do
      renders = self.renders
      Class.new(Sidereal::Page) do
        path '/live'

        define_singleton_method(:load) do |_params, _ctx|
          renders << :render
          new
        end

        def view_template = div { 'live' }
      end
    end

    # An app-like context mounted at /app, whose class has +registry+.
    def ctx_for(registry)
      Class.new do
        define_singleton_method(:assets) { registry }
        def script_name = '/app'
      end.new
    end

    include_context 'tmp files'

    before do
      Sidereal.config.config!('sidereal.assets.live_reload') { true }
      Sidereal.config.build!
    end

    # A URL as the sync script quotes it.
    def url(href) = JSON.generate(href, script_safe: true)

    def stream(sse, live: true)
      Sync do |task|
        channel = pubsub.subscribe(Sidereal::Assets::CHANNEL)
        runner = task.async { page_class.stream(channel, sse, {}, ctx_for(registry), live:) }
        yield
        channel.stop
        runner.wait
      end
    end

    it "sends the app's current stylesheet and script URLs when it connects, and when assets change" do
      registry.stylesheet 'app.css', path: write('app.css', 'a {}')
      registry.javascript 'app.js', js: 'a()'
      sse = FakeSSE.new

      stream(sse) do
        write('app.css', 'b {}')
        pubsub.publish(Sidereal::Assets::CHANNEL, Sidereal::Assets::Changed.new)
      end

      expect(sse.scripts.size).to eq(2)
      first, second = sse.scripts
      expect(first).to start_with(Sidereal::Assets::LiveReload::SCRIPT)
      expect(first).to include(url("/app#{registry.path('app.js')}"))
      expect(first).not_to include(url("/app#{registry.path('app.css')}"))
      expect(second).to include(url("/app#{registry.path('app.css')}"))
      expect(renders.size).to eq(1)
    end

    it 'renders the page again when a file it may link changes' do
      registry.file 'logo.svg', path: write('logo.svg', '<svg/>')
      sse = FakeSSE.new

      stream(sse) do
        pubsub.publish(Sidereal::Assets::CHANNEL, Sidereal::Assets::Changed.new)
        write('logo.svg', '<svg></svg>')
        pubsub.publish(Sidereal::Assets::CHANNEL, Sidereal::Assets::Changed.new)
      end

      expect(renders.size).to eq(2)
      expect(sse.patches.size).to eq(2)
    end

    # As for a page a route rendered from more than its params, which
    # rendering again would replace.
    it "syncs a page's assets without rendering it when the page isn't live" do
      registry.stylesheet 'app.css', path: write('app.css', 'a {}')
      registry.file 'logo.svg', path: write('logo.svg', '<svg/>')
      sse = FakeSSE.new

      stream(sse, live: false) do
        pubsub.publish(Sidereal::Assets::CHANNEL, Sidereal::Assets::Changed.new)
        write('app.css', 'b {}')
        write('logo.svg', '<svg></svg>')
        pubsub.publish(Sidereal::Assets::CHANNEL, Sidereal::Assets::Changed.new)
      end

      expect(renders).to be_empty
      expect(sse.patches).to be_empty
      expect(sse.scripts.size).to eq(3)
      expect(sse.scripts.last).to include(url("/app#{registry.path('app.css')}"))
    end
  end

  describe 'PageContext#run' do
    let(:pubsub) { Sidereal::PubSub::Memory.new }
    let(:sse) { FakeSSE.new('page_key' => '/coalescing', 'params' => {}) }
    # load announces each render on +started+, then parks until +gate+ lets it finish.
    let(:started) { Async::Queue.new }
    let(:gate) { Async::Queue.new }

    let(:page_class) do
      started = self.started
      gate = self.gate
      Class.new(Sidereal::Page) do
        path '/coalescing'

        define_singleton_method(:load) do |_params, _ctx|
          started << :render
          gate.pop
          new
        end

        def view_template = div { 'page' }

        on PageTestItemAdded
        on PageTestNotification do |evt|
          browser.patch_elements evt.payload.text
        end
      end
    end

    def item = PageTestItemAdded.new(payload: { title: 'x' })
    def note(text) = PageTestNotification.new(payload: { text: })

    # Runs the page against a channel. The block publishes and steers renders;
    # afterwards every remaining render is released and the channel stopped.
    def run_page
      Sync do |task|
        channel = pubsub.subscribe('coalescing')
        page_context = Sidereal::Page::PageContext.new(sse, nil, page_class, params: {})
        runner = task.async { page_context.run(channel) }
        yield ->(msg) { pubsub.publish('coalescing', msg) }
        gate.close
        channel.stop
        runner.wait
      end
    end

    def renders = sse.patches.count { |patch| patch[:component].is_a?(page_class) }

    it 'reloads once for a single message' do
      run_page do |publish|
        publish.(item)
        started.pop
      end

      expect(renders).to eq(1)
    end

    it 'renders once more for a burst of reloads arriving during a render' do
      run_page do |publish|
        publish.(item)
        started.pop # first render in flight
        5.times { publish.(item) }
        gate << :go
        started.pop # the trailing render
      end

      expect(renders).to eq(2)
    end

    it 'runs every handler in order and keeps the latest reload in its place' do
      run_page do |publish|
        publish.(item)
        started.pop
        publish.(item)
        publish.(note('a'))
        publish.(note('b'))
        publish.(item)
        gate << :go
        started.pop
      end

      sequence = sse.patches.map { |patch| patch[:component].is_a?(page_class) ? :render : patch[:component] }
      expect(sequence).to eq([:render, 'a', 'b', :render])
    end

    it 'propagates an exception raised by a reaction' do
      failing = Class.new(Sidereal::Page) do
        path '/coalescing-failing'
        def self.load(_params, _ctx) = raise('boom')
        def view_template = div { 'page' }
        on PageTestItemAdded
      end

      expect {
        Sync do |task|
          channel = pubsub.subscribe('failing')
          page_context = Sidereal::Page::PageContext.new(sse, nil, failing, params: {})
          runner = task.async { page_context.run(channel) }
          pubsub.publish('failing', item)
          runner.wait
        end
      }.to raise_error(RuntimeError, 'boom')
    end
  end

  describe 'queries in a stream' do
    let(:pubsub) { Sidereal::PubSub::Memory.new }
    let(:sse) { FakeSSE.new }
    # Each load is announced on +loads+ with its params. It waits for +gate+
    # when +gated+.
    let(:loads) { Async::Queue.new }
    let(:gate) { Async::Queue.new }
    let(:gated) { false }
    let(:params) { { id: '1', account: 7, q: 'old' } }
    let(:page_class) do
      loads, gate, gated = self.loads, self.gate, self.gated
      Class.new(Sidereal::Page) do
        path '/shops/:id/search'
        query_schema do
          attribute :account, Sidereal::Types::Integer
          filter? :q, String
          filter? :from, Sidereal::Types::Date
          filter? :tags, Sidereal::Types::Array[String]
        end
        on PageTestItemAdded
        on PageTestNotification do |evt|
          browser.patch_elements "#{evt.payload.text} #{params[:q]}"
        end

        attr_reader :params

        define_method(:initialize) { |params| @params = params }

        define_singleton_method(:load) do |params, _ctx|
          loads << params
          gate.pop if gated
          new(params)
        end

        # A filter that changes what the page listens to.
        def channel_names = params[:q] == 'elsewhere' ? ['other'] : ['shop', 'system']

        def view_template = div { params[:q] }
      end
    end
    let(:ctx) { Struct.new(:script_name) { def url(path, _absolute) = "#{script_name}#{path}" }.new('/app') }

    def item = PageTestItemAdded.new(payload: { title: 'x' })

    def query(stream: 'tab1', sequence: nil, form: nil, rendered: nil, **payload)
      metadata = {
        Sidereal::Query::STREAM_KEY => stream,
        Sidereal::Query::SEQUENCE_KEY => sequence,
        Sidereal::Query::FORM_KEY => form,
        Sidereal::Query::RENDERED_KEY => rendered
      }.compact
      page_class.query_class.new(payload: { id: '1', account: 7, **payload }, metadata:)
    end

    # Streams the page, yielding a publisher once the first render has loaded.
    # Whatever is published gets rendered before this returns.
    def stream(id: 'tab1', channel_names: %w[system shop])
      Sync do |task|
        channel = pubsub.subscribe('shop')
        runner = task.async { page_class.stream(channel, sse, params, ctx, id:, channel_names:) }
        loads.pop
        yield ->(*messages) { messages.each { |message| pubsub.publish('shop', message) } }
        gate.close
        channel.stop
        runner.wait
      end
    end

    def rendered
      sse.patches.map { |patch| patch[:component] }.map { |component| component.is_a?(page_class) ? component.params : component }
    end

    def urls = sse.scripts.filter_map { |script| script[/location\.origin \+ path \+ location\.hash\)\)\("(.*?)"\)/, 1] }

    it 'renders with the filters of the last query from then on' do
      stream do |publish|
        publish.(query(q: 'tea', from: Date.new(2026, 1, 2)))
        loads.pop
        publish.(item)
      end

      expect(rendered).to eq([params, *[{ id: '1', account: 7, q: 'tea', from: Date.new(2026, 1, 2) }] * 2])
    end

    it 'clears the filters a query leaves out' do
      stream { |publish| publish.(query) }

      expect(rendered.last).to eq({ id: '1', account: 7 })
      expect(sse.patched_signals).to eq([{ 'page_query' => '' }])
    end

    it 'takes only the filters from a query' do
      stream { |publish| publish.(query(id: '2', account: 8, q: 'tea')) }

      expect(rendered.last).to eq({ id: '1', account: 7, q: 'tea' })
    end

    it 'gives handlers the current filters' do
      stream { |publish| publish.(query(q: 'tea'), PageTestNotification.new(payload: { text: 'found' })) }

      expect(rendered).to include('found tea')
    end

    it 'ignores a query for another stream, or for none' do
      stream { |publish| publish.(query(stream: 'tab2', q: 'tea'), query(stream: nil, q: 'tea')) }
      expect(rendered).to eq([params])
    end

    it 'takes no queries in a stream without an id' do
      stream(id: nil) { |publish| publish.(query(stream: nil, q: 'tea')) }
      expect(rendered).to eq([params])
    end

    it 'ignores a query older than the last one, and applies one without a number' do
      stream do |publish|
        publish.(query(q: 'two', sequence: 2), query(q: 'one', sequence: 1))
        expect(loads.pop[:q]).to eq('two')
        publish.(query(q: 'any'))
        expect(loads.pop[:q]).to eq('any')
        publish.(query(q: 'one', sequence: 1), query(q: 'three', sequence: 3))
        expect(loads.pop[:q]).to eq('three')
      end
      expect(rendered.last[:q]).to eq('three')
    end

    it 'updates the signal and the URL, and clears the errors of the form' do
      stream { |publish| publish.(query(q: 'a b&c', tags: %w[x y], form: 'search-cmd', sequence: 4)) }

      encoded = 'q=a+b%26c&tags%5B%5D=x&tags%5B%5D=y'
      expect(sse.patched_signals).to eq([{ 'page_query' => encoded }])
      expect(urls.size).to eq(1)
      url = URI(urls.first)
      expect(url.path).to eq('/app/shops/1/search')
      expect(page_class.parse_params(Rack::Utils.parse_nested_query(url.query).merge('id' => '1')).value).to eq(rendered.last)
      expect(sse.scripts.first).to include(%q[("search-cmd", {"q":"","from":"","tags":""}, 4)])
    end

    it 'tells each page it loads its params, and the form that sent the filters until they are shown' do
      stream do |publish|
        publish.(query(q: 'tea', form: 'search-query'))
        loads.pop
        publish.(item)
      end

      changed = { id: '1', account: 7, q: 'tea' }
      expect(sse.patches.map { |patch| patch[:component].current_query.to_h })
        .to eq([{ params:, form: nil }, { params: changed, form: 'search-query' }, { params: changed, form: nil }])
    end

    it "keeps a form's id from closing the script tag or its string" do
      stream { |publish| publish.(query(form: %q(x"<b></script><!--))) }

      expect(sse.scripts.first).not_to include('<')
      expect(sse.scripts.first).to include('("x\"\u003cb>')
    end

    context 'when the new filters change the page channels' do
      it 'navigates to the new URL instead of patching the page' do
        stream { |publish| publish.(query(q: 'elsewhere'), item) }

        expect(rendered).to eq([params])
        expect(sse.scripts).to eq([%q[((path) => location.replace(location.origin + path))("/app/shops/1/search?account=7&q=elsewhere")]])
      end

      it 'navigates once, whatever arrives before the browser leaves' do
        stream do |publish|
          publish.(query(q: 'elsewhere'))
          loads.pop
          publish.(item)
        end

        expect(rendered).to eq([params])
        expect(sse.scripts.size).to eq(1)
      end

      it 'does so on reconnect too' do
        sse.signals['page_query'] = 'q=elsewhere'
        stream { |_| nil }

        expect(rendered).to be_empty
        expect(sse.scripts.size).to eq(1)
      end
    end

    describe 'on reconnect' do
      def first_render(page_query)
        sse.signals['page_query'] = page_query
        stream { |_| nil }
        rendered.first
      end

      it "starts from the browser's filters" do
        expect(first_render('q=tea&tags[]=x')).to eq({ id: '1', account: 7, q: 'tea', tags: ['x'] })
      end

      it 'starts without filters once they were all cleared' do
        expect(first_render('')).to eq({ id: '1', account: 7 })
      end

      it 'ignores params that are not filters' do
        expect(first_render('q=tea&account=8&id=2')).to eq({ id: '1', account: 7, q: 'tea' })
      end

      [
        ['an invalid value', 'q=tea&from=nope'],
        ['too many bytes', "q=#{'a' * Sidereal::Query::MAX_BYTES}"],
        ['a malformed escape', 'q=%zz'],
        ['invalid UTF-8', 'q=%ff'],
        ['conflicting keys', 'q=a&q[]=b'],
        ['something other than a String', { 'q' => 'tea' }]
      ].each do |name, value|
        it "ignores #{name}" do
          expect(first_render(value)).to eq(params)
        end
      end
    end

    it 'ignores filters from the browser in a stream without an id, or for a page without filters' do
      sse.signals['page_query'] = 'q=tea'
      stream(id: nil) { |_| nil }
      expect(rendered).to eq([params])

      plain = Class.new(Sidereal::Page) { path '/plain' }
      expect { Sidereal::Page::PageContext.new(sse, ctx, plain, params: {}, id: 'tab1') }.not_to raise_error
    end

    context 'with loads that take a while' do
      let(:gated) { true }

      it 'renders once more for a burst of queries, with the last one' do
        stream do |publish|
          publish.(*%w[t te tea].map { |q| query(q:) })
          gate << :go
        end

        expect(rendered.map { |params| params[:q] }).to eq(%w[old tea])
        expect(urls).to eq(['/app/shops/1/search?account=7&q=tea'])
      end

      it "loads again when a query the app rendered arrives, so older results don't replace it" do
        stream do |publish|
          publish.(query(q: 'tea', rendered: true))
          task = Async::Task.current
          task.yield until gate.waiting_count.positive?
          gate << :go
          expect(loads.pop[:q]).to eq('tea')
        end

        expect(rendered.map { |params| params[:q] }).to eq(['tea'])
        expect(urls.size).to eq(1)
      end
    end

    it 'updates the filters, signal and URL without rendering a query the app rendered' do
      stream do |publish|
        Async::Task.current.sleep(0.01) # let the first render finish
        publish.(query(q: 'tea', rendered: true))
        Async::Task.current.sleep(0.01)
        expect(rendered.size).to eq(1)
        expect(urls.size).to eq(1)
        expect(sse.patched_signals).to eq([{ 'page_query' => 'q=tea' }])
        publish.(item)
      end

      expect(rendered.map { |params| params[:q] }).to eq(%w[old tea])
    end

    context 'when the page handles its query' do
      before do
        page_class.on(page_class.query_class) { |query| browser.patch_elements "#{query.payload.q}=#{params[:q]}" }
      end

      it 'runs the handler instead of a reload, with the new filters' do
        stream { |publish| publish.(query(q: 'tea')) }

        expect(rendered).to eq([params, 'tea=tea'])
        expect(urls.size).to eq(1)
      end

      it 'runs it only for the last query in a burst' do
        stream { |publish| publish.(*%w[t te tea].map { |q| query(q:) }) }

        expect(rendered.grep(String)).to eq(['tea=tea'])
      end

      it "doesn't run it for a query the app rendered, or for another stream" do
        stream { |publish| publish.(query(q: 'tea', stream: 'tab2'), query(q: 'tea', rendered: true)) }

        expect(rendered.grep(String)).to be_empty
      end
    end
  end

  describe '.resolve_query' do
    let(:page_class) do
      Class.new(Sidereal::Page) do
        path '/shops/:id'
        query_schema do
          attribute :account, Sidereal::Types::Integer
          filter? :q, String
          filter? :size, Sidereal::Types::Integer
        end
      end
    end

    it 'takes the filters from the browser, and the rest from the params' do
      result = page_class.resolve_query({ id: '1', account: 7, q: 'old' }, { 'id' => '2', 'account' => '8', 'size' => '3', 'x' => 'y' })

      expect(result).to be_valid
      expect(result.value.to_h.compact).to eq({ id: '1', account: 7, size: 3 })
    end

    it 'reports invalid filters by name' do
      expect(page_class.resolve_query({ id: '1', account: 7 }, { 'size' => 'big' }).errors.keys).to eq([:size])
    end
  end

  describe '.path_for' do
    def page(path) = Class.new(Sidereal::Page) { path path; query_schema { filter? :q, String } }

    it 'encodes each segment and value, so parsing it gives the same params' do
      params = { id: '/evil.com?a#b', q: %q("</script> é) }
      path = page('/:id/items').path_for(params)

      expect(path).to match(%r{\A/%2Fevil\.com%3Fa%23b/items\?q=[^<"/]+\z})
      expect(page('/').path_for({})).to eq('/')
      expect(page('items').path_for({})).to eq('/items')
      expect(page('/:id/items').parse_params('id' => Rack::Utils.unescape_path(path.split('/')[1]), **Rack::Utils.parse_nested_query(path.split('?')[1])).value)
        .to eq(params)
    end
  end

  describe 'default system notification reactions' do
    let(:page_context_class) { Sidereal::Page::PageContext }

    let(:page_class) do
      Class.new(Sidereal::Page) do
        path '/sys'
        def self.load(_p, _c) = new
        def view_template = div { 'x' }
      end
    end

    def build_retry_evt
      Sidereal::System::NotifyRetry.new(payload: {
        command_type: 'todos.add',
        command_id: SecureRandom.uuid,
        command_payload: { title: 'x' },
        retry_count: 2,
        retry_at: Time.now.iso8601(6),
        error_class: 'RuntimeError',
        error_message: 'boom',
        backtrace: ['a.rb:1', 'b.rb:2']
      })
    end

    def build_failure_evt
      Sidereal::System::NotifyFailure.new(payload: {
        command_type: 'todos.add',
        command_id: SecureRandom.uuid,
        command_payload: { title: 'x' },
        retry_count: 5,
        error_class: 'RuntimeError',
        error_message: 'permanent',
        backtrace: []
      })
    end

    it 'subclasses inherit reactions for both system commands' do
      expect(page_class.reactions).to have_key(Sidereal::System::NotifyRetry)
      expect(page_class.reactions).to have_key(Sidereal::System::NotifyFailure)
    end

    it 'reacts to NotifyRetry by patching SystemNotifyRetry to body, prepend mode' do
      sse = FakeSSE.new('page_key' => '/sys', 'params' => {})
      page_context = page_context_class.new(sse, nil, page_class, params: {})

      page_context.react(build_retry_evt)

      expect(sse.patches.size).to eq(1)
      patch = sse.patches.first
      expect(patch[:component]).to be_a(Sidereal::Components::SystemNotifyRetry)
      expect(patch[:options]).to eq(mode: 'prepend', selector: '#sidereal-sysnotify-stack')
    end

    it 'reacts to NotifyFailure by patching SystemNotifyFailure to body, prepend mode' do
      sse = FakeSSE.new('page_key' => '/sys', 'params' => {})
      page_context = page_context_class.new(sse, nil, page_class, params: {})

      page_context.react(build_failure_evt)

      expect(sse.patches.size).to eq(1)
      patch = sse.patches.first
      expect(patch[:component]).to be_a(Sidereal::Components::SystemNotifyFailure)
      expect(patch[:options]).to eq(mode: 'prepend', selector: '#sidereal-sysnotify-stack')
    end

    it 'allows a user page to override the default NotifyFailure reaction' do
      called_with = nil
      override = Class.new(Sidereal::Page) do
        path '/sys-override'
        def self.load(_p, _c) = new
        def view_template = div { 'x' }
        on(Sidereal::System::NotifyFailure) { |evt| called_with = evt }
      end

      sse = FakeSSE.new('page_key' => '/sys-override', 'params' => {})
      page_context = page_context_class.new(sse, nil, override, params: {})

      evt = build_failure_evt
      page_context.react(evt)

      expect(called_with).to eq(evt)
      # The default patch_elements call should NOT have run.
      expect(sse.patches).to be_empty
    end
  end
end
