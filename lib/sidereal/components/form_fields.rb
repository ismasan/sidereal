# frozen_string_literal: true

module Sidereal
  module Components
    # The field helpers of {Command} and {Query} forms. Each wraps its input in
    # a +.command-field+ div alongside an empty error +<span>+, whose ids
    # derive from the form's id prefix, +@cid+.
    #
    # A form that includes it answers {#input_name}, {#form_values} and
    # {#payload_value}.
    module FormFields
      # Immutable id builder. {#sub} appends a +-suffix+ segment, so a prefix
      # like +"todos_add_todo-cmd"+ grows into +"todos_add_todo-cmd-title"+ then
      # +"...-wrapper"+ / +"...-errors"+.
      LocalID = Data.define(:name) do
        # @return [String] the id
        def to_s = name

        # @param n [#to_s] the suffix segment to append
        # @return [LocalID] a new id with +-n+ appended
        def sub(n)
          self.class.new("#{name}-#{n}")
        end
      end

      # The +<span>+ that holds a field's validation errors. Rendered empty on
      # first paint (id +"<field_id>-errors"+) so the server can later target it
      # by id and stream error text into it over SSE.
      class ErrorMessages < Phlex::HTML
        # @param field_id [#to_s] the field's id prefix (errors id is derived from it)
        # @param errors [String, Array<String>] error message(s); joined with ", "
        # @param attrs [Hash] extra attributes for the +<span>+
        def initialize(field_id, errors = [], **attrs)
          @attrs = attrs
          @id = [field_id, 'errors'].join('-')
          @errors = Array(errors).join(', ')
        end

        def view_template
          span(id: @id, class: 'command-field__errors', **@attrs) { @errors }
        end
      end

      # A text input bound to the form's +name+ attribute, wrapped for error
      # streaming.
      #
      # @param name [Symbol, String] the attribute name
      # @param args [Hash] extra attributes merged onto the +<input>+; an
      #   explicit +:value+ wins over the attribute's own
      # @return [void]
      # @example
      #   f.text_field :title, placeholder: 'What needs doing?'
      def text_field(name, args = {})
        with_errors(name) do |id|
          input(value: form_value(name), **preserve('value'), **args.merge(id:, type: 'text', name: input_name(name)))
        end
      end

      # A number input bound to the form's +name+ attribute, wrapped for error
      # streaming.
      #
      # @param name [Symbol, String] the attribute name
      # @param args [Hash] extra attributes merged onto the +<input>+
      # @return [void]
      def number_field(name, args = {})
        with_errors(name) do |id|
          input(value: form_value(name), **preserve('value'), **args.merge(id:, type: 'number', name: input_name(name)))
        end
      end

      # A date input bound to the form's +name+ attribute, wrapped for error
      # streaming.
      #
      # The browser submits +YYYY-MM-DD+, which is the form the codec decodes
      # into a Date and the form it encodes one back to — so a +Types::Date+
      # attribute round-trips with no conversion of your own.
      #
      # @param name [Symbol, String] the attribute name
      # @param args [Hash] extra attributes merged onto the +<input>+
      # @return [void]
      def date_field(name, args = {})
        with_errors(name) do |id|
          input(value: form_value(name), **preserve('value'), **args.merge(id:, type: 'date', name: input_name(name)))
        end
      end

      # A +<select>+ bound to the form's +name+ attribute, wrapped for error
      # streaming.
      #
      # Each option is either a bare value, used as both its label and its
      # value, or a +[label, value]+ pair, so a Hash works too. Values are sent
      # as +#to_s+, and the option whose value matches the attribute's encoded
      # value is selected. For an optional attribute, add a blank option such
      # as +['Pick one', '']+.
      #
      # @param name [Symbol, String] the attribute name
      # @param options [Enumerable<Object, Array(Object, Object)>] the choices
      # @param args [Hash] extra attributes merged onto the +<select>+
      # @return [void]
      # @example
      #   f.select_field :size, [['Small', 's'], ['Large', 'l']]
      #   f.select_field :seats, [1, 2, 3]
      def select_field(name, options, args = {})
        current = form_value(name)

        with_errors(name) do |id|
          select(**args.merge(id:, name: input_name(name))) do
            options.each do |opt|
              label, value = opt.is_a?(Array) ? opt : [opt, opt]
              value = value.to_s
              option(value:, selected: value == current, **preserve('selected')) { label.to_s }
            end
          end
        end
      end

      # A checkbox bound to the form's +name+ attribute, wrapped for error
      # streaming.
      #
      # Two inputs share the name, because an unchecked box submits nothing at
      # all. Rack keeps the last value for a repeated key, so a checked box
      # sends +"1"+ and an unchecked one the hidden +"0"+ — the two strings
      # Plumb's Forms codec reads as +true+ and +false+.
      #
      # @param name [Symbol, String] the attribute name
      # @param args [Hash] extra attributes merged onto the +<input>+
      # @return [void]
      def check_box(name, args = {})
        with_errors(name) do |id|
          input(type: 'hidden', name: input_name(name), value: '0') if sends_unchecked?(name)
          input(
            checked: payload_value(name) == true,
            **preserve('checked'),
            **args.merge(id:, type: 'checkbox', value: '1', name: input_name(name))
          )
        end
      end

      # The id of the input a field helper renders for +name+, for a
      # +<label for>+ or an +aria-describedby+. Field helpers ignore an +:id+
      # you pass them, because the server streams validation errors back to
      # ids derived from this one.
      #
      # @param name [Symbol, String] the attribute name
      # @return [String]
      # @example
      #   label(for: f.field_id(:title)) { 'Title' }
      #   f.text_field :title
      def field_id(name) = @cid.sub(name).to_s

      private

      # Attributes that keep +attribute+ of an input as the browser has it when
      # the page is patched. None, unless the form says otherwise.
      #
      # @param attribute [String]
      # @return [Hash]
      def preserve(_attribute) = {}

      # {#preserve} for the error text of a field.
      #
      # @return [Hash]
      def preserve_errors = {}

      # Whether an unchecked {#check_box} sends +"0"+, rather than nothing.
      #
      # @param name [Symbol, String]
      # @return [Boolean]
      def sends_unchecked?(_name) = true

      # Make a value safe to embed in a DOM id by collapsing any char outside
      # +[A-Za-z0-9_-]+ to +_+ (so a dotted command type like
      # +"todos.add_todo"+ becomes +"todos_add_todo"+). The dotted type is left
      # intact in the +command[type]+ hidden field — only ids are sanitized.
      #
      # @param value [#to_s]
      # @return [String]
      def sanitize_id(value) = value.to_s.gsub(/[^A-Za-z0-9_-]/, '_')

      # Render a field inside its +.command-field+ wrapper, yielding the field
      # id and appending an empty {ErrorMessages} span. Produces the three
      # coordinated ids the SSE error path targets: +<cid>-<name>+ (input),
      # +<cid>-<name>-wrapper+ (div), +<cid>-<name>-errors+ (span).
      #
      # @param name [Symbol, String] the field name
      # @yieldparam id [String] the input's id
      # @return [void]
      def with_errors(name, &)
        #[cid]-[name]
        field_id = @cid.sub(name)

        # [cid]-[name]-wrapper
        div id: field_id.sub('wrapper').to_s, class: 'command-field', **preserve('class') do
          yield field_id.to_s
          #[cid]-[name]-errors
          render ErrorMessages.new(field_id, **preserve_errors)
        end
      end

      # The same value as the String the +value+ attribute carries, from the one
      # encode pass. An attribute that is unset — or whose value is in a
      # form the codec cannot render — is absent, so no +value+ is emitted at all,
      # which is what a blank field wants.
      #
      # @param name [Symbol, String] the attribute name
      # @return [String, nil]
      def form_value(name)
        form_values[name.to_s]
      end
    end
  end
end
