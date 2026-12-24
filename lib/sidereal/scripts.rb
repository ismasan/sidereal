# frozen_string_literal: true

require 'json'

module Sidereal
  # JavaScript the framework sends to pages, through Datastar's +execute_script+.
  module Scripts
    # A function of a sessionStorage +key+ that reloads the page, at most once
    # every 10 seconds per tab for that key, so a reload that doesn't fix
    # what caused it can't loop. Where sessionStorage is unavailable, as some
    # browsers' privacy settings make it, it doesn't reload, since nothing
    # would stop such a loop.
    THROTTLED_RELOAD = <<~JS.gsub(/\s*\n\s*/, ' ').strip
      ((key) => {
        const now = Date.now();
        try {
          if (now - Number(sessionStorage.getItem(key) || 0) <= 10000) return;
          sessionStorage.setItem(key, String(now));
        } catch (_) { return; }
        location.reload();
      })
    JS

    # A function of a form's id prefix and an object of messages by field. It
    # sets each field's error text and its wrapper's +errors+ class, or clears
    # both for a blank message. It skips fields the form didn't render.
    FIELD_ERRORS = <<~JS.gsub(/\s*\n\s*/, ' ').strip
      ((form, errors) => {
        for (const [field, message] of Object.entries(errors)) {
          const text = document.getElementById(`${form}-${field}-errors`);
          if (text) text.textContent = message;
          document.getElementById(`${form}-${field}-wrapper`)?.classList.toggle('errors', message !== '');
        }
      })
    JS

    # A script that shows +errors+ in a form, and clears its other +fields+'.
    #
    # @param form [#to_s] the form's id prefix
    # @param fields [Array<Symbol>] the names of all its fields
    # @param errors [Hash{Symbol => String, Array<String>}] messages by field
    # @return [String]
    def self.field_errors(form, fields, errors = {})
      messages = errors.to_h { |field, error| [field.to_sym, Array(error).join(', ')] }
      call(FIELD_ERRORS, form.to_s.scrub, fields.to_h { |field| [field, ''] }.merge(messages))
    end

    # Functions of a path on this origin. Prepending the origin keeps a path
    # that starts with +//+ from naming another host.
    REPLACE_URL = "((path) => history.replaceState(history.state, '', location.origin + path + location.hash))"
    NAVIGATE = '((path) => location.replace(location.origin + path))'

    # A script that calls +function+ with +args+ as JSON. Every +<+ is escaped,
    # so an argument can't close the +<script>+ tag it's sent in.
    #
    # @param function [String] a JavaScript function expression
    # @param args [Array<Object>]
    # @return [String]
    def self.call(function, *args)
      "#{function}(#{args.map { |arg| JSON.generate(arg, script_safe: true).gsub('<', '\u003c') }.join(', ')})"
    end
  end
end
