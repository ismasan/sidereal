# frozen_string_literal: true

require 'uri'
require 'rack/utils'
require_relative 'base_component'
require_relative 'form_fields'

module Sidereal
  module Components
    # The form that changes the filters of the page rendering it (see
    # {Page.query_schema}), filled in with the current ones. It posts to the
    # page's stream, which renders the page again with the new filters.
    #
    # A query replaces all the page's filters, so submitting a form that leaves
    # one out clears it.
    #
    # It's a +GET+ form for the page, so without JavaScript, or on a page that
    # takes no live updates, submitting it loads the page with the new filters.
    #
    # A page patched in while someone types would put back the value they last
    # sent. So the form's fields, and their errors, stay as the browser has them,
    # except when the page is patched because another form changed the filters.
    # That isn't possible with a +<textarea>+, so there's no helper for one.
    #
    # Rendered via the +query+ helper in {BaseComponent}.
    #
    # @example Filter as the user types
    #   query on: 'input' do |f|
    #     f.text_field :q
    #     f.select_field :sort, %w[name price]
    #   end
    #
    # @example Send sooner, for a page that's quick to load
    #   query on: 'input', debounce: 100 do |f|
    #     f.text_field :q
    #   end
    class Query < BaseComponent
      include FormFields

      # The default +debounce+, in milliseconds.
      DEBOUNCE = 250

      # The local signals a page's layout sets for its query forms: the URL to
      # post to, and the number of the last query sent. Local ones, which
      # start with +_+, aren't sent to the server.
      URL_SIGNAL = '_query_url'
      SEQUENCE_SIGNAL = '_query_sequence'

      # Makes what each field has now its default. Datastar only changes a field
      # whose new default differs, so a page rendered with these filters
      # leaves alone what's typed after they're sent.
      KEEP_SENT = '[...el.elements].forEach((f) => f.name && (f.defaultValue = f.value, f.defaultChecked = f.checked, ' \
                  '[...(f.options ?? [])].forEach((o) => { o.defaultSelected = o.selected })))'

      # @param attrs [Hash] form attributes; the following keys are consumed and
      #   the rest are passed through to the +<form>+ element:
      # @option attrs [String, Array<String>] :on DOM event(s) that send the
      #   filters, besides +submit+. +input+ waits for a pause in typing
      # @option attrs [Integer] :debounce (250) how long that pause is, in
      #   milliseconds. +0+ sends the filters on every +input+ event
      # @option attrs [#to_s] :key ('query') discriminator for the id prefix, for
      #   each of several query forms on a page
      def initialize(attrs = {})
        @on = ['submit', *attrs[:on]].uniq
        @key = attrs[:key] || 'query'
        @debounce = Integer(attrs.fetch(:debounce, DEBOUNCE))
        @attrs = attrs.except(:on, :key, :debounce)
      end

      def view_template
        url = context.url(@page_class.path_for(@params).split('?').first)
        fixed = form_values.except(*@page_class.query_class.filter_names.map(&:to_s), *@page_class.path_segments.map(&:to_s))

        form(**@attrs, action: url, method: 'get', data: { **@attrs.fetch(:data, {}), 'indicator-fetching' => true, **listeners }) do
          URI.decode_www_form(Rack::Utils.build_nested_query(fixed)).each do |name, value|
            input(type: 'hidden', name:, value:)
          end

          yield
        end
      end

      private

      def before_template
        super
        page = Sidereal::Page.rendering_page
        @page_class = page&.class
        unless @page_class&.query_class
          raise ArgumentError, "a query form needs a page with filters to render it, but got #{@page_class.inspect}"
        end

        # A page a route renders itself has the request's params.
        @params = page.current_query&.params || @page_class.parse_params(params).value
        @cid = LocalID.new([@page_class.query_class.type, @key].map { |part| sanitize_id(part) }.join('-'))
        @changed_elsewhere = ![nil, @cid.to_s].include?(page.current_query&.form)
      end

      def listeners
        headers = "{'#{Sidereal::Query::FORM_HEADER}': '#{@cid}', '#{Sidereal::Query::SEQUENCE_HEADER}': ++$#{SEQUENCE_SIGNAL}}"
        send_query = "(#{KEEP_SENT}, @post($#{URL_SIGNAL}, {contentType: 'form', headers: #{headers}}))"
        @on.to_h do |event|
          case event.to_s
          when 'submit' then ['on:submit', "$#{URL_SIGNAL} ? #{send_query} : el.submit()"]
          when 'input' then ["on:input#{"__debounce.#{@debounce}ms" if @debounce.positive?}", "$#{URL_SIGNAL} && #{send_query}"]
          else ["on:#{event}", "$#{URL_SIGNAL} && #{send_query}"]
          end
        end
      end

      def input_name(name)
        filters = @page_class.query_class.filter_names
        return name.to_s if filters.include?(name.to_sym)

        raise ArgumentError, "#{name.inspect} isn't a filter of #{@page_class.inspect}. Its filters: #{filters.join(', ')}"
      end

      def preserve(attribute) = @changed_elsewhere ? {} : { data_preserve_attr: attribute }

      def preserve_errors = @changed_elsewhere ? {} : { data_ignore_morph: true }

      # An optional filter has no value when its box is unchecked, as before the
      # form was first sent. A required one would get its default instead.
      def sends_unchecked?(name)
        @page_class.query_schema._schema.to_h.keys.none? { |key| key.to_sym == name.to_sym && key.optional? }
      end

      def payload_value(name) = @params[name.to_sym]

      def form_values = @form_values ||= @page_class.encode_params(@params)
    end
  end
end
