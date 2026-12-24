# frozen_string_literal: true

module Sidereal
  # A message holding a page's params, some of which the browser can change
  # after the page loads: its filters. {Page.query_schema} defines one for each
  # page that declares filters.
  #
  #   Search = Sidereal::Query.define('search') do
  #     attribute :shop_id, String
  #     filter? :q, String
  #   end
  #
  #   Search.filter_names # => [:q]
  class Query < Message
    # Metadata key {Filters#filter} marks an attribute's type with.
    FILTER_KEY = :_sidereal_filter

    # The most bytes a query's filters can take, urlencoded. The browser sends
    # them back in the URL its page's stream reconnects to.
    MAX_BYTES = 2048

    # Metadata keys of a query sent to a page's stream. See {Page::PageContext#run}.
    #
    # The id of the only {Page::Stream} the query is for.
    STREAM_KEY = :query_stream
    # An Integer that grows with each query a tab sends, to tell an older query
    # that arrives late.
    SEQUENCE_KEY = :query_sequence
    # The id prefix of the form that sent it, which its error elements' ids
    # start with.
    FORM_KEY = :query_form
    # +true+ when the app has already sent the browser the query's results, so
    # the stream only updates the filters it holds.
    RENDERED_KEY = :query_rendered

    # The request headers a form sends its {FORM_KEY} and {SEQUENCE_KEY} in.
    # They're not form fields, which could clash with a filter's name.
    FORM_HEADER = 'Sidereal-Query-Form'
    SEQUENCE_HEADER = 'Sidereal-Query-Sequence'

    # What a query's payload block has on top of +attribute+ and +attribute?+.
    module Filters
      # +filter :q, String+ is +attribute :q, String+, with its type marked as
      # a filter's. The mark stays with the type, wherever its field is copied to.
      #
      # @param name [Symbol, String]
      # @param type [Plumb::Composable, Class]
      def filter(name, type = Types::Any)
        attribute(name, Plumb::Composable.wrap(type).metadata(FILTER_KEY => true))
      end

      # {#filter} for an optional attribute, as +attribute?+ is to +attribute+.
      def filter?(name, type = Types::Any)
        attribute?(name, Plumb::Composable.wrap(type).metadata(FILTER_KEY => true))
      end
    end

    # Define a query type. See {Sourced::Message.define}.
    #
    # @param type_str [String]
    # @yield optional block to define payload attributes and {Filters filters}
    # @return [Class<Query>]
    def self.define(type_str, &payload_block)
      return super unless payload_block

      super(type_str) do
        extend Filters
        class_exec(&payload_block)
      end
    end

    # The schema a payload block declares, without defining a message type.
    #
    # @yield as {.define}'s
    # @return [Plumb::HashClass]
    def self.schema(&payload_block)
      Class.new(Payload) do
        extend Filters
        class_exec(&payload_block)
      end._schema
    end

    # The names of the filters in +schema+.
    #
    # @param schema [Plumb::HashClass]
    # @return [Array<Symbol>]
    def self.filters_in(schema)
      schema.to_h.filter_map { |key, type| key.to_sym if type.metadata[FILTER_KEY] }
    end

    # @return [Array<Symbol>] the payload attributes declared with {Filters#filter}
    def self.filter_names = filters_in(self::Payload._schema)
  end
end
