# frozen_string_literal: true

require 'rack'
require 'rack/session/cookie'
require_relative 'request_helpers'

module Sidereal
  # A minimal Rack-compatible router with a Sinatra-style DSL and
  # trie-based dispatch.
  #
  # Routes are stored in a trie (prefix tree) keyed by path segment,
  # giving O(path segments) lookup regardless of the total number of
  # registered routes. Static segments are matched by exact hash lookup;
  # dynamic segments (+:param+) act as wildcard keys that capture the
  # corresponding path value.
  #
  # Subclass and define routes with {.get}, {.post}, {.put}, {.patch}, {.delete},
  # or {.redirect}. Route blocks are evaluated in the context of a router instance,
  # so they have access to {#request} and any instance methods defined on the subclass.
  #
  # Named parameters in paths (e.g. +:id+) are extracted and passed to the block
  # as keyword arguments. Trailing slashes are handled automatically — +/items+ and
  # +/items/+ match the same route. The root path (+/+) also matches an empty
  # +path_info+ for mounted sub-apps.
  #
  # Unmatched requests return +404+.
  #
  # @example Basic subclass with routes
  #   class MyApp < Sidereal::Router
  #     get '/' do
  #       body 'hello'
  #     end
  #
  #     get '/items/:id' do |id:|
  #       body "item #{id}"
  #     end
  #
  #     post '/items' do
  #       status 201
  #       body 'created'
  #     end
  #
  #     redirect '/legacy', '/items'
  #   end
  #
  # @example Callable handler objects
  #   # Any object (or lambda) that responds to #call(request, response, params)
  #   # can be passed as a handler instead of a block. Useful for
  #   # extracting route logic into standalone, testable objects.
  #   # Callable handlers can either modify the +response+ object or
  #   # return a raw Rack triplet (+[status, headers, body]+).
  #
  #   class ShowItem
  #     def call(request, response, params)
  #       response.body = ["item #{params[:id]}"]
  #     end
  #   end
  #
  #   class MyApp < Sidereal::Router
  #     get '/items/:id', ShowItem.new
  #
  #     # Lambdas work too — return a raw Rack triplet
  #     get '/health', ->(req, resp, params) { [200, {}, ['ok']] }
  #   end
  #
  # @example Mounting as a Rack app
  #   # config.ru
  #   run MyApp
  #
  # @example Using with Rack::Builder
  #   app = Rack::Builder.new do
  #     use Rack::Static, urls: ['/assets'], root: 'public'
  #     run MyApp
  #   end
  class Router
    include RequestHelpers

    Iterable = Plumb::Types::Interface[:each]
    Callable = Plumb::Types::Interface[:call]

    GET = 'GET'
    POST = 'POST'
    DELETE = 'DELETE'
    PATCH = 'PATCH'
    PUT = 'PUT'
    HEAD = 'HEAD'
    OPTIONS = 'OPTIONS'

    # Split a path into segments, stripping leading/trailing slashes.
    #
    # @param path [String] URL path (e.g. +"/items/42/"+)
    # @return [Array<String>] path segments (e.g. +["items", "42"]+)
    def self.split_path(path)
      path.delete_prefix('/').delete_suffix('/').split('/')
    end

    # @api private
    # Matches a colon-prefixed segment and captures the name.
    PARAM_EXP = /\A:(.+)/

    # A dynamic path segment descriptor produced by {.compile}.
    # Holds the parameter name as a Symbol (e.g. +Param[:id]+).
    Param = Data.define(:name)

    # Cookie sessions whose secret comes from a callable: {.session} with
    # +secret: -> { ... }+. Creates its +Rack::Session::Cookie+ on the first
    # request, once the process has built its components, and again whenever
    # the secret changes, as after the components are rebuilt.
    class LazySession
      # @param app [#call] the Rack app to wrap
      # @param secret [#call] returns the secret
      # @param opts [Hash] the options for +Rack::Session::Cookie+
      def initialize(app, secret:, **opts)
        @app = app
        @secret = secret
        @opts = opts
      end

      def call(env)
        secret = @secret.call
        unless secret == @current_secret
          @cookie = Rack::Session::Cookie.new(@app, secret:, **@opts)
          @current_secret = secret
        end
        @cookie.call(env)
      end
    end

    # A node in the route trie.
    #
    # Static segments are stored as hash keys for O(1) lookup.
    # A single optional dynamic segment (+:param+) is stored in
    # {#param_name} / {#param_child} for direct access without
    # scanning keys.
    #
    # The empty-string key (+""+ ) at a leaf holds the handler.
    class Node < Hash
      # @return [Symbol, nil] the parameter name, if this node has a dynamic child
      attr_accessor :param_name

      # @return [Node, nil] the child node for the dynamic segment
      attr_accessor :param_child
    end

    class << self
      # Returns the route tries, keyed by HTTP method.
      #
      # Each value is a {Node} (trie root) where string keys are static
      # path segments, dynamic segments are stored via {Node#param_name}
      # / {Node#param_child}, and the empty-string key (+""+ ) at a
      # leaf holds the handler.
      #
      # @return [Hash{String => Node}]
      def routes
        @routes ||= {
          GET => Node.new,
          POST => Node.new,
          DELETE => Node.new,
          PATCH => Node.new,
          PUT => Node.new,
          HEAD => Node.new,
          OPTIONS => Node.new
        }
      end

      def inherited(subclass)
        routes.each do |k, v|
          subclass.routes[k] = v.dup
        end
      end

      # Register a before-route hook.
      #
      # The block is evaluated in the router instance context before
      # every matched route handler. Use {#halt} inside the block to
      # short-circuit the request (e.g. for authentication).
      #
      # @yield Block evaluated before each route handler
      #
      # @example Require authentication
      #   before do
      #     halt 401, 'unauthorized' unless session[:user_id]
      #   end
      def before(&block)
        define_method(:before_route, &block)
        private :before_route
      end

      # Register a GET route.
      #
      # @param path [String] URL pattern, may include named params (e.g. +/items/:id+)
      # @param handler [#call, nil] callable handler; if omitted, a block is expected
      # @yield Block evaluated in the router instance context when the route matches
      # @yieldparam kwargs [Symbol => String] named parameters extracted from the path
      # @return [self]
      #
      # @example Static path
      #   get '/health' do
      #     body 'ok'
      #   end
      #
      # @example With named parameters
      #   get '/users/:user_id/posts/:id' do |user_id:, id:|
      #     body "user=#{user_id} post=#{id}"
      #   end
      def get(path, handler = nil, &h)
        add GET, path, handler, &h
      end

      # Register a POST route.
      #
      # @param path [String] URL pattern
      # @param handler [#call, nil] callable handler
      # @yield (see .get)
      # @yieldparam kwargs (see .get)
      # @return [self]
      def post(path, handler = nil, &h)
        add POST, path, handler, &h
      end

      # Register a PUT route.
      #
      # @param path [String] URL pattern
      # @param handler [#call, nil] callable handler
      # @yield (see .get)
      # @yieldparam kwargs (see .get)
      # @return [self]
      def put(path, handler = nil, &h)
        add PUT, path, handler, &h
      end

      # Register a PATCH route.
      #
      # @param path [String] URL pattern
      # @param handler [#call, nil] callable handler
      # @yield (see .get)
      # @yieldparam kwargs (see .get)
      # @return [self]
      def patch(path, handler = nil, &h)
        add PATCH, path, handler, &h
      end

      # Register a DELETE route.
      #
      # @param path [String] URL pattern
      # @param handler [#call, nil] callable handler
      # @yield (see .get)
      # @yieldparam kwargs (see .get)
      # @return [self]
      def delete(path, handler = nil, &h)
        add DELETE, path, handler, &h
      end

      # Register a HEAD route. A HEAD request is matched only against
      # HEAD routes, not GET ones.
      #
      # @param path [String] URL pattern
      # @param handler [#call, nil] callable handler
      # @yield (see .get)
      # @yieldparam kwargs (see .get)
      # @return [self]
      def head(path, handler = nil, &h)
        add HEAD, path, handler, &h
      end

      # Register an OPTIONS route, such as an answer to a CORS preflight. An
      # OPTIONS request is matched only against OPTIONS routes.
      #
      # @param path [String] URL pattern
      # @param handler [#call, nil] callable handler
      # @yield (see .get)
      # @yieldparam kwargs (see .get)
      # @return [self]
      # @example
      #   options '/api/items' do
      #     status 204
      #     headers 'allow' => 'GET, POST, OPTIONS'
      #   end
      def options(path, handler = nil, &h)
        add OPTIONS, path, handler, &h
      end

      # Register a GET redirect from one path to another.
      #
      # Returns a +301 Moved Permanently+ with the +Location+ header set.
      #
      # @param from [String] source URL pattern
      # @param to [String] target URL
      # @return [self]
      #
      # @example
      #   redirect '/old-path', '/new-path'
      def redirect(from_path, to_path)
        get from_path do
          redirect to(to_path), status: 301
        end
      end

      # Configure signed cookie sessions for this router.
      #
      # Wraps the router in +Rack::Session::Cookie+ middleware with HMAC signing.
      # Once enabled, route handlers can access the session via {#session}.
      #
      # @param secret [String, #call] the secret, at least 64 bytes, or a
      #   callable that returns it. A callable is called on each request, so it
      #   can read a component, which isn't built when the class loads:
      #
      #     session secret: -> { Sidereal.secrets.derive('session') }
      #
      #   See {LazySession}.
      # @param opts [Hash] additional options forwarded to +Rack::Session::Cookie+
      # @option opts [String] :key cookie name (default: +"rack.session"+)
      # @option opts [String] :path cookie path (default: +"/"+)
      # @option opts [Boolean] :httponly (default: +true+)
      # @option opts [Symbol] :same_site +:lax+, +:strict+, or +:none+ (default: +:lax+)
      # @option opts [Integer] :expire_after seconds until cookie expires
      # @return [void]
      #
      # @example
      #   class MyApp < Sidereal::Router
      #     session secret: ENV.fetch('SESSION_SECRET')
      #
      #     get '/login' do
      #       session[:user_id] = 42
      #       body 'logged in'
      #     end
      #
      #     get '/profile' do
      #       body "user: #{session[:user_id]}"
      #     end
      #   end
      def session(secret:, **opts)
        @session_options = { secret:, **opts }
        @app = nil
        self
      end

      # The options {.session} was called with, here or in a superclass, so
      # a subclass of a router with sessions has them too. +nil+ without.
      #
      # @return [Hash, nil]
      # @api private
      def session_options
        @session_options || (superclass.session_options if superclass.respond_to?(:session_options))
      end

      # Set the Rack app used by {.call}.
      #
      # @param a [#call] a Rack-compatible app
      # @api private
      def app=(a)
        @app = a
      end

      # The Rack app dispatched by {.call}: the {.router_app}, wrapped in the
      # {.session} middleware, if this router or a superclass has one.
      #
      # @return [#call]
      # @api private
      def app
        @app ||= with_session(router_app)
      end

      # The Rack app inside any middleware: {.route}.
      #
      # @return [#call]
      # @api private
      def router_app = method(:route)

      private def with_session(app)
        options = session_options
        return app unless options

        secret = options[:secret]
        rest = options.except(:secret)
        if secret.respond_to?(:call)
          LazySession.new(app, secret:, **rest)
        else
          Rack::Session::Cookie.new(app, secret:, **rest)
        end
      end

      # Register a route.
      #
      # @param verb [String] HTTP method ('POST', 'GET', etc)
      # @param path [String] URL pattern
      # @param handler [#call, nil] callable handler
      # @yield (see .get)
      # @yieldparam kwargs (see .get)
      # @return [self]
      # @raise [ArgumentError] if the router has no table for +verb+
      def add(verb, path, handler = nil, &h)
        handler ||= h
        node = routes.fetch(verb) do
          raise ArgumentError, "unsupported HTTP method #{verb.inspect}. Use one of #{routes.keys.join(', ')}"
        end
        segments = compile(path)
        merge_route!(node, segments, handler)
        self
      end

      # Rack-compatible call interface.
      #
      # Delegates to {.app}, which is either {.route} directly or
      # a middleware chain (e.g. +Rack::Session::Cookie+) wrapping it.
      #
      # @param env [Hash] Rack environment
      # @return [Array(Integer, Hash, Array)] Rack response triplet
      def call(env)
        app.call(env)
      end

      # Inner Rack endpoint that performs route matching.
      #
      # Wraps the env in a +Rack::Request+ and delegates to {#call}.
      # This is the default {.app} and the target that middleware wraps.
      #
      # @param env [Hash] Rack environment
      # @return [Array(Integer, Hash, Array)] Rack response triplet
      # @api private
      def route(env)
        req = Rack::Request.new(env)
        new(req).call
      end

      private

      # Compile a path pattern into an array of segment descriptors.
      #
      # Strips leading/trailing slashes and splits on +/+. Each segment
      # is either a plain String (static) or a {Param} (dynamic).
      # An empty string is appended as the leaf sentinel.
      #
      # @param path [String] route pattern (e.g. +/items/:id+)
      # @return [Array<String, Param>] segment descriptors ending with +""+
      private def compile(path)
        split_path(path).map do |segment|
          m = PARAM_EXP.match(segment)
          m ? Param.new(m[1].to_sym) : segment
        end << ''
      end

      # Insert a route into the trie.
      #
      # Static segments become hash keys on {Node} for O(1) lookup.
      # Dynamic segments ({Param}) are stored via {Node#param_name} and
      # {Node#param_child} for direct access. The empty-string leaf
      # sentinel (+""+ ) stores the handler.
      #
      # @example Resulting trie for +get '/items/:id'+
      #   Node{ "items" => Node{ param_name: :id, param_child: Node{ "" => handler } } }
      private def merge_route!(node, segments, handler)
        segments.each do |seg|
          case seg
          when Param
            node.param_name = seg.name
            node.param_child ||= Node.new
            node = node.param_child
          when ''
            node[seg] = handler
          else
            node[seg] ||= Node.new
            node = node[seg]
          end
        end
      end
    end

    BLANK_BODY = [].freeze
    DEFAULT_HEADERS = {
      'Content-Type' => 'text/html'
    }.freeze

    # @return [Rack::Request] the current request
    # @return [Rack::Response] the response being built
    attr_reader :request, :response, :script_name

    # @param request [Rack::Request]
    def initialize(request)
      @request = request
      # Snapshot SCRIPT_NAME so async SSE fibers see the correct prefix even after
      # Rack::URLMap's ensure block resets env['SCRIPT_NAME'] to '' once app.call returns.
      @script_name = request.script_name.to_s.freeze
      @response = Rack::Response.new(BLANK_BODY, 200, DEFAULT_HEADERS.dup)
    end

    private def before_route
    end

    # Returns the session hash for the current request.
    #
    # Only available when sessions are enabled via {.session} on the
    # router subclass. Raises if sessions are not configured.
    #
    # @return [Rack::Session::Abstract::SessionHash] session data
    # @raise [RuntimeError] if sessions are not enabled
    #
    # @example Reading and writing session data
    #   post '/login' do
    #     session[:user_id] = request.params['user_id']
    #     body 'ok'
    #   end
    #
    #   get '/whoami' do
    #     body "user: #{session[:user_id]}"
    #   end
    def session
      request.env['rack.session'] || raise('Sessions not configured. Use `session secret: "..."` in your Router subclass.')
    end

    # Dispatch the request to a matching route handler.
    #
    # Walks the trie for the request's HTTP method, matching each path
    # segment by exact hash lookup (static) or {Node#param_child}
    # fallback (dynamic). Returns +404+ if no route matches.
    #
    # A symbol-keyed hash containing both query-string parameters and
    # matched path parameters (with path parameters taking precedence on
    # key collision) is stored in +request.env['router.params']+.
    # Block handlers still receive only path parameters as keyword
    # arguments, so handler signatures like +do |id:|+ are unaffected.
    #
    # Runs {#before_route} (set via {.before}) before dispatching
    # to the handler. The before hook can call {#halt} to short-circuit.
    #
    # When the handler is a block, it is evaluated via +instance_exec+
    # in the router instance context with named params as keyword arguments.
    # Block handlers use {#body}, {#status}, and {#headers} to build
    # the response.
    #
    # When the handler is a lambda or any other callable, it receives
    # the +Rack::Request+, +Rack::Response+, and extracted params hash
    # via +#call+. Callable handlers can either mutate the +response+
    # object or return a raw Rack triplet (+[status, headers, body]+).
    #
    # @return [Array(Integer, Hash, Array)] Rack response triplet
    def call
      node = self.class.routes[request.request_method]
      return not_found unless node

      segments = self.class.split_path(request.path_info)
      path_params = nil

      segments.each do |segment|
        child = node[segment]
        unless child
          return not_found unless node.param_child

          child = node.param_child
          (path_params ||= {})[node.param_name] = Rack::Utils.unescape_path(segment).force_encoding(Encoding::UTF_8)
        end
        node = child
        return not_found unless node.is_a?(Node)
      end

      handler = node['']
      return not_found unless handler

      catch :halt do
        path_params ||= EMPTY_PARAMS
        params = merge_query_params(path_params)
        request.env['router.params'] = params
        before_route

        ret = if handler.is_a?(Proc) && !handler.lambda?
          instance_exec(**path_params, &handler)
        else
          handler.call(request, response, params)
        end

        case ret
        in [Integer, Hash, Object]
          ret
        in Rack::Response
          ret.finish
        else
          response.finish
        end
      end
    end

    EMPTY_PARAMS = {}.freeze

    private_constant :EMPTY_PARAMS

    private

    def merge_query_params(path_params)
      query = request.params
      return path_params if query.empty?

      query.transform_keys(&:to_sym).merge!(path_params)
    end

    # A new response each time, so middleware can add headers to it.
    def not_found
      [404, { 'content-type' => 'text/html' }, ['Resource not found']]
    end

    # Immediately stop request processing and return a response.
    #
    # Sets status, headers, and/or body on the current {#response},
    # then throws +:halt+ to unwind the handler stack.
    #
    # @overload halt(status)
    #   @param status [Integer] HTTP status code
    # @overload halt(status, body)
    #   @param status [Integer] HTTP status code
    #   @param body [String, #each, #call] response body
    # @overload halt(status, headers)
    #   @param status [Integer] HTTP status code
    #   @param headers [Hash] response headers
    # @overload halt(status, headers, body)
    #   @param status [Integer] HTTP status code
    #   @param headers [Hash] response headers
    #   @param body [String, #each, #call] response body
    #
    # @example
    #   halt 422
    #   halt 200, 'hello'
    #   halt 301, 'Location' => '/new-path'
    def halt(*args)
      case args
      in [Integer => st]
        status st
      in [Integer => st, Hash => h]
        status st
        headers h
      in [Integer => st, Object => b]
        status st
        body b
      in [Integer => st, Hash => h, Object => b]
        status st
        headers h
        body b
      end

      throw :halt, response.finish
    end

    # Set the HTTP status code on the response.
    #
    # @param st [Integer, Symbol] status code or Rack symbol (e.g. +:ok+, +:not_found+)
    def status(st)
      response.status = Rack::Utils.status_code(st)
    end

    # Set the response body.
    #
    # @param b [String, #each, #call] response body
    # @raise [ArgumentError] if +b+ is not a supported type
    def body(b)
      bd = case b
           when String
             [b]
           when Iterable, Callable
             b
           else
             raise ArgumentError, "response body must be a String, Array, #call() or #each interface, but got #{b.inspect}"
           end

      response.body = bd
    end

    # Add headers to the response.
    #
    # @param h [Hash{String => String}] headers to add
    def headers(h)
      h.each do |k, v|
        response.add_header k, v
      end
    end

    # Redirect to the given location.
    #
    # Halts processing and returns a redirect response.
    #
    # @param location [String] target URL
    # @param status [Integer] HTTP status code (default: 301)
    def redirect(location, status: 301)
      halt status, 'Location' => location
    end

    DISPOSITIONS = %i[inline attachment].freeze
    # Characters a +filename*+ parameter percent-encodes: all but RFC 8187's
    # attr-char.
    NOT_ATTR_CHAR = /[^A-Za-z0-9!#$&+\-.^_`|~]/
    private_constant :DISPOSITIONS, :NOT_ATTR_CHAR

    # Respond with the file at +path+, as Rack::Files serves it, and halt. It's
    # streamed from disk, not read into memory: its body answers +to_path+,
    # which servers such as Falcon send straight from the file. It answers a
    # byte range with a 206, as PDF viewers and video players ask for, and
    # +If-Modified-Since+ with a 304. A missing file is a 404.
    #
    #   get '/files/:id' do |id:|
    #     upload = Upload.find(id)
    #     send_file upload.path, filename: upload.name, cache_control: 'private, max-age=3600'
    #   end
    #
    # @param path [String, Pathname] the file
    # @param filename [String, nil] the name the browser shows, or saves it as.
    #   Any characters are fine: it's sent as an ASCII fallback and as UTF-8.
    # @param disposition [:inline, :attachment] whether the browser shows the
    #   file or downloads it. Sent with +filename+, or on its own for
    #   +:attachment+
    # @param type [String, nil] its content type, instead of the one its
    #   extension gives (+application/octet-stream+ for an unknown one)
    # @param cache_control [String, nil] a +cache-control+ header
    # @return [void] it halts
    # @raise [ArgumentError] for an unknown +disposition+
    def send_file(path, filename: nil, disposition: :inline, type: nil, cache_control: nil)
      raise ArgumentError, "disposition must be one of #{DISPOSITIONS.join(', ')}" unless DISPOSITIONS.include?(disposition)

      path = path.to_s
      halt 404, 'Not found' unless File.file?(path)

      st, file_headers, file_body = Rack::Files.new(File.dirname(path), {}, 'application/octet-stream').serving(request, path)
      if type && file_headers['content-type'] && !file_headers['content-type'].start_with?('multipart/')
        file_headers['content-type'] = type
      end
      # The browser must not guess another type than the one sent, ex. run an
      # uploaded HTML file as a page.
      file_headers['x-content-type-options'] = 'nosniff'
      file_headers['cache-control'] = cache_control if cache_control
      if filename || disposition == :attachment
        file_headers['content-disposition'] = [disposition, *(content_disposition_filename(filename) if filename)].join('; ')
      end

      # Set, not added: #headers appends, which would keep the default text/html.
      file_headers.each { |name, value| response.set_header(name, value) }
      halt st, file_body
    end

    # +filename="..."+ with an ASCII fallback, and +filename*=+ with the name
    # in UTF-8 for browsers that read it, as RFC 6266 describes.
    def content_disposition_filename(filename)
      fallback = filename.encode('US-ASCII', invalid: :replace, undef: :replace, replace: '_').gsub(/[^\w.\- ]/, '_')
      encoded = filename.encode('UTF-8').b.gsub(NOT_ATTR_CHAR) { |c| format('%%%02X', c.ord) }
      %(filename="#{fallback}"; filename*=UTF-8''#{encoded})
    end
  end
end
