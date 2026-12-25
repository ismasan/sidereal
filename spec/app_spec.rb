# frozen_string_literal: true

require 'spec_helper'
require 'rack/test'
require 'async'

HandleTestCmd = Sidereal::Message.define('app_test.do_thing') do
  attribute :title, Sidereal::Types::String.present
end

HandleTestOtherCmd = Sidereal::Message.define('app_test.do_other') do
  attribute :name, Sidereal::Types::String.present
end

# Declared in the types the app actually wants, not the Strings a form carries.
HandleTestTypedCmd = Sidereal::Message.define('app_test.typed') do
  attribute :title, Sidereal::Types::String.present
  attribute :seats, Sidereal::Types::Integer
  attribute :starts_on, Sidereal::Types::Date
  attribute :published, Sidereal::Types::Boolean
end

RSpec.describe 'Sidereal::App.commander' do
  it 'does not auto-register handlers for system notifications' do
    # System notifications (NotifyRetry/NotifyFailure) are delivered to
    # pages via pubsub by Sidereal.exceptions' default publisher — they
    # are no longer routed through the commander/store. So a fresh app's
    # commander knows nothing about them unless the app opts in below.
    app = Class.new(Sidereal::App)

    registry = app.commander.command_registry
    expect(registry).not_to have_key(Sidereal::System::NotifyRetry.type)
    expect(registry).not_to have_key(Sidereal::System::NotifyFailure.type)
  end

  it 'allows an app to handle a system notification via the command DSL' do
    captured = []
    app = Class.new(Sidereal::App) do
      command(Sidereal::System::NotifyFailure) { |cmd| captured << cmd }
    end

    cmd = Sidereal::System::NotifyFailure.new(
      payload: {
        command_type: 'x',
        command_id: SecureRandom.uuid,
        retry_count: 1,
        error_class: 'RuntimeError',
        error_message: 'oops',
        backtrace: []
      }
    )
    app.commander.handle(cmd, broadcaster: Sidereal::Broadcaster.new(pubsub: Sidereal::PubSub::Memory.new, channels: Sidereal.channels))

    expect(captured).to eq([cmd])
  end
end

RSpec.describe 'Sidereal::App.commands' do
  # Reusable command messages for the additional-commander tests.
  CommandsCmdA = Sidereal::Message.define('app_commands.cmd_a')
  CommandsCmdB = Sidereal::Message.define('app_commands.cmd_b')
  CommandsExtra = Sidereal::Message.define('app_commands.extra')

  # A standalone commander class (defined outside any App), simulating a
  # custom commander implementation a user would register.
  class StandaloneCommander < Sidereal::Commander
    command CommandsCmdA do |cmd|
    end
  end

  it 'registers an existing commander class in the global registry' do
    Class.new(Sidereal::App) { commands StandaloneCommander }

    expect(Sidereal.registry[CommandsCmdA]).to eq(StandaloneCommander)
  end

  it 'builds and registers an anonymous commander from a block' do
    app = Class.new(Sidereal::App) do
      commands do
        command CommandsCmdB do |cmd|
        end
      end
    end

    commander = Sidereal.registry[CommandsCmdB]
    expect(commander).not_to be_nil
    expect(commander).to be < Sidereal::Commander
    # The default inline commander is untouched by `commands`.
    expect(commander).not_to eq(app.commander)
  end

  it 'registers a subclass that extends a passed commander, without mutating it' do
    Class.new(Sidereal::App) do
      commands StandaloneCommander do
        command CommandsExtra do |cmd|
        end
      end
    end

    registered = Sidereal.registry[CommandsExtra]
    expect(registered).to be < StandaloneCommander
    # Inherited command still routes to the same subclass.
    expect(Sidereal.registry[CommandsCmdA]).to eq(registered)
    # The passed class is never mutated.
    expect(StandaloneCommander.handled_commands).not_to include(CommandsExtra)
  end

  it 'leaves the default inline commander as the target of .command' do
    app = Class.new(Sidereal::App) do
      commands StandaloneCommander
      command CommandsCmdB do |cmd|
      end
    end

    expect(Sidereal.registry[CommandsCmdB]).to eq(app.commander)
    expect(Sidereal.registry[CommandsCmdA]).to eq(StandaloneCommander)
  end

  it 'raises DuplicateHandler when two commanders claim the same command' do
    expect {
      Class.new(Sidereal::App) do
        command CommandsCmdA do |cmd|
        end
        commands StandaloneCommander
      end
    }.to raise_error(Sidereal::Registry::DuplicateHandler)
  end

  it 'raises ArgumentError when given neither a class nor a block' do
    expect {
      Class.new(Sidereal::App) { commands }
    }.to raise_error(ArgumentError)
  end
end

RSpec.describe 'Sidereal::App.install' do
  it 'hands the app to the installer, with any extra arguments' do
    calls = []
    installer = Object.new
    installer.define_singleton_method(:sidereal_install) { |app, **opts| calls << [app, opts] }

    app = Class.new(Sidereal::App) { install installer, reset: true }

    expect(calls).to eq([[app, { reset: true }]])
  end

  it 'lets the installer use the app macros' do
    install_cmd = Sidereal::Message.define('app_install.cmd')
    installer = Object.new
    installer.define_singleton_method(:sidereal_install) do |app|
      app.handle(install_cmd)
      app.commands { command(install_cmd) { |cmd| } }
    end

    app = Class.new(Sidereal::App) { install installer }

    expect(app.handled_commands.values).to include(install_cmd)
    expect(Sidereal.registry[install_cmd]).to be < Sidereal::Commander
  end

  it 'raises for an object without sidereal_install' do
    expect { Class.new(Sidereal::App) { install Object.new } }
      .to raise_error(ArgumentError, /sidereal_install/)
  end
end

RSpec.describe 'Sidereal::App.command_helpers' do
  CommandHelperCmd = Sidereal::Message.define('app_helpers.run')

  it 'adds helper methods to the default inline commander' do
    captured = []
    app = Class.new(Sidereal::App) do
      command CommandHelperCmd do |cmd|
        captured << greeting
      end
      command_helpers do
        private def greeting = 'hello from helper'
      end
    end

    app.commander.handle(CommandHelperCmd.new, broadcaster: Sidereal::Broadcaster.new(pubsub: Sidereal::PubSub::Memory.new, channels: Sidereal.channels))
    expect(captured).to eq(['hello from helper'])
  end
end

RSpec.describe 'Sidereal::App.page' do
  # Pages sign their stream URLs with the sidereal.signer component.
  before { Sidereal.config.build! }

  include Rack::Test::Methods

  let(:loaded) { [] }

  # Records each subscription. {Sidereal::Page.stream}, which runs the
  # subscribed channel, is specified in page_spec.
  let(:subscribed) { [] }
  let(:fake_pubsub) do
    subscribed = self.subscribed
    channel = Struct.new(:patterns) do
      def start(*) = self
      def stop = self
    end
    Class.new do
      define_method(:subscribe) do |*patterns|
        subscribed << patterns
        channel.new(patterns)
      end
    end.new
  end

  let(:session_options) { {} }

  let(:page_app) do
    loaded = self.loaded
    session_options = self.session_options

    Class.new(Sidereal::App) do
      session(secret: 'a' * 64, **session_options)

      # Writing to the session gives it an id, which stream tokens are bound to.
      get '/login' do
        session[:user] = 'ada'
        'ok'
      end

      page '/accounts/:id/expenses' do
        query_schema(id: Sidereal::Types::Integer, from?: Sidereal::Types::Date)

        define_singleton_method(:load) do |params, ctx|
          loaded << params
          page = new(account_id: params[:id], user: ctx.session[:user])
          params[:id] == 404 ? not_found(page) : page
        end

        def initialize(account_id: nil, user: nil)
          @account_id = account_id
          @user = user
        end

        def channel_names = ["accounts.#{channel_segment(@account_id)}", ("users.#{channel_segment(@user)}" if @user)].compact

        def view_template = p { 'expenses' }
      end
    end
  end

  def app
    page_app
  end

  it 'passes path and query params to load, typed by the query schema' do
    get '/accounts/12/expenses?from=2026-11-01&other=x'

    expect(last_response.status).to eq(200)
    expect(loaded).to eq([{ id: 12, from: Date.new(2026, 11, 1) }])
  end

  def updates_url = CGI.unescapeHTML(last_response.body)[%r{"_stream_url":"([^"]*)"}, 1]

  describe 'updates stream' do
    def session_channel = a_string_matching(/\Asidereal\.sessions\.\h{32}\z/)
    def stream_channel = a_string_matching(/\Asidereal\.sessions\.\h{32}\.\h{32}\z/)

    before do
      allow(Sidereal).to receive(:pubsub).and_return(fake_pubsub)
    end

    # Specs read an accepted stream's status and headers, never its body:
    # Datastar's heartbeat keeps it open until the client goes.
    it 'subscribes to the channels the rendered page named, in the session it rendered in' do
      get '/login'
      get '/accounts/12/expenses?from=2026-11-01&other=x'
      url = updates_url

      post url

      expect(url).to start_with('/_updates/')
      expect(last_response.status).to eq(200)
      expect(last_response.headers['content-type']).to include('text/event-stream')
      expect(subscribed).to match([['accounts.12', 'users.ada', session_channel, stream_channel]])
    end

    context 'with a session cookie coded as JSON' do
      let(:session_options) { { coder: Rack::Session::Cookie::Base64::JSON.new } }

      it 'subscribes in the session the page rendered in, which comes back with its id as a String' do
        get '/login'
        get '/accounts/12/expenses'
        url = updates_url

        post url

        expect(subscribed).to match([['accounts.12', 'users.ada', session_channel, stream_channel]])
      end
    end

    it 'gives a page rendered without a session one, whose channel its stream subscribes to' do
      get '/accounts/12/expenses'
      url = updates_url

      post url

      expect(subscribed).to match([['accounts.12', session_channel, stream_channel]])
    end

    it 'reloads the page without subscribing when the session has changed since it rendered' do
      get '/login'
      get '/accounts/12/expenses'
      url = updates_url
      clear_cookies
      get '/login'

      post url

      expect(last_response.headers['content-type']).to include('text/event-stream')
      expect(last_response.body).to include('location.reload()')
      expect(subscribed).to be_empty
    end

    it "subscribes without the session's channel when the browser sends no session cookie, as when it refuses cookies" do
      get '/login'
      get '/accounts/12/expenses'
      url = updates_url
      clear_cookies

      post url

      expect(last_response.headers['content-type']).to include('text/event-stream')
      expect(subscribed).to match([['accounts.12', 'users.ada', a_string_matching(/\Asidereal\.streams\.\h{32}\z/)]])
    end

    it 'takes a GET too' do
      get '/accounts/12/expenses'
      get updates_url

      expect(last_response.status).to eq(200)
      expect(subscribed.size).to eq(1)
    end

    it 'reloads the page without subscribing for a token it did not sign' do
      get '/_updates/orders.42'

      expect(last_response.body).to include('location.reload()')
      expect(subscribed).to be_empty
    end
  end

  it "answers 404 with the page, for a page load marked not_found, and still streams its updates" do
    allow(Sidereal).to receive(:pubsub).and_return(fake_pubsub)

    get '/accounts/404/expenses'

    expect(last_response.status).to eq(404)
    expect(last_response.body).to include('expenses')

    post updates_url

    expect(last_response.status).to eq(200)
    expect(subscribed.first).to include('accounts.404')
  end

  it 'responds 400 without loading the page when a path segment fails the schema' do
    get '/accounts/nope/expenses'

    expect(last_response.status).to eq(400)
    expect(loaded).to be_empty
  end

  it 'responds 400 without loading the page when a query param fails the schema' do
    get '/accounts/12/expenses?from=bad'

    expect(last_response.status).to eq(400)
    expect(loaded).to be_empty
  end
end

RSpec.describe 'Sidereal::App.page, with a query' do
  include Rack::Test::Methods

  let(:pubsub) { Sidereal::PubSub::Memory.new }
  let(:page_class) do
    Class.new(Sidereal::Page) do
      path '/shops/:id/search'
      query_schema { filter? :q, String }
      define_singleton_method(:load) { |params, _ctx| new(params) }
      define_method(:initialize) { |params| @params = params }
      def view_template = p { "results for #{@params.inspect}" }
    end
  end
  let(:page_app) do
    page_class = self.page_class
    Class.new(Sidereal::App) do
      session(secret: 'a' * 64)
      page page_class
    end
  end

  def app = Rack::URLMap.new('/admin' => page_app)

  # A client that hangs up at its first heartbeat after receiving +last+.
  def client(last)
    Class.new do
      attr_reader :received

      define_method(:initialize) { @received = +'' }
      define_method(:<<) do |data|
        raise Errno::EPIPE if @received.include?(last)

        @received << data
        self
      end
      def close(*) = nil
    end.new
  end

  before do
    Sidereal.config.build!
    allow(Sidereal).to receive(:pubsub).and_return(pubsub)
  end

  it "streams the page with the browser's filters, then with those of a query to its private channel" do
    get '/admin/shops/7/search?q=old'
    url = CGI.unescapeHTML(last_response.body)[/"_stream_url":"([^"]*)"/, 1]
    stream = Sidereal::Page.resolve_stream(url.split('/').last, page_app.new(last_request))
    query = page_class.query_class.new(payload: { id: '7', q: 'tea' }, metadata: { Sidereal::Query::STREAM_KEY => stream.id })
    cookie = last_response.headers['set-cookie'].split(';').first
    signals = { page_query: 'q=kept' }
    _, _, body = app.call(Rack::MockRequest.env_for(url, params: { datastar: JSON.generate(signals) }, 'HTTP_COOKIE' => cookie))
    socket = client('replaceState')

    Sync do |task|
      reader = task.async { body.call(socket) }
      task.sleep(0.01)
      pubsub.publish(stream.channels.last, query)
      reader.wait
    end

    events = socket.received
    expect(events).to match(/results for .*kept.*results for .*tea.*page_query":"q=tea".*replaceState/m)
    expect(events).to include('("/admin/shops/7/search?q=tea")')
    expect(events).not_to include('old')
  end

  it 'streams the page with the filters a form posts while the stream is open' do
    get '/admin/shops/7/search?q=old'
    url = CGI.unescapeHTML(last_response.body)[/"_stream_url":"([^"]*)"/, 1]
    cookie = last_response.headers['set-cookie'].split(';').first
    _, _, body = app.call(Rack::MockRequest.env_for(url, 'HTTP_COOKIE' => cookie))
    socket = client('replaceState')

    Sync do |task|
      reader = task.async { body.call(socket) }
      task.sleep(0.01)
      post "#{url}/query", { q: 'tea' }, 'HTTP_SIDEREAL_QUERY_FORM' => 'search-cmd', 'HTTP_SIDEREAL_QUERY_SEQUENCE' => '1'
      expect(last_response.status).to eq(204)
      reader.wait
    end

    expect(socket.received).to match(/results for .*old.*results for .*tea.*page_query":"q=tea".*\("search-cmd", {"q":""}, 1\).*replaceState/m)
  end

  describe 'sent by a form' do
    let(:published) { [] }
    let(:pubsub) do
      published = self.published
      Class.new do
        define_method(:publish) { |channel, message| published << [channel, message] }
      end.new
    end
    let(:page_class) do
      Class.new(Sidereal::Page) do
        path '/shops/:id/search'
        query_schema do
          attribute? :account, Sidereal::Types::Integer
          filter? :q, String
          filter? :from, Sidereal::Types::Date.nullable
        end
        define_singleton_method(:load) { |params, _ctx| new(params) }
        define_method(:initialize) { |params| @params = params }
        def view_template
          p { "results for #{@params.inspect}" }
          query { |f| f.text_field :q }
        end
      end
    end

    def app = page_app

    def updates_url = CGI.unescapeHTML(last_response.body)[/"_stream_url":"([^"]*)"/, 1]

    def stream = Sidereal::Page.resolve_stream(updates_url.split('/').last, page_app.new(last_request))

    def submit(url, fields, form: 'search-cmd', sequence: '3')
      post "#{url}/query", fields, 'HTTP_SIDEREAL_QUERY_FORM' => form, 'HTTP_SIDEREAL_QUERY_SEQUENCE' => sequence
    end

    def shown_errors = JSON.parse(last_response.body[/"search-cmd", (\{.*?\}), 3\)/, 1])

    # Send the block's requests to +other+, as a new browser.
    def in_app(other)
      define_singleton_method(:app) { other }
      with_session(other.object_id) { yield }
    end

    # Load the page, and submit +fields+ to its stream.
    def load_and_submit(fields, **)
      get '/shops/7/search?account=1&q=old'
      @stream = stream
      submit(updates_url, fields, **)
    end

    it "publishes the filters to the page's own stream, with its other params, and answers 204" do
      expect(Sidereal.store).not_to receive(:append)
      load_and_submit({ q: 'tea', from: '2026-01-02', id: '8', account: '2', type: 'x' })

      expect(last_response.status).to eq(204)
      expect(last_response.body).to be_empty
      expect(published.map(&:first)).to eq([@stream.channels.last])
      query = published.first.last
      expect(query.class).to equal(page_class.query_class)
      expect(query.payload.to_h).to eq({ id: '7', account: 1, q: 'tea', from: Date.new(2026, 1, 2) })
      expect(query.metadata).to eq(
        Sidereal::Page::SESSION_DIGEST_KEY => Sidereal::Page.session_digest(page_app.new(last_request)),
        Sidereal::Query::STREAM_KEY => @stream.id,
        Sidereal::Query::SEQUENCE_KEY => 3,
        Sidereal::Query::FORM_KEY => 'search-cmd'
      )
    end

    it "leaves out a form id or sequence number that can't be one" do
      load_and_submit({ q: 'tea' }, form: %q(x"</script>), sequence: '3.5')

      expect(published.first.last.metadata.keys).to contain_exactly(Sidereal::Page::SESSION_DIGEST_KEY, Sidereal::Query::STREAM_KEY)
    end

    it "publishes nothing when a filter is invalid, and shows its error, clearing the others'" do
      load_and_submit({ q: 'tea', from: 'nope' })

      expect(published).to be_empty
      expect(last_response.headers['content-type']).to include('text/event-stream')
      expect(shown_errors).to match('q' => '', 'from' => /\S/)
    end

    it 'refuses filters that are too large, by what the page keeps, or not UTF-8' do
      load_and_submit({ q: '/' * (Sidereal::Query::MAX_BYTES / 2) })
      expect(last_response.status).to eq(413)

      load_and_submit("q=%ff")
      expect(last_response.status).to eq(400)
      expect(published).to be_empty
    end

    it 'reloads the page for a token it did not sign' do
      submit('/_updates/nope', { q: 'tea' })

      expect(last_response.body).to include('location.reload()')
      expect(published).to be_empty
    end

    it "answers 404 for a page without filters, and for an app that doesn't take the page's query" do
      page_app.page('/plain') do
        define_singleton_method(:load) { |_params, _ctx| new }
        def view_template = p { 'plain' }
      end
      get '/plain'
      submit(updates_url, { q: 'tea' })
      expect(last_response.status).to eq(404)

      get '/shops/7/search'
      token = updates_url
      other = Class.new(Sidereal::App) { session(secret: 'a' * 64) }
      in_app(other) do
        submit(token, { q: 'tea' })
        expect(last_response.status).to eq(404)
        expect(last_response.body).to eq('unknown query')
      end
      expect(published).to be_empty
    end

    context 'with a query block' do
      let(:calls) { [] }

      def answer(&) = page_app.query(page_class.query_class, &)

      it 'answers with its patches, and publishes the query as rendered' do
        published = self.published
        calls = self.calls
        answer do |query|
          calls << published.size
          browser.patch_elements load_page(query)
        end
        get '/shops/7/search'
        form = last_response.body[/'Sidereal-Query-Form': '([^']+)'/, 1]
        load_and_submit({ q: 'tea' }, form:)

        expect(last_response.status).to eq(200)
        expect(last_response.body).to include('<input value="tea" data-preserve-attr="value"')
        expect(last_response.body).to include('results for {id: &quot;7&quot;, account: 1, q: &quot;tea&quot;}')
        expect(calls).to eq([0])
        expect(published.size).to eq(1)
        expect(published.first.last.metadata).to include(Sidereal::Query::RENDERED_KEY => true, Sidereal::Query::STREAM_KEY => @stream.id)
      end

      it 'publishes nothing when it rejects, halts or raises' do
        answer { |_query| reject(q: ['is rude', 'is long']) }
        load_and_submit({ q: 'tea' })
        expect(shown_errors).to eq('q' => 'is rude, is long', 'from' => '')

        answer { |_query| halt 403, 'no' }
        load_and_submit({ q: 'tea' })
        expect(last_response.status).to eq(403)

        answer { |_query| raise 'boom' }
        expect { load_and_submit({ q: 'tea' }) }.to raise_error('boom')
        expect(published).to be_empty
      end

      it "doesn't run before_command, and dispatches commands that carry only the session" do
        store = Sidereal::Store::Memory.new
        allow(Sidereal).to receive(:store).and_return(store)
        appended = []
        allow(store).to receive(:append) { |message| appended << message }
        page_app.before_command { |_cmd| raise 'not a command' }
        answer do |_query|
          dispatch HandleTestCmd, title: 'searched'
          status 200
        end
        load_and_submit({ q: 'tea' })

        query = published.first.last
        expect(appended.first.causation_id).to eq(query.id)
        expect(appended.first.metadata).to include(Sidereal::Page::SESSION_DIGEST_KEY)
        expect(appended.first.metadata.keys.grep(/query/)).to be_empty
      end

      it 'wins over the default, declared before or after the page, and in a subclass' do
        handler = proc { |_query| halt 202 }
        page_class = self.page_class
        before = Class.new(Sidereal::App) do
          query(page_class.query_class, &handler)
          page page_class
        end
        after = Class.new(Sidereal::App) do
          page page_class
          query(page_class.query_class, &handler)
        end

        [before, after, Class.new(after)].each do |candidate|
          in_app(candidate) do
            get '/shops/7/search'
            submit(updates_url, { q: 'tea' })
            expect(last_response.status).to eq(202)
          end
        end
      end

      it "takes only pages' Query classes" do
        expect { page_app.query }.to raise_error(ArgumentError, /Query classes/)
        expect { page_app.query(page_class) }.to raise_error(ArgumentError, /Query classes/)
        expect { page_app.query(HandleTestCmd) }.to raise_error(ArgumentError, /Query classes/)
      end
    end
  end
end

RSpec.describe 'Sidereal::App.page, without channels, with live reload on' do
  include Rack::Test::Methods

  let(:subscribed) { [] }

  let(:page_app) do
    Class.new(Sidereal::App) do
      session(secret: 'a' * 64)

      get '/login' do
        session[:user] = 'ada'
        'ok'
      end

      page '/about' do
        define_singleton_method(:load) { |_params, _ctx| new }
        def channel_names = []
        def view_template = p { 'about' }
      end
    end
  end

  def app = page_app

  def updates_url = CGI.unescapeHTML(last_response.body)[%r{"_stream_url":"([^"]*)"}, 1]

  before do
    Sidereal.config.config!('sidereal.assets.live_reload') { true }
    Sidereal.config.build!
    subscribed = self.subscribed
    channel = Struct.new(:patterns) do
      def start(*) = self
      def stop = self
    end
    pubsub = Class.new do
      define_method(:subscribe) do |*patterns|
        subscribed << patterns
        channel.new(patterns)
      end
    end.new
    allow(Sidereal).to receive(:pubsub).and_return(pubsub)
  end

  it 'starts no session for a visitor, and renders the same stream URL in every session' do
    get '/about'
    anonymous_url = updates_url

    expect(last_response.headers).not_to have_key('set-cookie')

    get '/login'
    get '/about'

    expect(updates_url).to eq(anonymous_url)
  end

  it "streams its assets in a session other than the one it rendered in, rather than reloading it" do
    get '/about'
    url = updates_url
    get '/login'

    post url

    # An accepted stream stays open, so its body isn't read: a refused
    # token would reload the page without subscribing.
    expect(last_response.headers['content-type']).to include('text/event-stream')
    expect(subscribed).to eq([[Sidereal::Assets::CHANNEL]])
  end
end

RSpec.describe 'Sidereal::App#component' do
  # Pages sign their stream URLs with the sidereal.signer component.
  before { Sidereal.config.build! }

  include Rack::Test::Methods

  let(:component_app) do
    test_page = Class.new(Sidereal::Page) do
      view_template do
        p { "hello from component, method:#{context.request.request_method}" }
      end
    end

    Class.new(Sidereal::App) do
      get '/with-component' do
        component test_page.new
      end

      get '/with-status' do
        component test_page.new, status: 201
      end
    end
  end

  def app
    component_app
  end

  it 'renders the component wrapped in the app layout, with the app as context' do
    get '/with-component'
    expect(last_response.status).to eq(200)
    expect(last_response.body).to include('<p>hello from component, method:GET</p>')
    expect(last_response.body).to include('<!doctype html>')
  end

  it 'accepts a custom status' do
    get '/with-status'
    expect(last_response.status).to eq(201)
    expect(last_response.body).to include('<p>hello from component, method:GET</p>')
  end

  it 'renders a non-Page component directly, bypassing the layout' do
    bare_component = Class.new do
      def call(context:)
        "bare, method:#{context.request.request_method}"
      end
    end

    app_class = Class.new(Sidereal::App) do
      get '/raw' do
        component bare_component.new
      end
    end

    response = Rack::MockRequest.new(app_class).get('/raw')
    expect(response.status).to eq(200)
    expect(response.body).to eq('bare, method:GET')
  end
end

RSpec.describe 'Sidereal::App.handle' do
  include Rack::Test::Methods

  let(:store) { Sidereal::Store::Memory.new }

  before do
    allow(Sidereal).to receive(:store).and_return(store)
  end

  describe 'with a local handler' do
    let(:handled) { [] }

    let(:test_app) do
      captured = handled
      Class.new(Sidereal::App) do
        session secret: 'a' * 64

        command HandleTestCmd
        command HandleTestOtherCmd

        handle HandleTestOtherCmd

        get '/login' do
          session[:user] = 'ada'
          'ok'
        end

        handle HandleTestCmd do |cmd|
          captured << cmd
          dispatch(HandleTestOtherCmd, name: 'from handle')
          status 200
        end
      end
    end

    def app
      test_app
    end

    it 'routes the command to the handle block instead of the store' do
      post '/commands', command: { type: 'app_test.do_thing', payload: { title: 'hello' } }

      expect(last_response.status).to eq(200)
      expect(handled.size).to eq(1)
      expect(handled.first).to be_a(HandleTestCmd)
      expect(handled.first.payload.title).to eq('hello')
    end

    it "stamps a command with its session's digest, which the commands it dispatches carry on" do
      get '/login'
      post '/commands', command: { type: 'app_test.do_thing', payload: { title: 'hello' } }

      digest = handled.first.metadata[Sidereal::Page::SESSION_DIGEST_KEY]
      expect(digest).to match(/\A\h{32}\z/)
      expect(claim_one(store).metadata[Sidereal::Page::SESSION_DIGEST_KEY]).to eq(digest)
    end

    it 'stamps no session digest on a command from a browser without a session' do
      post '/commands', command: { type: 'app_test.do_thing', payload: { title: 'hello' } }

      expect(handled.first.metadata).not_to have_key(Sidereal::Page::SESSION_DIGEST_KEY)
    end

    it 'can manually append a different command to the store' do
      post '/commands', command: { type: 'app_test.do_thing', payload: { title: 'hello' } }

      expect(last_response.status).to eq(200)
      expect(handled.size).to eq(1)

      claimed = claim_one(store)
      expect(claimed).to be_a(HandleTestOtherCmd)
      expect(claimed.payload.name).to eq('from handle')
      expect(claimed.causation_id).to eq(handled.first.id)
      expect(claimed.correlation_id).to eq(handled.first.correlation_id)
    end

    it 'uses the default handler (dispatch to store + 200) when handle is called without a block' do
      post '/commands', command: { type: 'app_test.do_other', payload: { name: 'bob' } }

      expect(last_response.status).to eq(200)
      expect(handled).to be_empty

      claimed = claim_one(store)
      expect(claimed).to be_a(HandleTestOtherCmd)
      expect(claimed.payload.name).to eq('bob')
    end

  end

  describe '#dispatch outside a handle block' do
    let(:test_app) do
      Class.new(Sidereal::App) do
        session secret: 'a' * 64
        command HandleTestOtherCmd

        post '/enqueue' do
          dispatch(HandleTestOtherCmd, name: 'from-bare-route')
          status 200
        end
      end
    end

    def app
      test_app
    end

    it 'enqueues the command without correlating to any prior message' do
      post '/enqueue'

      expect(last_response.status).to eq(200)
      claimed = claim_one(store)
      expect(claimed).to be_a(HandleTestOtherCmd)
      expect(claimed.payload.name).to eq('from-bare-route')
      # No prior message — causation/correlation default to the message's own id
      expect(claimed.causation_id).to eq(claimed.id)
      expect(claimed.correlation_id).to eq(claimed.id)
    end
  end

  describe '.channel_name macro' do
    it 'registers a catch-all resolver via Sidereal.channels' do
      Class.new(Sidereal::App) do
        session secret: 'a' * 64
        channel_name { |msg| "items.#{msg.payload.title}" }
        command HandleTestCmd
      end

      msg = HandleTestCmd.new(payload: { title: '42' })
      expect(Sidereal.channels.for(msg)).to eq('items.42')
    end

    it 'registers a typed resolver scoped to a message class' do
      Class.new(Sidereal::App) do
        session secret: 'a' * 64
        channel_name HandleTestCmd do |msg|
          "things.#{msg.payload.title}"
        end
        command HandleTestCmd
      end

      msg = HandleTestCmd.new(payload: { title: '99' })
      expect(Sidereal.channels.for(msg)).to eq('things.99')
    end
  end

  describe 'handler streaming SSE updates' do
    let(:test_app) do
      Class.new(Sidereal::App) do
        session secret: 'a' * 64

        command HandleTestCmd

        handle HandleTestCmd do |cmd|
          browser.patch_elements '<div id="result">updated</div>'
        end
      end
    end

    def app
      test_app
    end

    it 'streams DOM patches via browser.patch_elements' do
      post '/commands',
        { command: { type: 'app_test.do_thing', payload: { title: 'hello' } } },
        { 'HTTP_ACCEPT' => 'text/event-stream' }

      expect(last_response.status).to eq(200)
      expect(last_response.headers['content-type']).to include('text/event-stream')
      expect(last_response.body).to include('event: datastar-patch-elements')
      expect(last_response.body).to include('<div id="result">updated</div>')
    end

    it 'emits SSE even for a non-SSE request (browser works unconditionally)' do
      post '/commands', command: { type: 'app_test.do_thing', payload: { title: 'hello' } }

      expect(last_response.status).to eq(200)
      expect(last_response.headers['content-type']).to include('text/event-stream')
      expect(last_response.body).to include('<div id="result">updated</div>')
    end
  end

  describe 'handle with multiple command classes' do
    let(:test_app) do
      Class.new(Sidereal::App) do
        session secret: 'a' * 64

        command HandleTestCmd
        command HandleTestOtherCmd

        handle HandleTestCmd, HandleTestOtherCmd
      end
    end

    def app
      test_app
    end

    it 'registers all listed commands with the default handler' do
      post '/commands', command: { type: 'app_test.do_thing', payload: { title: 'hello' } }
      expect(last_response.status).to eq(200)

      post '/commands', command: { type: 'app_test.do_other', payload: { name: 'bob' } }
      expect(last_response.status).to eq(200)

      claimed = claim_messages(store, 2)
      expect(claimed.map(&:class)).to eq([HandleTestCmd, HandleTestOtherCmd])
    end
  end

  describe 'without any local handlers' do
    let(:test_app) do
      Class.new(Sidereal::App) do
        session secret: 'a' * 64
        command HandleTestCmd
      end
    end

    def app
      test_app
    end

    it 'returns 404 for commands that were only registered with .command (not .handle)' do
      post '/commands', command: { type: 'app_test.do_thing', payload: { title: 'hello' } }

      expect(last_response.status).to eq(404)
    end

    it 'returns 404 for unknown command types' do
      post '/commands', command: { type: 'app_test.unknown', payload: {} }

      expect(last_response.status).to eq(404)
    end
  end

  # A form posts Strings whatever the schema declares; the app's FormsCodec
  # types them. See spec/forms_codec_spec.rb for the codec itself.
  describe 'typing form params' do
    let(:handled) { [] }

    let(:test_app) do
      captured = handled
      Class.new(Sidereal::App) do
        session secret: 'a' * 64
        handle(HandleTestTypedCmd) { |cmd| captured << cmd; status 200 }
      end
    end

    def app
      test_app
    end

    # The message shown in each field, blank for a field whose error is cleared.
    def shown_errors = JSON.parse(last_response.body[/"app_test_typed-cmd", (\{.*?\}), null\)/, 1])

    def post_payload(payload)
      post '/commands', command: { type: 'app_test.typed', _cid: 'app_test_typed-cmd', payload: }
    end

    it 'coerces each param to the type its attribute declares' do
      post_payload(title: 'Ruby 101', seats: '30', starts_on: '2026-09-01', published: '1')

      expect(last_response.status).to eq(200)
      payload = handled.first.payload
      expect(payload.seats).to eq(30)
      expect(payload.starts_on).to eq(Date.new(2026, 9, 1))
      expect(payload.published).to be(true)
    end

    it "reads an unchecked check_box's '0' as false" do
      post_payload(title: 'Ruby 101', seats: '30', starts_on: '2026-09-01', published: '0')

      expect(handled.first.payload.published).to be(false)
    end

    it 'streams a field-level error for a param that cannot be typed' do
      post_payload(title: 'Ruby 101', seats: 'lots', starts_on: '2026-09-01', published: '1')

      expect(handled).to be_empty
      expect(last_response.headers['content-type']).to include('text/event-stream')
      expect(shown_errors).to match('title' => '', 'seats' => /\S/, 'starts_on' => '', 'published' => '')
    end

    it "keeps a form's id from closing the script tag it's sent in" do
      post '/commands', command: { type: 'app_test.typed', _cid: %q(x"<b></script>), payload: {} }

      expect(last_response.body.scan('</script>').size).to eq(1)
      expect(last_response.body).to include('("x\\"\\u003cb>')
    end

    describe '#reject in a handle block' do
      let(:after_reject) { [] }

      let(:test_app) do
        ran = after_reject
        Class.new(Sidereal::App) do
          session secret: 'a' * 64
          handle(HandleTestTypedCmd) do |cmd|
            reject(title: 'already taken') if cmd.payload.title == 'Taken'
            ran << cmd
            status 200
          end
        end
      end

      it 'streams the errors and halts the handler' do
        post_payload(title: 'Taken', seats: '30', starts_on: '2026-09-01', published: '1')

        expect(after_reject).to be_empty
        expect(last_response.headers['content-type']).to include('text/event-stream')
        expect(shown_errors).to eq('title' => 'already taken', 'seats' => '', 'starts_on' => '', 'published' => '')
      end

      it 'lets the handler run when it does not reject' do
        post_payload(title: 'Ruby 101', seats: '30', starts_on: '2026-09-01', published: '1')

        expect(last_response.status).to eq(200)
        expect(after_reject.size).to eq(1)
      end
    end

    # The envelope is built server-side, so a request cannot date a command into
    # the future and have the store schedule it.
    it 'ignores envelope fields posted by the client' do
      posted_id = SecureRandom.uuid
      post '/commands', command: {
        type: 'app_test.typed',
        id: posted_id,
        created_at: '2099-01-01T00:00:00.000000+00:00',
        metadata: { admin: 'true' },
        payload: { title: 'Ruby 101', seats: '30', starts_on: '2026-09-01', published: '1' }
      }

      cmd = handled.first
      expect(cmd.id).not_to eq(posted_id)
      expect(cmd.created_at).to be < Time.now + 60
      expect(cmd.metadata).to eq({})
    end
  end
end

# Thin App-level test — App.schedule delegates to its commander, which has
# the Scheduling mixin. Behaviour of the TriggerSchedule handler is covered
# in commander_spec.rb.
RSpec.describe 'Sidereal::App.schedule' do
  before { Sidereal.reset_scheduler! }
  after { Sidereal.reset_scheduler! }

  it 'delegates to the App.commander and registers with Sidereal.scheduler' do
    Object.const_set(:AppSchedTestApp, Class.new(Sidereal::App))
    AppSchedTestApp.class_eval do
      schedule 'Every 5 min' do
        at '*/5 * * * *' do |_cmd|
        end
      end
    end

    expect(Sidereal.scheduler.schedules.size).to eq(1)
    sch = Sidereal.scheduler.schedules.first
    expect(sch.steps.first.expression).to eq('*/5 * * * *')
    expect(AppSchedTestApp.commander::Schedules.const_defined?(:SchedEvery5Min0Step0, false)).to be true
  ensure
    Object.send(:remove_const, :AppSchedTestApp) if Object.const_defined?(:AppSchedTestApp, false)
  end
end

RSpec.describe 'Sidereal::App.dep' do
  include Rack::Test::Methods

  let(:todos) { [] }
  let(:store) { Sidereal::Store::Memory.new }

  before do
    saved = todos
    Sidereal.config.declare('todos') { saved }
    allow(Sidereal).to receive(:store).and_return(store)
  end

  # Injected values are read on instantiation, once the config is built
  before { test_app && Sidereal.config.build! }

  let(:test_app) do
    Class.new(Sidereal::App) do
      session secret: 'a' * 64
      dep :todos

      handle HandleTestCmd do |cmd|
        todos << [:handled, cmd.payload.title]
        status 200
      end

      command HandleTestCmd do |cmd|
        todos << [:processed, cmd.payload.title]
      end
    end
  end

  def app = test_app

  it 'is available in handle blocks' do
    post '/commands', command: { type: 'app_test.do_thing', payload: { title: 'hello' } }

    expect(last_response.status).to eq(200)
    expect(todos).to eq([[:handled, 'hello']])
  end

  it "is available in command blocks, through the app's commander" do
    test_app.commander.handle(HandleTestCmd.new(payload: { title: 'hello' }), broadcaster: Sidereal::Broadcaster.new(pubsub: Sidereal::PubSub::Memory.new, channels: Sidereal.channels))

    expect(todos).to eq([[:processed, 'hello']])
  end

  it 'supports aliases' do
    aliased = Class.new(Sidereal::App) { dep 'todos' => 'items' }

    expect(aliased.commander.new(broadcaster: nil).items).to be(todos)
  end

  it "refuses a name the app already uses, such as #store" do
    expect { Class.new(Sidereal::App) { dep 'sidereal.store' } }
      .to raise_error(Sourced::Component::InjectionError, /already defines #store/)
  end
end

RSpec.describe 'Sidereal::App.assets' do
  # Pages sign their stream URLs with the sidereal.signer component.
  before { Sidereal.config.build! }

  include Rack::Test::Methods

  let(:app) do
    Class.new(Sidereal::App) do
      session(secret: 'a' * 64)
      assets.stylesheet 'app.css', css: 'body { color: red }'
      assets.javascript 'app.js', js: 'console.log(1)'

      page '/' do
        def self.load(_params, _ctx) = new

        def view_template
          div { 'home' }
        end
      end
    end
  end

  it "reads its superclass's assets" do
    child = Class.new(app)
    expect(child.assets.registered?('app.css')).to be(true)
    expect(child.assets).not_to equal(app.assets)
  end

  it 'serves its assets, without a session cookie' do
    get app.assets.path('app.css')

    expect(last_response.status).to eq(200)
    expect(last_response.body).to eq('body { color: red }')
    expect(last_response.headers['cache-control']).to eq('public, max-age=31536000, immutable')
    expect(last_response.headers['set-cookie']).to be_nil
  end

  it 'links each asset from the layout: stylesheets, then scripts, then Datastar' do
    get '/'

    html = last_response.body
    css = html.index(%(<link rel="stylesheet" href="#{app.assets.path('app.css')}" data-sidereal-asset>))
    datastar = html.index('starfederation/datastar')
    js = html.index(%(<script type="module" src="#{app.assets.path('app.js')}" data-sidereal-asset>))
    expect([css, datastar, js]).to all(be_an(Integer))
    expect(css).to be < js
    expect(js).to be < datastar
  end

  it 'links the stylesheet bundle, and each script, in :combined mode' do
    Sidereal.reset_config!
    Sidereal.config.config!('sidereal.secret_key_base') { 'spec-secret-' * 6 }
    Sidereal.config.config!('sidereal.assets.mode') { :combined }
    Sidereal.config.build!
    get '/'

    expect(last_response.body).to include(%(href="#{app.assets.bundle_path}"))
    expect(last_response.body).to include(%(src="#{app.assets.path('app.js')}"))
    expect(last_response.body).not_to include(app.assets.path('app.css'))
  end

  it 'prefixes asset URLs with the mount path' do
    mounted = Rack::URLMap.new('/admin' => app)
    response = Rack::MockRequest.new(mounted).get('/admin/')

    expect(response.body).to include(%(href="/admin#{app.assets.path('app.css')}"))
    expect(Rack::MockRequest.new(mounted).get("/admin#{app.assets.path('app.css')}").status).to eq(200)
  end

  it 'gives components an asset_url helper' do
    logo = Tempfile.create(['logo', '.svg']).tap { |f| f.write('<svg/>'); f.close }
    app.assets.file 'logo.svg', path: logo.path
    image = Class.new(Sidereal::Components::BaseComponent) do
      def view_template = img(src: asset_url('logo.svg'))
    end
    app.get('/logo') { component image.new }

    get '/logo'
    expect(last_response.body).to eq(%(<img src="#{app.assets.path('logo.svg')}">))
  ensure
    File.unlink(logo.path) if logo
  end

  it 'passes requests for other methods under the prefix to the router' do
    post app.assets.path('app.css')
    expect(last_response.status).to eq(404)
  end
end

RSpec.describe Sidereal::App, 'SSE compression' do
  include Rack::Test::Methods

  let(:app) do
    Class.new(Sidereal::App) do
      get('/stream') { browser.patch_elements('<p id="x">' + ('hello ' * 100) + '</p>') }
    end
  end

  def stream(accept)
    get '/stream', {}, 'HTTP_ACCEPT_ENCODING' => accept
    last_response
  end

  it 'compresses with Brotli by default' do
    Sidereal.config.build!

    response = stream('gzip, br')

    expect(response.headers['content-encoding']).to eq('br')
    expect(Brotli.inflate(response.body)).to include('hello hello')
  end

  it 'compresses with the encodings and options of sidereal.sse.compression' do
    sizes = [0, 9].map do |level|
      Sidereal.reset_config!
      Sidereal.config.config!('sidereal.secret_key_base') { 'spec-secret-' * 6 }
      Sidereal.config.config!('sidereal.sse.compression') { [[:gzip, { level: }]] }
      Sidereal.config.build!
      response = stream('gzip, br')

      expect(response.headers['content-encoding']).to eq('gzip')
      expect(Zlib.gunzip(response.body)).to include('hello hello')
      response.body.bytesize
    end

    expect(sizes.first).to be > sizes.last
  end

  it "doesn't compress when sidereal.sse.compression is false" do
    Sidereal.config.config!('sidereal.sse.compression') { false }
    Sidereal.config.build!

    response = stream('gzip, br')

    expect(response.headers).not_to have_key('content-encoding')
    expect(response.body).to include('hello hello')
  end

  it "uses Datastar's setting while the config isn't built" do
    expect(stream('gzip, br').headers['content-encoding']).to eq('br')
  end
end
