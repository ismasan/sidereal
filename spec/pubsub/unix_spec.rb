# frozen_string_literal: true

require 'spec_helper'
require 'async'
require 'tmpdir'
require 'sidereal/pubsub/unix'
require 'sidereal/elector/file_system'

UnixPubSubMsg = Sidereal::Message.define('unix_pubsub_spec.event') do
  attribute :tag, Sidereal::Types::String
end

# Payload of non-JSON-native types — the codec has to carry these over the
# socket and back.
UnixPubSubRich = Sidereal::Message.define('unix_pubsub_spec.rich') do
  attribute :at, Sidereal::Types::Time
  attribute :on, Sidereal::Types::Date
  attribute :kind, Sidereal::Types::Symbol
end

UnixPubSubQuery = Sidereal::Query.define('unix_pubsub_spec.query') do
  filter? :from, Sidereal::Types::Date
end

RSpec.describe Sidereal::PubSub::Unix do
  around(:each) do |example|
    # Use /tmp directly so socket paths fit inside the 104-byte sun_path limit
    # (macOS's default tmpdir under /var/folders/... is too long).
    Dir.mktmpdir(['srl-', ''], '/tmp') do |root|
      @root = root
      example.run
    end
  end

  def build_pubsub(elector: Sidereal::Elector::AlwaysLeader.new, **overrides)
    described_class.new(
      socket_path: File.join(@root, 'pubsub.sock'),
      reconnect_min: 0.01,
      reconnect_max: 0.02,
      elector: elector,
      **overrides
    )
  end

  let(:pubsub) { build_pubsub }

  # Subscribe to `pattern` (or an Array of patterns) and start a consumer fiber, then run `body` and stop.
  # Returns the messages delivered.
  def collect_from(pattern, body)
    received = []
    Sync do |task|
      pubsub.start(task)
      channel = pubsub.subscribe(*Array(pattern))
      consumer = task.async { channel.start { |m, _| received << m } }
      body.call(pubsub)
      # Allow async fan-out to settle (frame goes over socket → broker → back).
      sleep 0.05
      channel.stop
      consumer.wait
    end
    received
  end

  describe '#start' do
    it 'compiles the codec it serializes with, so an unrepresentable type fails at boot' do
      codec = Sourced::Message::JSONCodec.new
      pubsub = build_pubsub(codec: codec)

      Sync { |task| expect { pubsub.start(task) }.to change(codec, :compiled?).from(false).to(true) }
    end
  end

  it "carries a query and its metadata to a stream's private channel" do
    metadata = { Sidereal::Query::STREAM_KEY => 'a1', Sidereal::Query::SEQUENCE_KEY => 3, Sidereal::Query::RENDERED_KEY => true }
    query = UnixPubSubQuery.new(payload: { from: Date.new(2026, 1, 2) }, metadata:)
    channel = Sidereal::Page.stream_channel_for('a1')

    received = collect_from(channel, ->(p) { p.publish(channel, query) })

    expect(received).to eq([query])
  end

  describe 'exact-match subscription' do
    it 'delivers messages published to the exact channel name' do
      evt = UnixPubSubMsg.new(payload: { tag: 'a' })
      received = collect_from('donations.111', ->(p) { p.publish('donations.111', evt) })
      expect(received.map { |m| m.payload.tag }).to eq(['a'])
    end

    it 'round-trips payload values as the types their schema declares' do
      evt = UnixPubSubRich.new(payload: { at: Time.at(1_735_689_600).utc, on: Date.new(2026, 1, 2), kind: :urgent })
      received = collect_from('rich.1', ->(p) { p.publish('rich.1', evt) })

      expect(received.size).to eq(1)
      payload = received.first.payload
      expect(payload.at).to be_a(Time).and eq(evt.payload.at)
      expect(payload.on).to be_a(Date).and eq(Date.new(2026, 1, 2))
      expect(payload.kind).to eq(:urgent)
    end

    it 'does not deliver messages from other channels' do
      received = collect_from('donations.111', lambda do |p|
        p.publish('donations.222', UnixPubSubMsg.new(payload: { tag: 'b' }))
        p.publish('campaigns.x', UnixPubSubMsg.new(payload: { tag: 'c' }))
      end)
      expect(received).to be_empty
    end
  end

  describe '`*` wildcard subscription' do
    it 'matches exactly one segment' do
      received = collect_from('donations.*', lambda do |p|
        p.publish('donations.111', UnixPubSubMsg.new(payload: { tag: 'a' }))
        p.publish('donations.222', UnixPubSubMsg.new(payload: { tag: 'b' }))
      end)
      expect(received.map { |m| m.payload.tag }).to contain_exactly('a', 'b')
    end

    it 'does not match deeper paths' do
      received = collect_from('donations.*', lambda do |p|
        p.publish('donations.111.created', UnixPubSubMsg.new(payload: { tag: 'a' }))
      end)
      expect(received).to be_empty
    end
  end

  describe '`>` wildcard subscription' do
    it 'matches one or more segments' do
      received = collect_from('donations.>', lambda do |p|
        p.publish('donations.111', UnixPubSubMsg.new(payload: { tag: 'a' }))
        p.publish('donations.222.created', UnixPubSubMsg.new(payload: { tag: 'b' }))
      end)
      expect(received.map { |m| m.payload.tag }).to contain_exactly('a', 'b')
    end

    it 'matches everything when used alone' do
      received = collect_from('>', lambda do |p|
        p.publish('a.b', UnixPubSubMsg.new(payload: { tag: 'a' }))
        p.publish('c.d.e', UnixPubSubMsg.new(payload: { tag: 'b' }))
      end)
      expect(received.map { |m| m.payload.tag }).to contain_exactly('a', 'b')
    end
  end

  describe 'private channels' do
    it 'delivers to a subscription to the exact name, not to wildcards' do
      publish = ->(p) { p.publish('sidereal.sessions.abc', UnixPubSubMsg.new(payload: { tag: 'a' })) }

      expect(collect_from(['>', 'sidereal.sessions.*'], publish)).to be_empty
      expect(collect_from(['>', 'sidereal.sessions.abc'], publish).map { |m| m.payload.tag }).to eq(['a'])
    end
  end

  describe 'exact + wildcard coexistence' do
    it 'delivers to both subscribers' do
      exact_received = []
      wild_received = []
      Sync do |task|
        pubsub.start(task)
        exact_ch = pubsub.subscribe('donations.111')
        wild_ch = pubsub.subscribe('donations.*')

        ec = task.async { exact_ch.start { |m, _| exact_received << m } }
        wc = task.async { wild_ch.start { |m, _| wild_received << m } }

        pubsub.publish('donations.111', UnixPubSubMsg.new(payload: { tag: 'x' }))
        sleep 0.05
        exact_ch.stop
        wild_ch.stop
        ec.wait
        wc.wait
      end

      expect(exact_received.map { |m| m.payload.tag }).to eq(['x'])
      expect(wild_received.map { |m| m.payload.tag }).to eq(['x'])
    end
  end

  describe 'subscription to several patterns' do
    it 'delivers messages matching any of them on one channel' do
      received = collect_from(['orders.>', 'system'], lambda do |p|
        p.publish('orders.1', UnixPubSubMsg.new(payload: { tag: 'a' }))
        p.publish('system', UnixPubSubMsg.new(payload: { tag: 'b' }))
        p.publish('campaigns.1', UnixPubSubMsg.new(payload: { tag: 'c' }))
      end)
      expect(received.map { |m| m.payload.tag }).to eq(%w[a b])
    end

    it 'delivers a message matching several of them once' do
      received = collect_from(['orders.>', 'orders.*', 'orders.1'], ->(p) { p.publish('orders.1', UnixPubSubMsg.new(payload: { tag: 'a' })) })
      expect(received.map { |m| m.payload.tag }).to eq(['a'])
    end

    it 'stops delivery on every pattern when the channel stops' do
      received = []
      Sync do |task|
        pubsub.start(task)
        channel = pubsub.subscribe('orders.1', 'system.>')
        consumer = task.async { channel.start { |m, _| received << m } }
        pubsub.publish('orders.1', UnixPubSubMsg.new(payload: { tag: 'a' }))
        channel.stop
        pubsub.publish('orders.1', UnixPubSubMsg.new(payload: { tag: 'b' }))
        pubsub.publish('system.x', UnixPubSubMsg.new(payload: { tag: 'c' }))
        consumer.wait
      end
      expect(received.map { |m| m.payload.tag }).to eq(['a'])
    end

    it 'requires at least one pattern' do
      expect { pubsub.subscribe }.to raise_error(ArgumentError, /at least one/)
    end

    it 'validates every pattern' do
      expect { pubsub.subscribe('orders.1', 'bad..x') }.to raise_error(ArgumentError, /empty segment/)
    end
  end

  describe '#unsubscribe (via Channel#stop)' do
    it 'removes a subscriber so further publishes skip it' do
      received = []
      Sync do |task|
        pubsub.start(task)
        channel = pubsub.subscribe('donations.*')
        consumer = task.async { channel.start { |m, _| received << m } }

        pubsub.publish('donations.111', UnixPubSubMsg.new(payload: { tag: 'before' }))
        sleep 0.05
        channel.stop
        pubsub.publish('donations.222', UnixPubSubMsg.new(payload: { tag: 'after' }))
        consumer.wait
      end
      expect(received.map { |m| m.payload.tag }).to eq(['before'])
    end
  end

  describe 'subscription / publish validation' do
    it 'rejects an empty pattern' do
      expect { pubsub.subscribe('') }.to raise_error(ArgumentError)
    end

    it 'rejects publishing with wildcards' do
      expect { pubsub.publish('a.*', UnixPubSubMsg.new(payload: { tag: 'x' })) }
        .to raise_error(ArgumentError, /wildcards are not allowed/)
    end
  end

  describe 'in-process loopback determinism' do
    it 'delivers a published message exactly once to a local subscriber' do
      received = []
      Sync do |task|
        pubsub.start(task)
        channel = pubsub.subscribe('donations.111')
        consumer = task.async { channel.start { |m, _| received << m } }

        pubsub.publish('donations.111', UnixPubSubMsg.new(payload: { tag: 'once' }))
        sleep 0.1 # enough for both local + wire paths to settle
        channel.stop
        consumer.wait
      end

      expect(received.size).to eq(1)
    end

    it 'preserves message id and metadata across the round-trip' do
      received = nil
      Sync do |task|
        pubsub.start(task)
        channel = pubsub.subscribe('donations.111')
        consumer = task.async { channel.start { |m, _| received ||= m } }

        original = UnixPubSubMsg.new(payload: { tag: 'roundtrip' }, metadata: { src: 'test' })
        pubsub.publish('donations.111', original)
        sleep 0.05
        channel.stop
        consumer.wait

        # Local delivery is the synchronous path — `received` is the same instance.
        expect(received.id).to eq(original.id)
        expect(received.metadata).to eq(original.metadata)
      end
    end
  end

  describe 'socket path validation' do
    it 'raises when the socket path is too long' do
      long_path = File.join(@root, 'a' * 200, 'pubsub.sock')
      expect do
        described_class.new(socket_path: long_path)
      end.to raise_error(ArgumentError, /too long/)
    end
  end

  describe 'leader election (delegated to injected Elector)' do
    it 'lets exactly one of two pubsubs sharing a lock file become broker' do
      lock_path = File.join(@root, 'pubsub.lock')
      e_a = Sidereal::Elector::FileSystem.new(lock_path: lock_path, retry_interval: 0.05)
      e_b = Sidereal::Elector::FileSystem.new(lock_path: lock_path, retry_interval: 0.05)
      a = build_pubsub(elector: e_a)
      b = build_pubsub(elector: e_b)

      a_is_leader = nil
      b_is_leader = nil

      Sync do |task|
        a.start(task)
        sleep 0.1     # let A acquire the flock and on_promote run
        b.start(task)
        sleep 0.1

        a_is_leader = a.leader?
        b_is_leader = b.leader?

        task.stop
      end

      expect([a_is_leader, b_is_leader]).to contain_exactly(true, false)
    end
  end
end
