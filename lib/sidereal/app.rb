# frozen_string_literal: true

require 'datastar'
require 'datastar/async_executor'
require_relative 'config'
require_relative 'commander'
require_relative 'scripts'
require_relative 'components/basic_layout'

Datastar.configure do |config|
  config.compression = Sidereal::Config::DEFAULT_SSE_COMPRESSION
  config.executor = Datastar::AsyncExecutor.new
end

module Sidereal
  class App < Router
    extend Deps

    HANDLE_METHOD_PREFIX = '__handle_'
    QUERY_METHOD_PREFIX = '__query_'

    # Installed by {.handle} when called without a block: dispatches the
    # validated command to the async store and returns +200+.
    DEFAULT_HANDLE_BLOCK = ->(cmd) {
      dispatch(cmd)
      status 200
    }

    # A Datastar streamer that appends an exception raised while a response
    # streams to the page, as {ShowExceptions} does for one raised before the
    # response starts. It's raised on afterwards, for the +on_error+
    # callbacks. The {.streamer_class} of apps that {.show_exceptions?}.
    class ExceptionStreamer < Datastar::Dispatcher
      def stream(streamer = nil, **, &block)
        streamer ||= block
        reporting = lambda do |sse|
          streamer.call(sse)
        rescue StandardError => ex
          report_exception(sse, ex) unless client_disconnect?(ex)
          raise ex
        end
        super(reporting, **)
      end

      private def report_exception(sse, ex)
        overlay = Components::ExceptionView.new(ex, request:, overlay: true).call
        sse.patch_elements(overlay, selector: 'body', mode: 'append')
      rescue StandardError
        nil # the stream is gone: the exception it carried is the one to raise
      end
    end

    class << self
      # Whether this app reports exceptions to the browser, with
      # {ShowExceptions} and {ExceptionStreamer}. Decided once, when the class
      # is defined, by {Sidereal.development?}: set +APP_ENV+ or
      # {Sidereal.environment=} before loading the app's classes.
      def show_exceptions?
        @show_exceptions = Sidereal.development? if @show_exceptions.nil?
        @show_exceptions
      end

      # The router, wrapped in {ShowExceptions} when the app {.show_exceptions?},
      # inside any middleware added with {.session}.
      def router_app = show_exceptions? ? ShowExceptions.new(method(:route)) : method(:route)

      # The class of {#datastar}: {ExceptionStreamer} when the app {.show_exceptions?}.
      def streamer_class
        @streamer_class ||= show_exceptions? ? ExceptionStreamer : Datastar::Dispatcher
      end

      def inherited(subclass)
        super
        subclass.app
        subclass.streamer_class
        handled_commands.each do |type, klass|
          subclass.handled_commands[type] = klass
        end
        subclass.handled_queries.merge!(handled_queries)
      end

      # Registry of command classes this app exposes to the web via
      # +POST /commands+. Populated by {.handle}. Each subclass gets
      # its own copy (seeded from the superclass in {.inherited}), so
      # later +handle+ calls on a parent don't leak into children that
      # have already been defined.
      #
      # @return [Hash{String => Class<Sidereal::Message>}] type string → command class
      def handled_commands
        @handled_commands ||= {}
      end

      # The page queries this app takes at a page's {Page::UPDATES_PATH}, by
      # type, with the method that answers each, or +nil+ for the default.
      # Populated by {.page} and {.query}. Each subclass gets its own copy.
      #
      # @return [Hash{String => Symbol, nil}]
      def handled_queries
        @handled_queries ||= {}
      end

      # This app's form serializer, compiled over {.handled_commands} — the
      # commands a form submission is allowed to name. See {Sidereal::FormsCodec}.
      #
      # Reading it compiles, so a subclass that inherits its parent's
      # +handled_commands+ without calling {.handle} itself still has a working
      # codec. That compile cannot introduce a new failure: every pair it needs
      # was already built (and cached) when the parent declared the command.
      #
      # @return [Sidereal::FormsCodec]
      def forms_codec
        @forms_codec ||= FormsCodec.new(registry: FormsCodec::HandledCommands.new(self)).compile!
      end

      # This app's static assets: register stylesheets, scripts and files on
      # it as the app loads. It reads its superclass's assets, which come first.
      # Served under {Assets::PREFIX}; layouts link them. See {Sidereal::Assets}.
      #
      #   assets.stylesheet 'app.css', path: Sidereal.root.join('assets/app.css')
      #
      # @return [Sidereal::Assets]
      def assets
        @assets ||= Assets.new(superclass.respond_to?(:assets) ? superclass.assets : nil)
      end

      # Serves {.assets} ahead of {.app}, so asset responses carry no session
      # cookie, and the rest through it.
      def call(env)
        return assets.call(env) if asset_request?(env)

        super
      end

      # Register the assets and command handlers +component+ declares with
      # the app, if it declares any: a layout needn't be a Sidereal component.
      # Not through {.install}, since a page's own +sidereal_install+ may
      # mount it.
      private def register_declarations_of(component)
        component.register_assets(assets) if component.respond_to?(:register_assets)
        component.register_handlers(self) if component.respond_to?(:register_handlers)
      end

      private def asset_request?(env)
        env[Rack::PATH_INFO].to_s.start_with?(Assets::PATH_PREFIX) &&
          (env[Rack::REQUEST_METHOD] == Rack::GET || env[Rack::REQUEST_METHOD] == Rack::HEAD)
      end

      # The layout pages render in. Setting one registers the assets and
      # command handlers it declares (see {Components::BaseComponent.stylesheet}
      # and {Components::BaseComponent.handle}).
      #
      # @param ly [Class, nil] a layout component, to set it
      # @return [Class]
      def layout(ly = nil)
        if ly
          register_declarations_of(ly)
          @layout = ly
        end
        @layout || Components::BasicLayout
      end

      # Mount a page at its path, and register the assets and command handlers
      # it declares, and those of the +layout+ it's given, if any (see
      # {Components::BaseComponent.stylesheet} and
      # {Components::BaseComponent.handle}).
      def page(pg, layout: nil, &block)
        page_class = case pg
        in String => path if block_given?
          pagek = Class.new(Page, &block)
          pagek.path(path)
          pagek
        in Class => pagek if pagek < Page
          pagek
        else
          raise ArgumentError, "expected a Page subclass, or a path and a block, but got #{pg.inspect}"
        end

        register_declarations_of(layout) if layout
        register_declarations_of(page_class)
        layout ||= self.layout

        Sidereal::Page.register(page_class)
        if (query_class = page_class.query_class) && !handled_queries.key?(query_class.type)
          query(query_class)
        end
        get(page_class.path) do
          page_params = page_class.parse_params(params)
          halt 400, 'Bad Request' unless page_params.valid?

          component page_class.load_for(page_params.value, self), layout:
        end

        self
      end

      # Inject components of {Sidereal.config} where the app's handlers run:
      # into the app itself, whose per-request instance runs the {.handle}
      # blocks, and into its {.commander}, whose per-command instance runs the
      # {.command} blocks.
      #
      #   dep :db
      #   dep 'sourced.store' => 'events'
      #
      #   handle AddTodo do |cmd|
      #     db[:todos].insert(cmd.payload.to_h)
      #   end
      #
      # Commanders registered with {.commands} declare their own. A subclass
      # inherits the parent's injections for its +handle+ blocks, but gets its
      # own commander: it declares what its +command+ blocks use with
      # +commander.dep+, since +dep+ would inject into the app a second time,
      # which raises.
      #
      # @param specs (see Sidereal::Deps#dep)
      # @return [self]
      def dep(*specs)
        commander.dep(*specs)
        super
      end

      def commander
        @commander ||= begin
          cls = Class.new(Commander)
          const_set(:Commander, cls)
          cls
        end
      end

      # Register one or more *additional* commanders with the app, beyond
      # the default inline commander that {.command}/{.schedule} target.
      # Each commander is wired into the process-global {Sidereal.registry},
      # which routes commands to commanders by class at dispatch time.
      #
      # @example Register an existing commander class
      #   commands CustomerStateMachine
      #
      # @example Register a subclass that extends an existing commander
      #   commands SomeCommander do
      #     command Extra do |cmd| ... end
      #   end
      #   # SomeCommander is *not* mutated; a subclass inheriting its
      #   # command registrations (see Commander.inherited) is registered.
      #
      # @example Build and register a brand-new anonymous commander
      #   commands do
      #     command StartTrial do |cmd| ... end
      #   end
      #
      # @param cmder [Class, nil] an existing commander class, or nil to
      #   build a fresh one from the block
      # @return [self]
      def commands(cmder = nil, &block)
        if cmder.nil? && block.nil?
          raise ArgumentError, 'commands requires a commander class or a block'
        end

        cmder = Class.new(cmder || Commander, &block) if block
        Sidereal.register(cmder)
        self
      end

      # Let an object wire itself into this app. The installer implements
      # `.sidereal_install(app, ...)` and calls whatever macros it needs —
      # `handle`, `commands`, `channel_name`, `page` — so a component that
      # spans several of them (a {Sidereal::Dataflow}, say) is registered in
      # one line, and the knowledge of what it needs stays with it. Extra
      # arguments are passed through.
      #
      # @example
      #   install Onboarding, reset: true
      #   # == handle Onboarding::Run; handle Onboarding::Reset; commands Onboarding
      #
      # @param installer [#sidereal_install]
      # @return [self]
      def install(installer, ...)
        unless installer.respond_to?(:sidereal_install)
          raise ArgumentError, "#{installer.inspect} does not respond to .sidereal_install(app, ...)"
        end

        installer.sidereal_install(self, ...)
        self
      end

      # Install a component, which registers the assets and command handlers
      # it declares (see {Components::BaseComponent.stylesheet} and
      # {Components::BaseComponent.handle}) with the app: {.install},
      # named for what it's given. Unrelated to {#component}, which renders a
      # component from a route.
      #
      # @example
      #   component UI::Chat
      #
      # @param component [#sidereal_install]
      # @return [self]
      alias_method :component, :install

      # Register a channel-name resolver. Sugar for
      # {Sidereal.channels.channel_name}.
      #
      # @example Catch-all (any message type)
      #   channel_name { |cmd| "todos.#{cmd.payload.list_id}" }
      #
      # @example Typed registration
      #   channel_name SomeCmd do |cmd|
      #     "things.#{cmd.payload.thing_id}"
      #   end
      #
      # @example Multiple types sharing one resolver
      #   channel_name CmdA, CmdB do |cmd|
      #     "..."
      #   end
      #
      # System notifications ({Sidereal::System::NotifyRetry} and
      # {NotifyFailure}) are delivered by the exceptions registry's
      # default publisher on the failed command's channel, not through
      # user resolvers — so resolvers registered here don't need to
      # handle them.
      #
      # @param message_classes [Array<Class>] zero or more message classes
      # @return [self]
      def channel_name(*message_classes, &block)
        Sidereal.channels.channel_name(*message_classes, &block)
        self
      end

      # Add helper methods to the *default* inline commander (the one
      # {.command}/{.schedule} target). Use for shared private helpers that
      # command handlers call.
      #
      # @example
      #   command_helpers do
      #     private def repo = MyRepo.new
      #   end
      #
      # @return [self]
      def command_helpers(&block)
        commander.class_eval(&block) if block
        self
      end

      def before_command(&block)
        define_method(:before_command, &block)
        private :before_command
      end

      # Register a command with the app's {Commander}, so the async
      # worker pipeline can process it. Commands registered only via
      # +command+ are *not* addressable from the browser — they are
      # internal workflow steps, dispatched from other handlers,
      # automations, or sagas.
      #
      # To expose a command to the web (+POST /commands+), register it
      # additionally with {.handle}.
      #
      # @see .handle for web exposure
      # @see Sidereal::Commander#command
      def command(...)
        commander.command(...)
        Sidereal.register(commander)
        self
      end

      def schedule(...)
        commander.schedule(...)
        Sidereal.register(commander)
        self
      end

      # Expose a command to the web (+POST /commands+) and register a
      # handler that runs synchronously during the HTTP request.
      #
      # Every call to +handle+ does two things:
      # 1. Adds the command class to the app's +handled_commands+
      #    registry. Types not in this registry return +404+ from
      #    +POST /commands+.
      # 2. Defines a handler method. If a block is given, it is the
      #    handler; otherwise {DEFAULT_HANDLE_BLOCK} is installed,
      #    which simply dispatches the command to the async store and
      #    returns +200+.
      #
      # +handle+ does **not** register the command with the async
      # {Commander}. If you want a web-submitted command to also be
      # processed by workers, register it separately with {.command}.
      # (The default handler's +dispatch+ will push it onto the store,
      # where a +command+ block can pick it up.)
      #
      # Inside a custom block you have access to:
      # - +browser+ — the SSE stream for pushing DOM updates (requires an SSE request)
      # - +dispatch(MessageClass, payload)+ — correlate and append a new command to the store
      # - +store+, +pubsub+, +params+, +session+ — the usual App instance helpers
      #
      # @param cmd_classes [Array<Class<Sidereal::Message>>] one or more command classes to expose
      # @yield [cmd] the handler block, executed in the App instance context
      # @yieldparam cmd [Sidereal::Message] the validated, metadata-enriched command
      # @return [self]
      #
      # @example Expose multiple commands with the default async-dispatch handler
      #   handle AddTodo, RemoveTodo
      #
      # @example Expose a single command with a paired async worker
      #   handle AddTodo
      #   command AddTodo do |cmd|
      #     TODOS[cmd.payload.todo_id] = cmd.payload
      #   end
      #
      # @example Custom handler that dispatches a follow-up command
      #   handle AddTodo do |cmd|
      #     TODOS[cmd.id] = cmd.payload.to_h
      #     dispatch NotifyUser, text: "Todo added: #{cmd.payload.title}"
      #     status 200
      #   end
      #
      # @example Streaming DOM updates back to the browser via SSE
      #   handle AddTodo do |cmd|
      #     TODOS[cmd.id] = cmd.payload.to_h
      #     browser.patch_elements TodoList.new(TODOS.values)
      #     browser.execute_script %(document.querySelector('.flash').textContent = 'Saved!')
      #   end
      def handle(*cmd_classes, &block)
        cmd_classes.each do |cmd_class|
          handled_commands[cmd_class.type] = cmd_class
          method_name = Sidereal.message_method_name(HANDLE_METHOD_PREFIX, cmd_class.type)
          block ||= DEFAULT_HANDLE_BLOCK
          define_method(method_name, &block)
          private(method_name)
        end
        # Exposing a command to the web is also the claim that its payload can be
        # carried by a form, so this is where that is proved. Compiled pairs are
        # cached per class, so only the commands just added actually build.
        forms_codec.recompile!
        self
      end

      # Answer the queries that change a page's filters (see
      # {Page.query_schema}). {.page} registers the default for a page with
      # filters: publish the query to the stream of the page that sent it, which
      # renders the page, and respond +204+.
      #
      # With a block, the block answers in the response to the form's own
      # request, and the page's stream only takes in the new filters:
      #
      #   query SearchPage::Query do |query|
      #     browser.patch_elements ProductList.new(Product.search(query.payload.q))
      #   end
      #
      # The block runs in the app instance, as {.handle}'s do. {#load_page}
      # loads the whole page for the query. The query is published once the
      # block returns, which is before the browser gets its patches. If the
      # block calls +reject+ or +halt+, or raises, it isn't published, and the
      # page keeps the filters it had.
      #
      # A query is never stored, and {.before_command} doesn't run for it.
      #
      # @param query_classes [Array<Class<Sidereal::Query>>] pages' query classes
      # @yieldparam query [Sidereal::Query] with all the page's params, decoded
      # @return [self]
      # @raise [ArgumentError] without a query class
      def query(*query_classes, &block)
        unless query_classes.any? && query_classes.all? { |klass| klass.is_a?(Class) && klass < Query }
          raise ArgumentError, "expected a page's Query classes, but got #{query_classes.inspect}"
        end

        query_classes.each do |query_class|
          method_name = :"#{QUERY_METHOD_PREFIX}#{query_class.type}" if block
          handled_queries[query_class.type] = method_name
          private define_method(method_name, &block) if block
        end
        self
      end
    end

    # A page's live updates. The token is the one the layout signed into the
    # page (see {Page.stream_token}), so the browser can only subscribe to the
    # channels the page named. One that doesn't verify, as after the session
    # renews or the secret changes, gets the page reloaded for a fresh one.
    #
    # The layout opens it with a POST, so the page's signals come in the body:
    # in a URL, more than a few KB of them would be refused. GET works too, for
    # clients that send none.
    %i[get post].each do |verb|
      public_send(verb, "#{Sidereal::Page::UPDATES_PATH}/:token") do |token:|
        if (stream = Sidereal::Page.resolve_stream(token, self))
          stream_page(stream)
        else
          reload_stale_page
        end
      end
    end

    # A page's form sends its filters here, to change those its stream renders
    # with. The token names the page and the stream, and holds the page's other
    # params, so the browser can only send filters. Invalid ones get the errors
    # shown in the form, and none of them apply. See {.query}.
    post "#{Sidereal::Page::UPDATES_PATH}/:token/query" do |token:|
      stream = Sidereal::Page.resolve_stream(token, self)
      next reload_stale_page unless stream

      page_class = stream.page_class
      query_class = page_class.query_class
      halt 404, 'unknown query' unless stream.id && query_class && self.class.handled_queries.key?(query_class.type)

      catch(:reject) do
        @__query_class = query_class
        result = page_class.resolve_query(stream.params, request.POST)
        reject(result.errors) unless result.valid?

        query = query_class.new(payload: result.value, metadata: query_metadata(stream))
        filters = page_class.encode_filters(page_class.query_params(query))
        halt 413, 'query too large' if filters.bytesize > Query::MAX_BYTES
        halt 400, 'Bad Request' unless Rack::Utils.unescape(filters).valid_encoding?

        handle_query(query, stream)
      end
    end

    private def query_metadata(stream)
      {
        Sidereal::Page::SESSION_DIGEST_KEY => Sidereal::Page.session_digest(self),
        Query::STREAM_KEY => stream.id,
        Query::SEQUENCE_KEY => query_sequence,
        Query::FORM_KEY => query_form
      }.compact
    end

    # The id prefix of the form that sent the query, or +nil+ if it isn't one
    # a form can have.
    private def query_form = query_header(Query::FORM_HEADER)[/\A[\w-]{1,200}\z/]

    private def query_sequence = Integer(query_header(Query::SEQUENCE_HEADER), 10, exception: false)

    private def query_header(name)
      request.get_header("HTTP_#{name.upcase.tr('-', '_')}").to_s.dup.force_encoding(Encoding::UTF_8).scrub
    end

    # Run the app's handler for +query+, if it has one, and publish the query
    # to the stream of the page that sent it.
    private def handle_query(query, stream)
      channel = Sidereal::Page.stream_channel_for(stream.id, session: Sidereal::Page.session_digest(self))
      unless (method_name = self.class.handled_queries[query.class.type])
        pubsub.publish(channel, query)
        halt 204
      end

      # What the handler dispatches carries the query's session, not its delivery.
      session = query.metadata.slice(Sidereal::Page::SESSION_DIGEST_KEY)
      @__current_msg = query.with(metadata: session)
      response = send(method_name, query)
      pubsub.publish(channel, query.with_metadata(Query::RENDERED_KEY => true))
      response
    end

    # Load the page +query+ is for, with the query's filters, for a {.query}
    # block that patches the whole page:
    #
    #   query SearchPage::Query do |query|
    #     browser.patch_elements load_page(query)
    #   end
    #
    # @param query [Sidereal::Query]
    # @return [Sidereal::Page]
    private def load_page(query)
      page_class = Sidereal::Page.for_query(query)
      page_class.load_for(page_class.query_params(query), self, form: query.metadata[Query::FORM_KEY])
    end

    # Reloads the page, at most once every 10 seconds per tab: a token that
    # keeps failing, as with a secret that differs between processes, would
    # otherwise reload it in a loop. See {Scripts::THROTTLED_RELOAD}.
    STALE_STREAM_SCRIPT = "#{Scripts::THROTTLED_RELOAD}('sidereal.stale-stream-reload')"

    private def reload_stale_page
      Console.warn(self, 'Rejected a live updates token: reloading the page for a fresh one')
      datastar.execute_script(STALE_STREAM_SCRIPT)
    end

    # Subscribe to the stream's channels and stream the page's reactions to
    # them over SSE.
    private def stream_page(stream)
      channel = pubsub.subscribe(*stream.channels)

      datastar.on_client_disconnect do |*args|
        Console.info 'client disconnect'
        channel.stop
      end.on_server_disconnect do |*args|
        Console.info 'server disconnect'
        channel.stop
      end.on_error do |ex|
        Console.error(self, 'SSE stream error', exception: ex)
        channel.stop
      end

      datastar.stream do |sse|
        Console.info 'client connect'
        stream.page_class.stream(
          channel, sse, stream.params, self,
          live: stream.live, id: stream.id, channel_names: stream.page_channels
        )
      end
    end

    # Form params arrive as Strings, whatever the payload schema declares. The
    # app's {FormsCodec} types them from that schema — and only the payload:
    # the envelope is built here, so a request cannot set its own +id+ or date
    # the command into the future.
    post '/commands' do
      params = Types::SymbolizedHash.parse(request.params['command'])
      cmd_class = self.class.handled_commands[params[:type]]
      halt 404, 'unknown command' unless cmd_class

      # {#reject} throws +:reject+ with its error stream, which is the response.
      catch(:reject) do
        result = self.class.forms_codec.resolve(params[:type], params[:payload])
        reject(result.errors) unless result.valid?

        handle_local_command(cmd_class.new(payload: result.value))
      end
    end

    # A command sent from a browser carries its session's digest, so the
    # notifications it causes reach only that session's pages.
    private def handle_local_command(cmd)
      if (digest = Sidereal::Page.session_digest(self))
        cmd = cmd.with_metadata(Sidereal::Page::SESSION_DIGEST_KEY => digest)
      end
      method_name = Sidereal.message_method_name(HANDLE_METHOD_PREFIX, cmd.type)
      @__current_msg = before_command(cmd)
      send(method_name, @__current_msg)
    end

    # This dispatch is available to sync command handlers
    # @example
    #  handle SomeCommand do |cmd|
    #    dispatch cmd
    #  end
    private def dispatch(*args)
      cmd = case args
        in [Class => c, Hash => payload]
          c.new(payload:)
        in [Class => c]
          c.new
        in [Sourced::Message => m]
          m
      end

      cmd = @__current_msg.correlate(cmd) if @__current_msg
      store.append(cmd)
    end

    # Render a component that responds to +#call(context:)+.
    #
    # Calls the component with the app instance as context,
    # and sets the response body to the return value.
    #
    # If +cmp+ is a {Sidereal::Page} it is wrapped in the app's layout
    # (or the +layout:+ override). Any other +#call+-compatible component
    # is rendered directly — layouts are page-only.
    #
    # @param cmp [#call] component responding to +#call(context:)+
    # @param status [Integer, nil] HTTP status code. Defaults to a page's
    #   {Sidereal::Page#http_status} (404 for a page {Sidereal::Page.not_found}
    #   marked), and to 200 for anything else
    # @param layout [Class<Sidereal::Components::Layout>, nil] layout class to wrap a page in;
    #   defaults to the app's configured layout. Pass +nil+ to render a page without a layout.
    #   Ignored when +cmp+ is not a {Sidereal::Page}.
    #
    # @example Render a page (auto-wrapped in the app's layout)
    #   get '/dashboard' do
    #     component DashboardPage.new(current_user)
    #   end
    #
    # @example Render a non-page component directly
    #   get '/healthz' do
    #     component HealthCheck.new
    #   end
    def component(cmp, status: nil, layout: self.class.layout)
      self.status(status || (cmp.is_a?(Sidereal::Page) ? cmp.http_status : 200))
      cmp = layout.new(cmp) if layout && cmp.is_a?(Sidereal::Page)
      body cmp.call(context: self)
    end

    def params
      @params ||= request.env.fetch('router.params', EMPTY_PARAMS)
    end

    # The URL of one of the app's {.assets}: the +sidereal.assets.host+, if any,
    # the app's mount path, and the asset's digested path.
    #
    # @param name [String] ex. +"logo.svg"+
    # @return [String]
    def asset_url(name)
      assets = self.class.assets
      assets.href(assets.path(name), script_name:)
    end

    def pubsub
      Sidereal.pubsub
    end

    # This app's form serializer. Components render through it, reaching it as
    # +context.forms_codec+.
    #
    # @return [Sidereal::FormsCodec]
    def forms_codec = self.class.forms_codec

    private def store
      Sidereal.store
    end

    # The Datastar dispatcher for the current request. Supports both one-off
    # updates (+#patch_elements+, +#patch_signals+, +#execute_script+, etc.)
    # and multi-event streaming via +#stream { |sse| ... }+.
    #
    # Also aliased as {#browser} for readability inside handler blocks.
    def datastar
      @datastar ||= self.class.streamer_class.new(request:, view_context: self, heartbeat: 0.4, compression: sse_compression).on_error do |err|
        puts "Datastar error: #{err}"
        puts err.backtrace.join("\n")
      end
    end

    alias_method :browser, :datastar

    # The +sidereal.sse.compression+ component, or Datastar's own setting while
    # the config isn't built, as in specs that call an app without booting it.
    private def sse_compression
      Sidereal.config['sidereal.sse.compression']
    rescue Sourced::Component::NotBuiltError
      Datastar.config.compression
    end

    private def before_command(cmd)
      cmd
    end

    # Reject the current command or query: stream field-level validation errors
    # back to the browser via SSE and stop handling it.
    #
    # For each error, sets the text of the matching error-message element and
    # adds an +errors+ CSS class to the field wrapper. Clears both for the
    # form's other fields. Expects the form to use the {Components::Command}
    # component, which generates the matching element IDs from the command's
    # +_cid+ value.
    #
    # Called automatically for invalid commands and queries. Inside a +handle+
    # or +query+ block it halts the block: nothing after the +reject+ runs, and the error stream
    # is the response.
    #
    # @param errors [Hash{Symbol => String}] field name to error message pairs
    #
    # @example Custom validation in a handle block
    #   handle PlaceOrder do |cmd|
    #     reject(email: 'invalid domain') if cmd.payload.email.end_with?('@invalid.com')
    #
    #     dispatch ConfirmOrder, order_id: cmd.payload.order_id
    #     browser.patch_elements OrderConfirmation.new(cmd.payload)
    #   end
    private def reject(errors)
      if @__query_class
        form = query_form
        fields = @__query_class.filter_names
        sequence = query_sequence
      else
        command = request.params['command']
        form = command['_cid']
        fields = self.class.handled_commands[command['type']].payload_attribute_names
      end
      throw :reject, datastar.execute_script(Scripts.field_errors(form, fields, errors, sequence:))
    end
  end
end
