# frozen_string_literal: true

require 'set'
require 'openssl'
require 'securerandom'
require 'uri'
require 'rack/utils'
require 'async/queue'
require_relative 'components/base_component'
require_relative 'components/system_notify'
require_relative 'scripts'

module Sidereal
  class Page < Components::BaseComponent
    METHOD_PREFIX = '__on_'

    # Fiber-local slot holding the page being rendered, so a command form
    # anywhere in the component tree can register itself on that page, and a
    # query form can show its filters.
    # +Thread.current[]+ is fiber-local, which is what makes this safe under
    # Async: each render runs to completion inside one fiber, and Phlex tracks
    # its own current component the same way.
    RENDERING_KEY = :__sidereal_rendering_page__

    # Where pages' live updates streams are mounted, each at
    # +/_updates/<token>+. See {.stream_token}.
    UPDATES_PATH = '/_updates'

    # The channel {#channel_names} subscribes a page to unless it says otherwise.
    DEFAULT_CHANNEL = Channels::DEFAULT_CHANNEL

    # The +purpose+ stream tokens are signed for. See {Signer#generate}.
    STREAM_PURPOSE = 'sidereal.page_stream'

    # A verified stream token: the page to stream, its decoded params, and
    # the channel patterns to subscribe to: the page's {#channel_names}, its
    # session's {.session_channel}, and its own {.stream_channel_for}. See
    # {.resolve_stream}.
    #
    # +id+ tells the stream of one render of a page from any other, in the same
    # session or not. The browser's reconnects keep it. It's +nil+ for a stream
    # that isn't live.
    #
    # +page_channels+ are the {#channel_names} alone.
    #
    # +live+ is whether the page takes live updates, which is whether it named
    # any channels. A stream that isn't live only follows the page's assets
    # for live reload, and never renders the page: what's in the browser may
    # have been rendered from more than the page's params, as a route that
    # renders a page itself can.
    Stream = Data.define(:page_class, :params, :channels, :live, :id, :page_channels) do
      def initialize(page_class:, params:, channels:, live: true, id: nil, page_channels: nil) = super
    end

    # The local signal the layout sets to the URL of the page's stream.
    STREAM_URL_SIGNAL = '_stream_url'

    # A Datastar expression that opens the page's stream, or opens it again:
    # Datastar cancels the one before. It sends the page's signals as they are
    # now, which {.stream} finds in +sse.signals+, so a page can change what it
    # shows by changing its signals and opening its stream again:
    #
    #   button(data: { 'on:click' => "$sort = 'name'; #{Sidereal::Page::OPEN_STREAM}" }) { 'By name' }
    #
    # The stream closes while the tab is hidden, and opens again after.
    OPEN_STREAM = "@post($#{STREAM_URL_SIGNAL}, {openWhenHidden: false})"

    # What {.stream_token} signs. A token whose data doesn't match it
    # doesn't resolve.
    STREAM_DATA = Types::Hash[
      'page' => Types::String,
      'params' => Types::Hash,
      'channels' => Types::Array[Types::ChannelPattern],
      'session' => Types::String.nullable,
      'stream?' => Types::String
    ]

    # Every page stream in a session also subscribes to that session's
    # channel, +sidereal.sessions.<session digest>+, which nothing but
    # Sidereal publishes to. It carries what's meant for one user only, such
    # as the notifications for a command that failed. See {.session_channel}.
    SESSION_CHANNEL_PREFIX = 'sidereal.sessions'

    # What {.stream_channel_for} starts with for a stream without a session.
    STREAM_CHANNEL_PREFIX = 'sidereal.streams'

    # The metadata key {App} stamps a command sent from a browser with: its
    # session's {.session_digest}, which names the session without giving
    # its id away. Messages correlated from the command carry it on, so
    # anything they cause can find the session's channel, with
    # {.session_channel_for}, or tell which session it came from.
    SESSION_DIGEST_KEY = :session_digest

    # The session key {.stream_token} writes to when a session has no id yet,
    # since Rack only gives a session an id once something is stored in it.
    SESSION_KEY = 'sidereal.session'

    # Prefixed to the session id before digesting it into a stream token, so
    # the digest doesn't coincide with the key a server-side session store
    # keeps the session under.
    SESSION_DIGEST_PREFIX = "sidereal.session\0"

    # Reaction run for a message whose class has no handler of its own but
    # whose +correlation_type+ the page reacts to: reload the page from its
    # current params, and morph it into the browser.
    DEFAULT_HANDLER = proc do |_evt|
      reload
    end

    # The signal that holds a live page's current filters, urlencoded in one
    # String, once a {Query} has changed them. The browser sends it when its
    # stream reconnects, which starts from the params in the stream's token.
    QUERY_SIGNAL = 'page_query'

    class PageContext
      # Holds the page's current params: +params+, with the filters in the
      # browser's {QUERY_SIGNAL}, if any, until a {Query} changes them.
      #
      # @param params [Hash] the page's params, decoded by {Page.query_schema}
      #   from its stream token
      # @param live [Boolean] whether the page takes live updates, so may be
      #   rendered again. See {Stream}
      # @param id [String, nil] the stream's id. Without one, it takes no queries
      # @param channel_names [Array<String>, nil] the {Page#channel_names} the
      #   stream was opened with
      def initialize(sse, ctx, page, params:, live: true, id: nil, channel_names: nil)
        @live = live
        @context = ctx
        @browser = sse
        @params = params
        @page_key = sse.signals['page_key']
        @page = page
        @id = id
        @channel_names = channel_names
        @query = @settled = nil # the last query applied, and the last the browser was told of
        @sequence = nil
        @version = @checked = 0 # of the filters, and the last whose channels were checked
        @renders_elsewhere = 0
        @navigated = nil
        restore_filters(sse.signals[QUERY_SIGNAL])
      end

      # Render the page from its current params, unless it isn't live.
      #
      # @return [void]
      def render
        reload if @live
      end

      # Live reload: bring the browser's asset tags up to date, and with
      # +rerender+, render the page again if a file it may link changed, as
      # long as the page is live. See {Assets::LiveReload#sync}.
      #
      # @param rerender [Boolean]
      # @return [void]
      def sync_assets(rerender: true)
        @live_reload ||= Assets::LiveReload.new(browser, context)
        @live_reload.sync(rerender: rerender && @live) { load(params) }
      end

      # Run the page's reaction for +evt+, if any.
      #
      # A handler registered for the message's exact class wins: it was
      # written for that message's shape and reads its payload. Otherwise,
      # when either the message's own +type+ or its +correlation_type+ — the
      # type at the root of its causal chain — is one the page {.on reacts
      # to} without a block, the page reloads. At most one of the two runs.
      def react(evt)
        if (handler = @page.reactions[evt.class])
          self.instance_exec(evt, &handler)
        elsif @page.reloads_on?(evt)
          self.instance_exec(evt, &DEFAULT_HANDLER)
        end
      end

      # React to every message on +channel+ until it stops, coalescing reloads.
      #
      # A fiber reads the channel into a local queue, and this fiber runs the
      # reactions from it, in arrival order. Messages with a handler of their
      # own each run it: the handler may read the payload. Reloads read only
      # current state, so a reload still waiting in the queue when a newer one
      # arrives is skipped, and the newer one renders in its place. A burst
      # of reloads arriving while a render is in flight therefore yields one
      # more render once it finishes, however long the burst, and a lone
      # reload renders as soon as it arrives.
      #
      # A message of the page's {Page.query_class} with this stream's id
      # replaces the page's filters as soon as it arrives, so every later
      # render uses them. One with a lower {Query::SEQUENCE_KEY} than the last
      # is ignored. It then counts as a reload, or runs the page's handler for
      # it, unless a newer query has arrived. A query the app has rendered
      # ({Query::RENDERED_KEY}) does neither, and a reload that was loading
      # when it arrived loads again. The browser's URL and {QUERY_SIGNAL}
      # follow the last query.
      #
      # Exceptions raised by a reaction propagate from here, as they do from
      # {#react}.
      #
      # @param channel [#start] a pubsub channel
      # @yield before the first reaction, once the channel is being read
      # @return [void]
      def run(channel)
        Sync do |task|
          pending = Async::Queue.new
          latest_reload = 0
          reader = task.async do
            channel.start do |evt, _channel|
              if evt.class == @page.query_class
                next unless apply_query(evt)

                handled = evt.metadata[Query::RENDERED_KEY] || @page.reactions[evt.class]
                pending << [evt, handled ? nil : latest_reload += 1]
              elsif @page.reactions[evt.class]
                pending << [evt, nil]
              elsif @page.reloads_on?(evt)
                pending << [evt, latest_reload += 1]
              end
            end
          ensure
            pending.close
          end

          begin
            yield if block_given?
            while (evt, number = pending.pop)
              if number
                reload if number == latest_reload
              elsif evt.class == @page.query_class
                answer_query(evt)
              else
                react(evt)
              end
            end
          ensure
            reader.stop
          end
        end
      end

      private

      # The form that sent the filters is only of interest until they've been
      # shown: from then on, what's in any form is the user's.
      def load(params)
        form = @query.metadata[Query::FORM_KEY] unless @query.equal?(@settled)
        @page.load_for(params, context, form:)
      end

      # Load the page from its current params and patch it in. Loading can wait
      # on IO, and a query can arrive meanwhile. If the app has rendered that
      # query, the page just loaded would replace its results with older ones,
      # so load again.
      def reload
        loop do
          version, query, renders = @version, @query, @renders_elsewhere
          return if @navigated == version

          page = load(params)
          next if renders != @renders_elsewhere

          if version != @checked
            unless same_channels?(page)
              next if version != @version

              @navigated = version
              return browser.execute_script(Scripts.call(Scripts::NAVIGATE, page_path))
            end
            @checked = version
          end

          browser.patch_elements page
          next if renders != @renders_elsewhere

          return settle(query)
        end
      end

      # Whether +page+ still names the channels this stream subscribed to.
      # Filters can change them, and only a new stream token can follow.
      def same_channels?(page)
        @channel_names.nil? || Array(page.channel_names).sort == @channel_names.sort
      end

      # Take the filters from +query+, unless it's for another stream or older
      # than the last one. Everything else in it is ignored: the other params
      # stay as the stream's token has them.
      #
      # @return [Boolean] whether it was applied
      def apply_query(query)
        return false unless @id && query.metadata[Query::STREAM_KEY] == @id

        sequence = query.metadata[Query::SEQUENCE_KEY]
        if sequence.is_a?(Integer)
          return false if @sequence && sequence < @sequence

          @sequence = sequence
        end
        replace_filters(query)
        @query = query
        @renders_elsewhere += 1 if query.metadata[Query::RENDERED_KEY]
        true
      end

      # Run the page's handler for +query+, unless the app rendered it.
      # Skipped once a newer query has arrived, which has its own turn.
      def answer_query(query)
        return unless query.equal?(@query)

        react(query) unless query.metadata[Query::RENDERED_KEY]
        settle(query)
      end

      # Make the browser's URL and {QUERY_SIGNAL} match +query+, and clear the
      # errors of the form that sent it. Skipped if a newer query has arrived.
      def settle(query)
        return if query.nil? || query.equal?(@settled) || !query.equal?(@query)

        @settled = query
        browser.patch_signals(QUERY_SIGNAL => @page.encode_filters(params))
        scripts = [Scripts.call(Scripts::REPLACE_URL, page_path)]
        if (form = query.metadata[Query::FORM_KEY])
          scripts.unshift(Scripts.field_errors(form, @page.query_class.filter_names, sequence: query.metadata[Query::SEQUENCE_KEY]))
        end
        browser.execute_script(scripts.join('; '))
      end

      # The filters the browser held when its stream reconnected. They aren't
      # signed, so they're checked as a query's are, and ignored if invalid.
      def restore_filters(encoded)
        return unless @id && @page.query_class
        return unless encoded.is_a?(String) && encoded.bytesize <= Query::MAX_BYTES

        filters = Rack::Utils.parse_nested_query(encoded)
        return unless Rack::Utils.unescape(encoded).valid_encoding?

        payload = @page.resolve_query(params, filters)
        replace_filters(@page.query_class.new(payload: payload.value)) if payload.valid?
      rescue Rack::BadRequest
        nil
      end

      def replace_filters(query)
        filters = @page.query_class.filter_names
        @params = params.except(*filters).merge(@page.query_params(query).slice(*filters))
        @version += 1
      end

      def page_path = context.url(@page.path_for(params), false)

      attr_reader :browser, :context, :params, :page_key
    end

    private def page_key = self.class.page_key

    # Mark this page as the one rendering for the duration of its template,
    # so nested command forms register on it. Restores whatever was there
    # before, which is +nil+ except for a page rendered inside another.
    private def around_template(&)
      previous = Thread.current[RENDERING_KEY]
      Thread.current[RENDERING_KEY] = self
      super(&)
    ensure
      Thread.current[RENDERING_KEY] = previous
    end

    # The pubsub channel patterns this page subscribes to for live updates.
    # The layout asks the page it renders and signs the answer into the
    # page's stream URL (see {.stream_token}), so the browser can only
    # subscribe to what the page named. Return one pattern as a String, an
    # Array of several to receive more than one stream, such as an entity's
    # updates and system-wide ones, or +[]+ or +nil+ for a page that takes no
    # live updates: the layout then opens no stream for it, unless
    # +sidereal.assets.live_reload+ is on, when it opens one that only
    # follows the page's assets.
    #
    #   def channel_names = "orders.#{channel_segment(@order.id)}"
    #
    #   def channel_names
    #     return [] if @current_step  # a historic snapshot
    #
    #     ["orders.#{channel_segment(@order.id)}", "accounts.#{channel_segment(@order.account_id)}.>"]
    #   end
    #
    # Interpolate values through {#channel_segment}: an id taken from the URL
    # could otherwise be +>+ and turn the channel into a wildcard, which the
    # page would then sign.
    #
    # The answer is fixed when the page first renders: reactions that
    # re-render it, and the browser's reconnects, keep the same stream. Only a
    # {Query} whose filters change the answer loads the page again, for a new one. The
    # default is +['system']+, where messages go that no channel resolver
    # routes elsewhere, so a page can add its own with +super + [...]+.
    #
    # @return [String, Array<String>, nil] exact channel names or wildcard patterns
    def channel_names = [DEFAULT_CHANNEL]

    # +value+ as a String, checked to be exactly one plain segment of a channel
    # name, for interpolating into {#channel_names}. Wildcards are written into the
    # pattern itself (+"orders.>"+), never taken from a value.
    #
    # @param value [#to_s]
    # @return [String]
    # @raise [ArgumentError] if +value+ is blank, contains +.+, or is +*+ or +>+
    private def channel_segment(value)
      segment = value.to_s
      if segment.empty? || segment.include?(PubSub::Pattern::SEGMENT_SEPARATOR) || segment == '*' || segment == '>'
        raise ArgumentError, "#{value.inspect} is not a single plain channel name segment"
      end

      segment
    end

    def page_signals
      { page_key: }
    end

    private def session = context.session

    # The params a page was loaded with, and the id prefix of the query form
    # that has just changed its filters, or +nil+ if they haven't changed.
    CurrentQuery = Data.define(:params, :form)

    # What {.load_for} loaded the page with, for its query forms. +nil+ for a
    # page without filters, or one that wasn't loaded that way.
    #
    # @return [CurrentQuery, nil]
    attr_accessor :current_query

    # The HTTP status the page's route answers with when it renders the page:
    # 200, unless {.not_found} marked it. Live updates re-render it into a
    # stream that's already open, so they don't read it.
    #
    # @return [Integer]
    def http_status = @http_status || 200

    # @param status [Integer]
    attr_writer :http_status

    class << self
      # Mark +page+, as {.load} returns it, as having nothing to show, so its
      # route answers 404 while still rendering it. The page decides what the
      # 404 shows. Live updates keep rendering it as they would any page.
      #
      #   def self.load(params, ctx)
      #     order = Order.find(params[:id])
      #     return not_found new(missing: 'No such order') unless order
      #
      #     new(order:)
      #   end
      #
      # @param page [Page]
      # @return [Page] +page+
      def not_found(page)
        page.http_status = 404
        page
      end

      # The URL pattern the page is mounted on, with named segments
      # (+/accounts/:id/expenses+). Setting it recompiles {.query_schema}, so
      # the segments are picked up whether +path+ is declared before or after
      # the schema.
      #
      # @param p [String, nil]
      # @return [String, nil]
      def path(p = nil)
        if p
          @path = p
          compile_query_schema!
        end
        @path
      end

      # The schema the page's path and query params are decoded through, on
      # the GET request and on every SSE connect and reaction. Only its keys
      # reach {.load}: anything a request carries that isn't declared is
      # dropped.
      #
      # Declare the types in their decoded form. The schema is compiled
      # through +Plumb::Codec::Forms+, so a +Types::Date+ field accepts
      # +"2026-11-01"+ and a +Types::Boolean+ accepts +"true"+ or +"1"+. Each
      # path segment is in the schema as a +String+ unless declared here.
      #
      #   path '/accounts/:id/expenses'
      #   query_schema(
      #     id: Types::UUID::V4,  # the path segment
      #     from?: Types::Date    # an optional query param
      #   )
      #
      # Each call merges into the schema declared so far, starting from the
      # superclass's, and a field declared again takes its new type.
      #
      # A block declares fields as a message's payload does, and can tell
      # apart the ones the browser may change after the page loads, its
      # filters, from the ones that stay as the page was loaded with:
      #
      #   query_schema do
      #     attribute :account_id, Types::UUID::V4
      #     filter? :q, String
      #     filter :sort, Types::String.default('name')
      #   end
      #
      # A page with filters gets a {Query} class for its params, its +Query+
      # constant (see {.query_class}). A path segment can't be a filter.
      #
      # Without arguments, returns the schema: the declared one merged over
      # the path segments, or just the segments (+Types::Hash[id: String]+),
      # or an empty one for a page with neither.
      #
      # @param schema [Plumb::HashClass, nil] a ready +Types::Hash[...]+
      # @param fields [Hash{Symbol => Object}] field types, as given to +Types::Hash[]+
      # @yield declares fields with +attribute+, +attribute?+, +filter+ and
      #   +filter?+. See {Query::Filters}
      # @return [Plumb::HashClass]
      # @raise [Plumb::TypeError] if a field's type has no Forms encoder
      # @raise [ArgumentError] if a filter is a path segment, or with a block
      #   as well as fields
      def query_schema(schema = nil, **fields, &block)
        if block
          raise ArgumentError, 'query_schema takes fields or a block, not both' if schema || fields.any?

          schema = Query.schema(&block)
        end

        if schema || fields.any?
          schema ||= Types::Hash[fields]
          @declared_query_schema = @declared_query_schema ? @declared_query_schema + schema : schema
          compile_query_schema!
        end
        @query_schema || compile_query_schema!
      end

      # The page's own {Query} class, whose payload has the page's
      # {.query_schema}, or +nil+ for a page without filters. It's the page's
      # +Query+ constant, for a class body to react to after declaring the
      # schema:
      #
      #   on Query do |query|
      #     browser.patch_elements ProductList.new(query.payload.q)
      #   end
      #
      # Its type comes from the page's name, or from its {.path} for a page
      # without one, which has no query class until it has a path. Declaring
      # the schema or the path again replaces the class, and keeps its reaction.
      #
      # @return [Class<Query>, nil]
      attr_reader :query_class

      # The serializer of {.query_class} for forms. Apart from {App.forms_codec},
      # so a query can't be sent as a command.
      #
      # @return [FormsCodec, nil] +nil+ for a page without filters
      def query_codec
        @query_codec ||= FormsCodec.for(query_class) if query_class
      end

      # The params +query+ stands for, as {.load} takes them: like
      # {.parse_params}'s, they leave out optional fields without a value.
      #
      # @param query [Query] an instance of {.query_class}
      # @return [Hash{Symbol => Object}]
      def query_params(query)
        query_schema._schema.to_h.each_with_object({}) do |(key, _), params|
          value = query.payload[key.to_sym]
          params[key.to_sym] = value unless value.nil? && key.optional?
        end
      end

      # Decode +filters+ from a browser into a payload of {.query_class}, along
      # with the page's other params, which come from +params+. Anything in
      # +filters+ that isn't a filter is ignored, and a filter it leaves out has
      # no value.
      #
      # @param params [Hash{Symbol => Object}] the page's params, decoded
      # @param filters [Hash{String => Object}] as a form carries them
      # @return [Plumb::Result] +#value+ is the payload when +#valid?+;
      #   +#errors+ a +{filter => message}+ Hash otherwise
      def resolve_query(params, filters)
        names = query_class.filter_names.map(&:to_s)
        fields = encode_params(params).except(*names).merge(filters.slice(*names))
        query_codec.resolve(query_class.type, fields.transform_keys(&:to_sym))
      end

      # The mirror of {.parse_params}, for a page with a {.query_class}.
      #
      # @param params [Hash{Symbol => Object}] decoded params
      # @return [Hash{String => Object}] as a URL or a form carries them
      def encode_params(params)
        query_codec.encode_payload(query_class.new(payload: params)).value
      end

      # The filters in +params+, urlencoded in one String, as the page's
      # {QUERY_SIGNAL} holds them.
      #
      # @param params [Hash{Symbol => Object}] decoded params
      # @return [String]
      def encode_filters(params)
        Rack::Utils.build_nested_query(encode_params(params).slice(*query_class.filter_names.map(&:to_s)))
      end

      # The path and query string that load the page with +params+, for a page
      # with a {.query_class}. Each value is encoded, so it can't add a segment.
      #
      # @param params [Hash{Symbol => Object}] decoded params
      # @return [String]
      def path_for(params)
        query = encode_params(params)
        segments = Router.split_path(path).map do |segment|
          segment.start_with?(':') ? URI.encode_uri_component(query.delete(segment.delete_prefix(':')).to_s) : segment
        end
        filled = "/#{segments.join('/')}"
        query.empty? ? filled : "#{filled}?#{Rack::Utils.build_nested_query(query)}"
      end

      # {.query_schema} compiled through +Plumb::Codec::Forms+: takes the
      # String-valued params of a request or of a stream token, with
      # Symbol or String keys, and returns them typed and filtered.
      #
      # @return [Plumb::Composable]
      def query_decoder
        query_schema
        @query_decoder
      end

      # Decode raw path and query params through the page's {.query_schema}.
      #
      # @param params [Hash, nil] String-valued params, Symbol or String keys
      # @return [Plumb::Result] +#value+ is the decoded, filtered Hash when
      #   +#valid?+; +#errors+ a +{key => message}+ Hash otherwise
      def parse_params(params)
        query_decoder.resolve(params || {})
      end

      # Page classes by {.page_key}, so a stream token can name its page.
      # {App.page} registers the pages it mounts.
      #
      # @return [Hash{String => Class<Page>}]
      def registry
        @registry ||= {}
      end

      def page_key = self.path || self.name

      # The page in {.registry} that +query+ is for.
      #
      # @param query [Query]
      # @return [Class<Page>, nil]
      def for_query(query) = registry.each_value.find { |page| page.query_class == query.class }

      # @param klass [Class<Page>]
      # @return [self]
      def register(klass)
        registry[klass.page_key] = klass
        self
      end

      # Sign +page+'s live updates stream into a token for its URL,
      # +/_updates/<token>+: the page's key, the +params+ it was rendered
      # with, its {#channel_names}, a digest of the session it was rendered
      # in, and a new id for the stream. {.resolve_stream} turns it back into
      # a {Stream}.
      #
      # A session that has no id yet is given one, by storing {SESSION_KEY}
      # in it, so the stream has a {.session_channel}. A page that names no
      # channels only gets a stream for live reload, which follows its
      # assets, not its session: its token has no stream id, is the same
      # in every session, and doesn't start one.
      #
      # Only the params the page's {.query_schema} declares are signed.
      # Returns +nil+, for no stream, when the page names no channels and
      # live reload is off, its class isn't the one {.registry} holds for
      # its key (it wasn't mounted with {App.page}), or +params+ don't decode.
      #
      # @param page [Page] the page being rendered
      # @param params [Hash] the request's raw params
      # @param ctx [Sidereal::App] the request's app instance
      # @param signer [#generate]
      # @return [String, nil]
      # @raise [ArgumentError] if a channel pattern is invalid
      def stream_token(page, params, ctx, signer: Sidereal.signer)
        page_class = page.class
        return unless registry[page_class.page_key].equal?(page_class)

        channels = Array(page.channel_names)
        return if stream_channels(channels).empty?

        channels.each { |pattern| PubSub::Pattern.validate_subscription!(pattern) }
        decoded = page_class.parse_params(params)
        return unless decoded.valid?

        signed_params = params.to_h.select { |key, _| decoded.value.key?(key.to_sym) }
        data = { 'page' => page_class.page_key, 'params' => signed_params, 'channels' => channels, 'session' => nil }
        if channels.any?
          start_session(ctx)
          data.merge!('session' => session_digest(ctx), 'stream' => SecureRandom.hex(16))
        end
        signer.generate(data, purpose: STREAM_PURPOSE)
      end

      # The {Stream} +token+ stands for, or +nil+ unless it was signed with
      # this signer's secret, in the session +ctx+ carries, for a page in
      # {.registry} whose params still decode. A session that has since
      # been renewed, or a token from before the secret changed, gets +nil+.
      # The stream's channels are the page's, and the session's
      # {.session_channel} when it has one, and its own {.stream_channel_for},
      # plus {Assets::CHANNEL} when live reload is on. A page that named no
      # channels gets only {Assets::CHANNEL}, and +nil+ once live reload is off.
      #
      # A request with no session at all, as from a browser that refuses
      # cookies, gets the page's channels without a session channel, rather
      # than +nil+, which would reload the page for a session it never
      # keeps. A token for a page that named no channels isn't bound to a
      # session, so it resolves in any.
      #
      # @param token [String] from {.stream_token}
      # @param ctx [Sidereal::App] the request's app instance
      # @param signer [#verify]
      # @return [Stream, nil]
      def resolve_stream(token, ctx, signer: Sidereal.signer)
        data = STREAM_DATA.resolve(signer.verify(token, purpose: STREAM_PURPOSE))
        return unless data.valid?

        data = data.value
        session = session_digest(ctx) if data['channels'].any?
        return unless session.nil? || data['session'] == session

        page_class = registry[data['page']]
        return unless page_class

        params = page_class.parse_params(data['params'])
        return unless params.valid?

        live = data['channels'].any?
        id = data['stream'] if live
        channels = stream_channels(data['channels'], session:, id:)
        return if channels.empty?

        Stream.new(page_class:, params: params.value, channels:, live:, id:, page_channels: data['channels'])
      end

      # The channels a stream subscribes to: the page's +channels+, the
      # channels of the +session+ digest and of the stream when the page named
      # any, and {Assets::CHANNEL} while live reload is on. A page that names no
      # channels takes no live updates, so with live reload it only follows
      # its assets, not its session.
      #
      # @param channels [Array<String>] the page's {#channel_names}
      # @param session [String, nil] a {.session_digest}
      # @param id [String, nil] the stream's id
      # @return [Array<String>]
      private def stream_channels(channels, session: nil, id: nil)
        if channels.any?
          channels += [session_channel_for(session)] if session
          channels += [stream_channel_for(id, session:)] if id
        end
        channels += [Assets::CHANNEL] if Assets::LiveReload.enabled?
        channels
      end

      # The private channel of the session +ctx+ carries, which every page
      # stream in it subscribes to, or +nil+ without a session id.
      #
      # @param ctx [Sidereal::App]
      # @return [String, nil]
      def session_channel(ctx)
        digest = session_digest(ctx)
        session_channel_for(digest) if digest
      end

      # The private channel of the session whose {.session_digest} is
      # +digest+, as a message's {SESSION_DIGEST_KEY} metadata holds it.
      #
      # @param digest [String]
      # @return [String]
      def session_channel_for(digest) = "#{SESSION_CHANNEL_PREFIX}.#{digest}"

      # The private channel of one page stream, under its session's channel
      # when it has a session. It carries what's meant for one browser tab.
      #
      # @param id [String] a {Stream}'s id
      # @param session [String, nil] the {.session_digest} of the request the
      #   stream was opened with
      # @return [String]
      def stream_channel_for(id, session: nil)
        prefix = session ? session_channel_for(session) : STREAM_CHANNEL_PREFIX
        "#{prefix}.#{id}"
      end

      # A digest of the session id +ctx+ carries, or +nil+ without one, or
      # when +rack.session+ is a plain Hash with no id. Rack assigns a session
      # its id the first time something is stored in it, and only changes it
      # when the session is renewed.
      #
      # The id is digested in its public form, which it has however the
      # session store hands it back: a +Rack::Session::SessionId+, or the
      # String a JSON cookie coder turns it into.
      #
      # @param ctx [Sidereal::App]
      # @return [String, nil]
      def session_digest(ctx)
        session = ctx.request.env['rack.session']
        id = session.id if session.respond_to?(:id)
        return if id.nil? || id.to_s.empty?

        OpenSSL::Digest::SHA256.hexdigest("#{SESSION_DIGEST_PREFIX}#{id}")[0, 32]
      end

      private def start_session(ctx)
        session = ctx.request.env['rack.session']
        return unless session.respond_to?(:id) && session.respond_to?(:[]=)

        session[SESSION_KEY] = true if session.id.nil?
      end

      # Stream live updates for the page at +params+ into +sse+, until
      # +channel+ stops. A live page renders once first, so a tab that
      # reconnects, as browsers do when a tab regains focus, catches up on
      # whatever it missed. It then reacts to each message on +channel+.
      #
      # @param channel [#start] a pubsub channel, subscribed to {#channel_names}
      # @param sse [#patch_elements] the browser's SSE stream
      # @param params [Hash] the page's params, decoded by {.query_schema}
      # @param ctx [Sidereal::App] the request's app instance
      # @param live [Boolean] whether the page takes live updates. See {Stream}
      # @param id [String, nil] the stream's id, which it takes queries for
      # @param channel_names [Array<String>, nil] the page's {#channel_names}
      #   when it was first rendered
      # @return [void]
      def stream(channel, sse, params, ctx, live: true, id: nil, channel_names: nil)
        page_context = PageContext.new(sse, ctx, self, params:, live:, id:, channel_names:)
        page_context.sync_assets(rerender: false) if Assets::LiveReload.enabled?
        page_context.run(channel) { page_context.render }
      end

      # Handlers keyed by message class, matched on the exact class of an
      # incoming message. Populated by {.on} with a block.
      #
      # @return [Hash{Class => Proc}]
      def reactions
        @reactions ||= {}
      end

      # Message type strings the page reloads on. A message matches when its
      # own +type+ or its +correlation_type+ is in this set, so registering a
      # type here covers that message whenever it arrives and everything
      # produced as a consequence of it — the events a handler emitted, the
      # commands those triggered, and so on — without the page knowing each
      # downstream type. Populated by {.on} without a block, which is also
      # what every command form rendered inside the page does (see
      # {Components::Command}).
      #
      # @return [Set<String>]
      def correlation_types
        @correlation_types ||= Set.new
      end

      # Whether +message+ triggers the reload registered by a block-less {.on}:
      # its own type is in {.correlation_types}, or the root of its chain is.
      #
      # @param message [Sourced::Message]
      # @return [Boolean]
      def reloads_on?(message)
        correlation_types.include?(message.type) || correlation_types.include?(message.correlation_type)
      end

      # The page class currently rendering in this fiber, or +nil+ outside a
      # page render. Set by {#around_template}.
      #
      # @return [Class<Page>, nil]
      def rendering = rendering_page&.class

      # The page currently rendering in this fiber, or +nil+ outside a page
      # render.
      #
      # @return [Page, nil]
      def rendering_page = Thread.current[RENDERING_KEY]

      # Whether command forms rendered inside this page register the page to
      # reload on their command — the default. See {.disable_causal_reactivity!}.
      #
      # @return [Boolean]
      def causal_reactivity? = @causal_reactivity != false

      # Stop command forms rendered inside this page from registering it to
      # reload on their command and its consequences. The page then reacts
      # only to what it names with {.on}, block-less or not, which still
      # matches by own type or chain root. Inherited by subclasses.
      #
      # @return [self]
      def disable_causal_reactivity!
        @causal_reactivity = false
        self
      end

      def load(params, ctx)
        raise NotImplementedError
      end

      # {.load} the page, and tell it what its query forms show.
      #
      # @param params [Hash{Symbol => Object}] decoded params
      # @param ctx [Sidereal::App] the request's app instance
      # @param form [String, nil] the id prefix of the form that sent the filters
      # @return [Page]
      def load_for(params, ctx, form: nil)
        page = load(params, ctx)
        page.current_query = CurrentQuery.new(params:, form:) if query_class && page.is_a?(Page)
        page
      end

      def interested?(sse)
        sse.signals['page_key'] == page_key
      end

      def view_template(&block)
        define_method :view_template, &block
      end

      # Register a reaction to +sources+: message classes, or anything that
      # answers +sidereal_events+ with the message classes it stands for.
      # +on(Donation)+ registers every event that changes the +Donation+
      # decider's state, and +on(GamesProjector)+ its +Projected+ signal
      # (see {Integrations::Sourced}, which gives Sourced reactors that
      # answer). A plain object can define +sidereal_events+ too.
      #
      # With a block, the block runs for messages of exactly those classes
      # (see {.reactions}). Without one, the page reloads for any message of
      # those types and for any message whose causal chain starts with one of
      # them (see {.correlation_types}): +on AddTodo+ re-renders the page
      # when the +AddTodo+ command comes back over pubsub, and equally when
      # an event handled from it does; +on MyProjector::Projected+ re-renders
      # on every projector signal, whichever command produced its batch.
      #
      # @param sources [Array<Class<Sourced::Message>, #sidereal_events>]
      # @return [self]
      # @raise [ArgumentError] with no sources, or a source that expands to nothing
      def on(*sources, &block)
        message_classes = sources.flat_map { |source| expand_source(source) }
        raise ArgumentError, 'at least one message class is required' if message_classes.empty?

        message_classes.each do |message_class|
          if block
            reactions[message_class] = block
          else
            correlation_types << message_class.type
          end
        end
        self
      end

      def inherited(subclass)
        super
        reactions.each do |message_class, block|
          if message_class.equal?(query_class)
            subclass.query_reaction = block
          else
            subclass.reactions[message_class] = block
          end
        end
        subclass.correlation_types.merge(correlation_types)
        subclass.query_schema(@declared_query_schema) if @declared_query_schema
        subclass.disable_causal_reactivity! unless causal_reactivity?
      end

      # @return [Array<Symbol>] the names of the path's +:segment+s
      def path_segments
        return [] unless path

        path.split('/').filter_map { |segment| segment.delete_prefix(':').to_sym if segment.start_with?(':') }
      end

      protected

      # The reaction to {.query_class}, held while there's no class to register
      # it for.
      attr_writer :query_reaction

      private

      # Build {.query_schema} and its decoder from the path segments and the
      # declared schema. A schema with no keys would let any Hash through, so
      # its decoder discards everything instead.
      def compile_query_schema!
        schema = Types::Hash[path_segments.to_h { |name| [name, Types::String] }]
        schema += @declared_query_schema if @declared_query_schema
        @query_decoder = if schema._schema.empty?
          Types::Hash.transform(::Hash) { {} }
        else
          Plumb::Codec::Forms >> schema
        end
        @query_schema = schema
        define_query_class!
        schema
      end

      # Set {.query_class} from {.query_schema}, moving the reaction to the
      # class it replaces, if any.
      def define_query_class!
        filters = Query.filters_in(@query_schema._schema)
        if (segment = (filters & path_segments).first)
          raise ArgumentError, "#{segment.inspect} is a segment of #{path}, so it can't be a filter"
        end

        if @query_class
          @query_reaction = reactions.delete(@query_class) || @query_reaction
          remove_const(:Query)
          @query_class = @query_codec = nil
        end
        id = name || path
        return if filters.empty? || id.nil?

        fields = @query_schema._schema.to_h
        @query_class = Query.define("sidereal.queries.#{id}") do
          fields.each { |key, type| key.optional? ? attribute?(key.to_sym, type) : attribute(key.to_sym, type) }
        end
        const_set(:Query, @query_class)
        reactions[@query_class] = @query_reaction if @query_reaction
      end

      # The message classes a source given to {.on} stands for.
      def expand_source(source)
        return [source] unless source.respond_to?(:sidereal_events)

        events = Array(source.sidereal_events)
        raise ArgumentError, "#{source} answers sidereal_events with nothing to react to" if events.empty?

        events
      end
    end

    # Default reactions to framework-dispatched system notifications.
    # Stack toasts at the top of the body. Subclasses inherit these via
    # the {.inherited} hook above; user pages can override with their
    # own +on(NotifyRetry)+ / +on(NotifyFailure)+ blocks. Will be
    # gated on a development-only flag in a future iteration.
    on Sidereal::System::NotifyRetry do |evt|
      browser.patch_elements(
        Sidereal::Components::SystemNotifyRetry.new(evt),
        mode: 'prepend',
        selector: '#sidereal-sysnotify-stack'
      )
    end

    on Sidereal::System::NotifyFailure do |evt|
      browser.patch_elements(
        Sidereal::Components::SystemNotifyFailure.new(evt),
        mode: 'prepend',
        selector: '#sidereal-sysnotify-stack'
      )
    end

    # Live reload: published by {Assets::Watcher} when an asset changes.
    on Sidereal::Assets::Changed do |_evt|
      sync_assets
    end
  end
end
