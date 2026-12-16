# frozen_string_literal: true

require 'tmpdir'
require 'sidereal/integrations/sourced'
require 'sidereal/integrations/sourced/cli'

RSpec.describe Sidereal::Integrations::Sourced::CLI::TopologyTree do
  SourcedCLISpecNode = Struct.new(:type, :id, :name, :group_id, :produces, :consumes, :schema, :transition, :states,
                                  keyword_init: true)

  def command(id, name, produces: [], schema: nil)
    SourcedCLISpecNode.new(type: 'command', id:, name:, produces:, schema:)
  end

  def event(id, name, schema: nil, transition: false)
    SourcedCLISpecNode.new(type: 'event', id:, name:, produces: [], schema:, transition:)
  end

  def automation(id, name, consumes:, produces: [], group: 'orders', states: [])
    SourcedCLISpecNode.new(type: 'automation', id:, name:, group_id: group, consumes:, produces:, states:)
  end

  def read_model(id, name, consumes:, produces: [])
    SourcedCLISpecNode.new(type: 'readmodel', id:, name:, group_id: name, consumes:, produces:)
  end

  def tree(*nodes) = described_class.new(nodes).lines

  it 'follows commands to events, automations and the commands they dispatch' do
    lines = tree(
      command('orders.place', 'Place', produces: ['orders.placed']),
      command('orders.ship', 'Ship', produces: ['orders.shipped']),
      automation('orders.placed-aut', 'reaction(Placed)', consumes: ['orders.placed'], produces: ['orders.ship']),
      event('orders.placed', 'Placed'),
      event('orders.shipped', 'Shipped')
    )

    expect(lines).to eq([
      'command orders.place  Place',
      '└─ event orders.placed  Placed',
      '   └─ automation reaction(Placed)  in orders',
      '      └─ command orders.ship  Ship',
      '         └─ event orders.shipped  Shipped'
    ])
  end

  it 'lists read models under the events they consume, with their own automations' do
    lines = tree(
      command('orders.place', 'Place', produces: %w[orders.placed orders.priced]),
      read_model('orders-rm', 'orders_projector', consumes: %w[orders.placed orders.priced], produces: ['orders-aut']),
      automation('orders-aut', 'reaction(orders_projector)', consumes: ['orders-rm'], group: 'orders_projector'),
      event('orders.placed', 'Placed'),
      event('orders.priced', 'Priced')
    )

    expect(lines).to eq([
      'command orders.place  Place',
      '├─ event orders.placed  Placed',
      '│  └─ read model orders_projector',
      '│     └─ automation reaction(orders_projector)  in orders_projector',
      '└─ event orders.priced  Priced',
      '   └─ read model orders_projector (see above)'
    ])
  end

  it 'expands a cycle once' do
    lines = tree(
      command('ping', 'Ping', produces: ['pinged']),
      automation('pinged-aut', 'reaction(Pinged)', consumes: ['pinged'], produces: ['ping']),
      event('pinged', 'Pinged')
    )

    expect(lines).to eq([
      'command ping  Ping',
      '└─ event pinged  Pinged',
      '   └─ automation reaction(Pinged)  in orders',
      '      └─ command ping  Ping (see above)'
    ])
  end

  it 'starts from events no command produces' do
    lines = tree(
      read_model('stock-rm', 'stock_projector', consumes: ['stock.received']),
      event('stock.received', 'Received')
    )

    expect(lines).to eq([
      'event stock.received  Received',
      '└─ read model stock_projector'
    ])
  end

  it 'adds a schema line under commands and events with schemas: true, the first time they appear' do
    schema = { 'type' => 'object' }
    nodes = [
      command('orders.place', 'Place', produces: ['orders.placed'], schema:),
      command('orders.redo', 'Redo', produces: ['orders.placed'], schema: {}),
      event('orders.placed', 'Placed', schema:)
    ]

    expect(described_class.new(nodes, schemas: true).lines).to eq([
      'command orders.place  Place',
      '│  schema {"type":"object"}',
      '└─ event orders.placed  Placed',
      '      schema {"type":"object"}',
      'command orders.redo  Redo',
      '└─ event orders.placed  Placed (see above)'
    ])
    expect(described_class.new(nodes).lines).not_to include(a_string_including('schema'))
  end

  it "labels a machine's state events as states, and names the states its automations run in" do
    lines = tree(
      command('order.pay', 'Pay', produces: ['order.runtime.paid', 'order.charged']),
      event('order.runtime.paid', 'Order::Paid', transition: true),
      event('order.charged', 'Order::Charged'),
      automation('paid-aut', 'actions(paid)', consumes: ['order.runtime.paid'], produces: ['order.ship'],
                                              group: 'Order', states: ['paid']),
      automation('on-aut', 'on(paid | shipped, Refunded)', consumes: ['order.charged'], produces: [],
                                                           group: 'Order', states: %w[paid shipped])
    )

    expect(lines).to eq([
      'command order.pay  Pay',
      '├─ state order.runtime.paid  Order::Paid',
      '│  └─ automation actions(paid)  in Order, state paid',
      '│     └─ command order.ship',
      '└─ event order.charged  Order::Charged',
      '   └─ automation on(paid | shipped, Refunded)  in Order, states paid, shipped'
    ])
  end

  it 'shows messages without a node of their own by type' do
    expect(tree(command('orders.place', 'Place', produces: ['orders.placed']))).to eq([
      'command orders.place  Place',
      '└─ event orders.placed'
    ])
  end
end

RSpec.describe Sidereal::Integrations::Sourced::CLI::Groups::List do
  # The command reads one thing — the store's stats — so it is driven against
  # those rather than a booted app, the way the topology specs drive the tree.
  def list(groups, max_position: 42)
    stats = Sourced::Stats.new(max_position:, groups:)
    allow(Sidereal::CLI).to receive(:boot_app!)
    allow(Sidereal.config).to receive(:[]).with('sourced.store').and_return(instance_double(Sourced::Store, stats:))

    out = StringIO.new
    described_class.new([], name: 'list', output: out).call
    out.string
  end

  # Sourced gives every group a retry count, healthy or not.
  def group(id, status: 'active', partitions: 1, newest: 42, retry_at: nil, error: {})
    { group_id: id, status:, partition_count: partitions, oldest_processed: 1,
      newest_processed: newest, retry_at:, error_context: { retry_count: 0, **error } }
  end

  it 'lists each group with its status, partitions and position' do
    out = list([group('Todos', partitions: 3, newest: 40)])

    expect(out).to include('Group', 'Status', 'Partitions', 'Position')
    expect(out).to match(/^Todos\s+active\s+3\s+40$/)
  end

  it 'counts the groups and says where the store is' do
    expect(list([group('A'), group('B')])).to start_with("2 groups, store at position 42")
    expect(list([group('A')])).to start_with('1 group, ')
  end

  it 'says so when no group has been registered yet' do
    expect(list([])).to include('No consumer groups yet')
  end

  # The table can't carry why a group stopped, so it goes underneath.
  it 'names the error behind a failed group' do
    out = list([group('Broken', status: 'failed',
                      error: { exception_class: 'RuntimeError', exception_message: 'boom' })])

    expect(out).to match(/^Broken\s+failed/)
    expect(out).to include('Broken: RuntimeError: boom')
  end

  # `groups stop --message` keeps the operator's words in the same field an
  # exception uses, so a stopped group would otherwise print a blank line.
  it 'shows why a group was stopped, in the operator\'s own words' do
    out = list([group('Paused', status: 'stopped', error: { message: 'draining for deploy' })])

    expect(out).to include('Paused: draining for deploy')
  end

  it 'says whatever the context holds rather than nothing' do
    out = list([group('Odd', status: 'stopped', error: { note: 'something else' })])

    expect(out).to match(/Odd: .*something else/)
  end

  it 'notes nothing for groups that only have a retry count' do
    out = list([group('A'), group('B')])

    expect(out.lines.last).to match(/^B\s+active/)
  end

  it 'leaves the retry columns out until a group has retried' do
    out = list([group('A')])
    expect(out).not_to include('Retries')
    expect(out).not_to include('Retry at')

    out = list([group('A'), group('B', retry_at: Time.new(2026, 4, 1, 12, 30, 0), error: { retry_count: 2 })])

    expect(out).to include('Retries', 'Retry at')
    expect(out).to match(/^A\s+active\s+1\s+42$/)
    expect(out).to match(/^B\s+active\s+1\s+42\s+2\s+2026-04-01 12:30:00$/)
  end

  it 'colours each status on a colour terminal' do
    stats = Sourced::Stats.new(max_position: 42, groups: %w[active retrying stopped failed].map { |s| group(s, status: s) })
    allow(Sidereal::CLI).to receive(:boot_app!)
    allow(Sidereal.config).to receive(:[]).with('sourced.store').and_return(instance_double(Sourced::Store, stats:))
    out = StringIO.new
    command = described_class.new([], name: 'list', output: out)
    allow(Console::Terminal).to receive(:for).and_return(Console::Terminal::XTerm.new(out))
    command.call

    expect(out.string).to include("\e[32mactive\e[0m", "\e[33mretrying\e[0m", "\e[2mstopped\e[0m",
                                  "\e[31;1mfailed\e[0m")
  end

  it 'shows how often a failed group retried beside its error' do
    out = list([group('Broken', status: 'failed',
                      error: { retry_count: 3, exception_class: 'RuntimeError', exception_message: 'boom' })])

    expect(out).to match(/^Broken\s+failed\s+1\s+42\s+3$/)
    expect(out).to include('Broken: RuntimeError: boom')
    expect(out).not_to include('retry_count')
  end
end

RSpec.describe Sidereal::Integrations::Sourced::CLI::Groups::Stop do
  let(:store) { instance_double(Sourced::Store, stats: Sourced::Stats.new(max_position: 9, groups:)) }
  let(:groups) { [{ group_id: 'Todos', status: 'active', partition_count: 1, oldest_processed: 1,
                    newest_processed: 9, retry_at: nil, error_context: {} }] }

  let(:router) { instance_double(Sourced::Router) }

  def stop(*arguments)
    allow(Sidereal::CLI).to receive(:boot_app!)
    allow(Sidereal.config).to receive(:[]).with('sourced.store').and_return(store)
    allow(Sidereal.config).to receive(:[]).with('sourced.router').and_return(router)

    out = StringIO.new
    described_class.new(arguments, name: 'stop', output: out).call
    out.string
  end

  it 'stops the named group' do
    expect(router).to receive(:stop_consumer_group).with('Todos', nil)

    expect(stop('Todos')).to include('stopped', 'Todos')
  end

  it 'keeps the reason with it' do
    expect(router).to receive(:stop_consumer_group).with('Todos', 'draining')

    stop('Todos', '--message', 'draining')
  end

  # The store knows which groups exist and names them; this only has to keep
  # that out of a backtrace, since Application.call prints a CLI::Error.
  it "turns the store's unknown-group error into a command-line error" do
    allow(router).to receive(:stop_consumer_group)
      .and_raise(Sourced::Router::UnregisteredReactorError.new('Todoz', []))

    expect { stop('Todoz') }
      .to raise_error(Sidereal::CLI::Error, /group_id "Todoz" is not registered with this router/)
  end

  it 'leaves an already-stopped group alone' do
    groups.first[:status] = 'stopped'
    expect(router).not_to receive(:stop_consumer_group)

    expect(stop('Todos')).to include('already stopped')
  end

  it 'needs a group to stop' do
    expect { stop }.to raise_error(Sidereal::CLI::Error, /Name a group/)
  end
end

RSpec.describe Sidereal::Integrations::Sourced::CLI::Groups::Start do
  let(:store) { instance_double(Sourced::Store, stats: Sourced::Stats.new(max_position: 9, groups:)) }
  let(:groups) { [{ group_id: 'Todos', status: 'stopped', partition_count: 1, oldest_processed: 1,
                    newest_processed: 4, retry_at: nil, error_context: { message: 'draining' } }] }

  let(:router) { instance_double(Sourced::Router) }

  def start(*arguments)
    allow(Sidereal::CLI).to receive(:boot_app!)
    allow(Sidereal.config).to receive(:[]).with('sourced.store').and_return(store)
    allow(Sidereal.config).to receive(:[]).with('sourced.router').and_return(router)

    out = StringIO.new
    described_class.new(arguments, name: 'start', output: out).call
    out.string
  end

  it 'starts a stopped group' do
    expect(router).to receive(:start_consumer_group).with('Todos')

    expect(start('Todos')).to include('started', 'Todos')
  end

  # The case that matters: a group that stopped on an error.
  it 'starts a failed group' do
    groups.first[:status] = 'failed'
    expect(router).to receive(:start_consumer_group).with('Todos')

    expect(start('Todos')).to include('started')
  end

  it 'leaves a running group alone' do
    groups.first[:status] = 'active'
    expect(router).not_to receive(:start_consumer_group)

    expect(start('Todos')).to include('already running')
  end

  it "turns the store's unknown-group error into a command-line error" do
    allow(router).to receive(:start_consumer_group)
      .and_raise(Sourced::Router::UnregisteredReactorError.new('Todoz', []))

    expect { start('Todoz') }
      .to raise_error(Sidereal::CLI::Error, /group_id "Todoz" is not registered with this router/)
  end

  it 'needs a group to start' do
    expect { start }.to raise_error(Sidereal::CLI::Error, %r{groups start Todos})
  end
end

RSpec.describe Sidereal::Integrations::Sourced::CLI::Groups::Reset do
  let(:store) { instance_double(Sourced::Store, stats: Sourced::Stats.new(max_position: 9, groups: [])) }
  let(:reactor) { double('reactor', group_id: 'Widgets', exclusive?: false) }
  let(:router) { double('router', reactors: [reactor]) }

  def reset(*arguments, tty: false, answer: "n\n")
    allow(Sidereal::CLI).to receive(:boot_app!)
    allow(Sidereal.config).to receive(:[]).with('sourced.store').and_return(store)
    allow(Sidereal.config).to receive(:[]).with('sourced.router').and_return(router)
    allow($stdin).to receive(:tty?).and_return(tty)
    allow($stdin).to receive(:gets).and_return(answer)

    out = StringIO.new
    described_class.new(arguments, name: 'reset', output: out).call
    out.string
  end

  it 'resets the group when confirmed' do
    expect(router).to receive(:reset_consumer_group).with('Widgets')

    expect(reset('Widgets', '--yes')).to include('reset', 'Widgets')
  end

  # Sourced skips a reset for an exclusive group, but decides that from the
  # groups registered in its own process — which a CLI never does.
  it 'refuses a group that deletes its messages as it acks them' do
    allow(reactor).to receive(:exclusive?).and_return(true)
    expect(router).not_to receive(:reset_consumer_group)

    expect { reset('Widgets', '--yes') }
      .to raise_error(Sidereal::CLI::Error, /exclusively.*nothing to replay/m)
  end

  it 'asks first, and does nothing when the answer is no' do
    expect(router).not_to receive(:reset_consumer_group)

    out = reset('Widgets', tty: true, answer: "n\n")

    expect(out).to include('read the whole store again', 'Reset it? [y/N]', 'Not reset.')
  end

  it 'goes ahead when the answer is yes' do
    expect(router).to receive(:reset_consumer_group).with('Widgets')

    expect(reset('Widgets', tty: true, answer: "y\n")).to include('reset')
  end

  # Never silently destructive in a script or a pipe.
  it 'refuses to guess when there is nobody to ask' do
    expect(router).not_to receive(:reset_consumer_group)

    expect { reset('Widgets') }.to raise_error(Sidereal::CLI::Error, /Pass --yes to confirm/)
  end

  it "turns the store's unknown-group error into a command-line error" do
    allow(router).to receive(:reset_consumer_group)
      .and_raise(Sourced::Store::UnknownConsumerGroupError.new('Nope', ['Widgets']))

    expect { reset('Nope', '--yes') }.to raise_error(Sidereal::CLI::Error, /No consumer group "Nope"/)
  end

  it 'needs a group to reset' do
    expect { reset }.to raise_error(Sidereal::CLI::Error, %r{groups reset Todos})
  end
end

RSpec.describe Sidereal::Integrations::Sourced::CLI::Messages::List do
  Positioned = Struct.new(:position, :id, :type, :created_at, :payload)
  Payload = Struct.new(:to_h)

  let(:store) { instance_double(Sourced::Store) }

  def message(position, type, **payload)
    Positioned.new(position, "id-#{position}", type, Time.new(2026, 4, 1, 9, 0, 0), Payload.new(payload))
  end

  def result(messages, last_position: messages.map(&:position).max.to_i)
    Sourced::ReadAllResult.new(messages:, last_position:, fetcher: nil)
  end

  def list(*arguments, reads: [])
    allow(Sidereal::CLI).to receive(:boot_app!)
    allow(Sidereal.config).to receive(:[]).with('sourced.store').and_return(store)
    out = StringIO.new
    command = described_class.new(arguments, name: 'list', output: out)
    reads.each { |expectation| expectation.call(command) }
    command.call
    out.string
  end

  it 'asks for the newest and prints them oldest first' do
    # read_all reads forward, so the newest page needs :desc — then reversing
    # it puts the log back in the order it happened.
    expect(store).to receive(:read_all).with(limit: 100, order: :desc)
                                       .and_return(result([message(2, 'b'), message(1, 'a')]))

    out = list

    # position, id, date, time, type, payload
    expect(out.lines.map { |line| line.split[4] }).to eq(%w[a b])
  end

  it 'shows position, id, time, type and payload on one line' do
    allow(store).to receive(:read_all).and_return(result([message(7, 'todos.add', title: 'Milk')]))

    expect(list).to eq("     7  id-7  2026-04-01 09:00:00  todos.add                 {\"title\":\"Milk\"}\n")
  end

  it 'takes a limit' do
    expect(store).to receive(:read_all).with(limit: 5, order: :desc).and_return(result([]))

    list('--limit', '5')
  end

  # A tail that only ever printed one page per second would fall further
  # behind the faster messages arrived.
  it 'goes straight back for the next page when the limit truncated one, and waits when it did not' do
    allow(store).to receive(:read_all).with(limit: 2, order: :desc).and_return(result([]))
    pages = [result([message(1, 'a'), message(2, 'b')]), result([message(3, 'c')])]
    allow(store).to receive(:read_all).with(hash_including(:from_position)) do
      raise Interrupt if pages.empty?

      pages.shift
    end
    allow(Sidereal::CLI).to receive(:boot_app!)
    allow(Sidereal.config).to receive(:[]).with('sourced.store').and_return(store)

    out = StringIO.new
    command = described_class.new(['--tail', '--limit', '2'], name: 'list', output: out)
    allow(command).to receive(:sleep)
    command.call

    # Full page, then a short one: one wait, after the short page.
    expect(command).to have_received(:sleep).once
    expect(out.string.lines.size).to eq(3)
  end

  # Every batch would be both empty and full, so the loop would spin.
  it 'refuses a limit it cannot page with' do
    expect { list('--limit', '0') }.to raise_error(Sidereal::CLI::Error, /at least 1/)
  end

  it 'prints nothing for an empty store' do
    allow(store).to receive(:read_all).and_return(result([]))

    expect(list).to eq('')
  end
end

CLIListCourseCreated = Sourced::Event.define('cli_list.course_created') do
  reference :course_id, String
end
CLIListUserJoined = Sourced::Event.define('cli_list.user_joined') do
  reference :course_id, String
  reference :user_id, String
end
CLIListUserRegistered = Sourced::Event.define('cli_list_users.user_registered') do
  reference :user_id, String
end

# Against a real store: what --types and --partition select is the Selector's
# business, so the examples check what comes back rather than what was asked.
RSpec.describe Sidereal::Integrations::Sourced::CLI::Messages::List, 'filtering' do
  let(:db) { Sequel.sqlite }
  let(:store) { Sourced::Store.new(db) }

  before do
    store.install!
    store.message_codec.compile!
    store.append([
      CLIListCourseCreated.new(payload: { course_id: 'c1' }),
      CLIListUserRegistered.new(payload: { user_id: 'u1' }),
      CLIListUserJoined.new(payload: { course_id: 'c1', user_id: 'u1' }),
      CLIListCourseCreated.new(payload: { course_id: 'c2' }),
      CLIListUserJoined.new(payload: { course_id: 'c2', user_id: 'u1' })
    ])
    allow(Sidereal::CLI).to receive(:boot_app!)
    allow(Sidereal.config).to receive(:[]).with('sourced.store').and_return(store)
  end

  after { db.disconnect }

  def run(*arguments)
    out = StringIO.new
    command = described_class.new(arguments, name: 'list', output: out)
    yield command if block_given?
    command.call
    out.string
  end

  # position, id, date, time, type, payload
  def listed(output) = output.lines.map { |line| line.split.values_at(0, 4).join(' ') }

  it 'lists only the types given' do
    expect(listed(run('--types', 'cli_list.course_created'))).to eq([
      '1 cli_list.course_created', '4 cli_list.course_created'
    ])
  end

  it 'takes several types, and prefix.* for a namespace' do
    expect(listed(run('--types', 'cli_list.*, cli_list_users.user_registered'))).to eq([
      '1 cli_list.course_created', '2 cli_list_users.user_registered', '3 cli_list.user_joined',
      '4 cli_list.course_created', '5 cli_list.user_joined'
    ])
    expect(listed(run('--types', 'cli_list_users.*'))).to eq(['2 cli_list_users.user_registered'])
  end

  it 'lists the messages of any type that carry the partition values' do
    expect(listed(run('--partition', 'course_id=c1'))).to eq([
      '1 cli_list.course_created', '3 cli_list.user_joined'
    ])
  end

  # A message carrying only some of the keys is selected when those match.
  it 'matches every key a message carries' do
    expect(listed(run('--partition', 'course_id=c2,user_id=u1'))).to eq([
      '2 cli_list_users.user_registered', '4 cli_list.course_created', '5 cli_list.user_joined'
    ])
  end

  it 'combines types and partition' do
    expect(listed(run('--types', 'cli_list.user_joined', '--partition', 'course_id=c2'))).to eq([
      '5 cli_list.user_joined'
    ])
  end

  it 'keeps the newest when the limit cuts the selection' do
    expect(listed(run('--types', 'cli_list.course_created', '--limit', '1'))).to eq(['4 cli_list.course_created'])
  end

  it 'tails only what the filter selects' do
    output = run('--types', 'cli_list.user_joined', '--tail') do |command|
      allow(command).to receive(:warn)
      calls = 0
      allow(command).to receive(:sleep) do
        calls += 1
        raise Interrupt if calls > 1

        store.append([
          CLIListCourseCreated.new(payload: { course_id: 'c3' }),
          CLIListUserJoined.new(payload: { course_id: 'c3', user_id: 'u2' })
        ])
      end
    end

    expect(listed(output)).to eq(['3 cli_list.user_joined', '5 cli_list.user_joined', '7 cli_list.user_joined'])
  end

  it 'says which type matches nothing' do
    expect { run('--types', 'cli_list.course_created,nope.*') }
      .to raise_error(Sidereal::CLI::Error, /No message type matches "nope\.\*"/)
  end

  it 'refuses a partition that is not key=value pairs' do
    expect { run('--partition', 'course_id') }.to raise_error(Sidereal::CLI::Error, /key=value/)
    expect { run('--partition', ',') }.to raise_error(Sidereal::CLI::Error, /at least one/)
    expect { run('--types', ' , ') }.to raise_error(Sidereal::CLI::Error, /at least one/)
  end
end

RSpec.describe Sidereal::Integrations::Sourced::CLI::Messages::Correlation do
  Correlated = Struct.new(:position, :id, :causation_id, :correlation_id, :type, :created_at, :payload)

  let(:store) { instance_double(Sourced::Store) }

  # Sourced records the first command as its own cause, which `cause:` omitted
  # reproduces.
  def msg(position, id, type, cause: nil)
    Correlated.new(position, id, cause || id, 'c1', type, Time.new(2026, 4, 1, 9, 0, 0), Payload.new({}))
  end

  def correlation(id = 'a', batch: [])
    allow(Sidereal::CLI).to receive(:boot_app!)
    allow(Sidereal.config).to receive(:[]).with('sourced.store').and_return(store)
    allow(store).to receive(:read_correlation_batch).and_return(batch)

    out = StringIO.new
    described_class.new([id].compact, name: 'correlation', output: out).call
    out.string
  end

  # The header, then a line per message.
  def drawing(output) = output.lines.map(&:rstrip).reject(&:empty?).drop(1)

  it 'nests each message under the one that caused it' do
    lines = drawing(correlation(batch: [
                                  msg(1, 'a', 'add'),
                                  msg(2, 'b', 'added', cause: 'a'),
                                  msg(3, 'c', 'notified', cause: 'b')
                                ]))

    expect(lines[0]).to start_with('add')
    expect(lines[1]).to start_with('└── added')
    expect(lines[2]).to start_with('    └── notified')
  end

  it 'branches when one message caused several' do
    lines = drawing(correlation(batch: [
                                  msg(1, 'a', 'add'),
                                  msg(2, 'b', 'notify', cause: 'a'),
                                  msg(3, 'c', 'audit', cause: 'a')
                                ]))

    expect(lines[1]).to start_with('├── notify')
    expect(lines[2]).to start_with('└── audit')
  end

  it 'names the correlation and counts the messages' do
    expect(correlation(batch: [msg(1, 'a', 'add')]).lines.first).to include('Correlation c1', '1 message')
  end

  # The first command is its own cause, so a naive "has a cause" test would
  # leave the whole tree rootless.
  it 'roots a message that causes itself' do
    output = correlation(batch: [msg(1, 'a', 'add')])

    expect(output).not_to include('Unreachable')
    expect(drawing(output)[0]).to start_with('add')
  end

  # The everyday case: a commander deletes each command as it acks it, so the
  # events it produced outlive their cause.
  it 'roots a message whose cause is no longer in the store' do
    output = correlation('b', batch: [msg(2, 'b', 'added', cause: 'deleted')])

    expect(output).not_to include('Unreachable')
    expect(drawing(output)[0]).to start_with('added')
  end

  it 'still prints messages a causation loop makes unreachable' do
    output = correlation(batch: [msg(1, 'a', 'x', cause: 'b'), msg(2, 'b', 'y', cause: 'a')])

    expect(output).to include('Unreachable')
    expect(output).to include('x'), include('y')
  end

  # Real Sourced types, because what colours a line is what the message is.
  SpecSignIn = Sourced::Command.define('spec.correlation.sign_in') do
    attribute :name, String
  end
  SpecSigned = Sourced::Event.define('spec.correlation.signed') do
    attribute :name, String
  end
  SpecPlain = Sidereal::Message.define('spec.correlation.plain') do
    attribute :name, String
  end

  # Console only emits colour to a tty, so the styling can only be read off
  # output that claims to be one.
  def on_tty(id, batch:)
    allow(Sidereal::CLI).to receive(:boot_app!)
    allow(Sidereal.config).to receive(:[]).with('sourced.store').and_return(store)
    allow(store).to receive(:read_correlation_batch).and_return(batch)

    out = StringIO.new
    allow(out).to receive(:tty?).and_return(true)
    described_class.new([id], name: 'correlation', output: out).call
    out.string
  end

  def positioned(message, position) = Sourced::PositionedMessage.new(message, position)

  it 'colours commands and events as `sourced topology` does' do
    command = SpecSignIn.parse(payload: { name: 'Ada' })
    event = command.correlate(SpecSigned.parse(payload: { name: 'Ada' }))

    output = on_tty(command.id, batch: [positioned(command, 1), positioned(event, 2)])

    expect(output).to include("\e[36m#{command.type}")
    expect(output).to include("\e[33m#{event.type}")
  end

  # A Sidereal::Message is neither, so colouring it either way would be a lie.
  it 'leaves a message of no known kind uncoloured' do
    plain = SpecPlain.parse(payload: { name: 'Ada' })

    output = on_tty(plain.id, batch: [positioned(plain, 1)])

    expect(output).to include(plain.type)
    expect(output).not_to include("\e[36m", "\e[33m")
  end

  it 'says so when the store has no such message' do
    expect { correlation('nope', batch: []) }
      .to raise_error(Sidereal::CLI::Error, /No message nope in the store/)
  end

  it 'needs a message to trace' do
    expect { correlation(nil) }.to raise_error(Sidereal::CLI::Error, %r{messages correlation <id>})
  end
end

RSpec.describe Sidereal::Integrations::Sourced, '.setup' do
  # Sourced.config is process-global and gets mounted into Sidereal.config,
  # which the suite replaces before each example: a fresh one can be mounted.
  before do
    Sourced.reset!
    Sourced::Store::MessageCodec.reset!
    # Both registries outlive an example, and a previous one may have filled them.
    Sidereal::CLI::Sourced::COMMANDS.delete('groups')
    Sidereal::CLI::Sourced::COMMANDS.delete('migration')
    Sidereal::CLI::Sourced::COMMANDS.delete('topology')
    Sidereal.skills.delete('sidereal-sourced')
  end

  after { Sourced.reset! }

  it 'registers the commands that need Sourced loaded, beside the built-in install' do
    Sidereal.config.use described_class

    expect(Sidereal::CLI::Sourced::COMMANDS)
      .to include('groups' => Sidereal::Integrations::Sourced::CLI::Groups,
                  'migration' => Sidereal::Integrations::Sourced::CLI::Migration,
                  'topology' => Sidereal::Integrations::Sourced::CLI::Topology,
                  'install' => Sidereal::CLI::Sourced::Install)
  end

  it 'registers the sidereal-sourced skill' do
    Sidereal.config.use described_class

    skill = File.read(File.join(Sidereal.skills['sidereal-sourced'], 'SKILL.md'))
    expect(skill).to include('name: sidereal-sourced', 'bin/sid sourced topology')
  end

  it 'registers neither until the app configures the integration' do
    expect(Sidereal::CLI::Sourced::COMMANDS).not_to have_key('groups')
    expect(Sidereal::CLI::Sourced::COMMANDS).not_to have_key('migration')
    expect(Sidereal::CLI::Sourced::COMMANDS).not_to have_key('topology')
    expect(Sidereal.skills['sidereal-sourced']).to be_nil
  end
end

RSpec.describe Sidereal::CLI, '.load_app' do
  around do |example|
    pwd = Dir.pwd
    Dir.mktmpdir('sid-load-app') do |dir|
      @dir = dir
      example.run
    end
  ensure
    Dir.chdir(pwd)
  end

  after { %w[console commands skills].each { |name| Sidereal::CLI.registry.delete(name) } }

  # A unique directory per example, so `require` doesn't skip the second boot.rb.
  def boot!(body)
    File.write(File.join(@dir, 'boot.rb'), body)
    Sidereal::CLI.load_app(@dir)
  end

  it "registers the commands that need an app, and loads the app's boot.rb" do
    boot!("SidLoadAppMarker = :loaded\n")

    expect(Sidereal::CLI.registry).to include(
      'console' => Sidereal::CLI::AppConsole,
      'commands' => Sidereal::CLI::Commands,
      'skills' => Sidereal::CLI::SkillsCommand
    )
    expect(SidLoadAppMarker).to eq(:loaded)
    expect(Sidereal::CLI.app_root).to eq(File.expand_path(@dir))
  end

  it 'builds nothing, so nothing is connected to yet' do
    boot!("Sidereal.config.declare('spec.thing', Object)\nSidereal.config.config!('spec.thing') { raise 'built!' }\n")

    expect(Sidereal.config.boot_status).to eq(:open)
  end

  describe 'an app that fails to load' do
    it 'warns and keeps the commands that do not need the app' do
      expect { boot!("raise 'boom'\n") }.to output(/failed to load.*boom/m).to_stderr

      expect(Sidereal::CLI.registry).to include('console', 'commands', 'skills')
    end

    it 're-raises from boot_app!, so a command that needs the app still fails loudly' do
      expect { boot!("raise 'boom'\n") }.to output.to_stderr

      expect { Sidereal::CLI.boot_app! }.to raise_error(RuntimeError, 'boom')
    end
  end
end
