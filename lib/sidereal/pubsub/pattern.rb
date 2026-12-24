# frozen_string_literal: true

module Sidereal
  module PubSub
    # NATS-style channel pattern matching, shared by every PubSub backend.
    #
    #   `*` matches exactly one non-empty segment
    #       ("donations.*" matches "donations.111" but not "donations.111.created")
    #   `>` matches one or more non-empty segments; must be the trailing token
    #       ("donations.>" matches "donations.111" and "donations.222.created")
    #
    # Neither matches a channel under {PRIVATE_PREFIXES}: only a subscription
    # to its exact name does.
    #
    # All methods are pure — call them as +Pattern.wildcard?(name)+ etc.
    module Pattern
      SEGMENT_SEPARATOR = '.'

      # Prefixes of the channels that carry what's meant for one browser
      # session, or one page stream.
      PRIVATE_PREFIXES = %w[sidereal.sessions sidereal.streams].freeze

      # Fails to match at the start of a private channel's name.
      NOT_PRIVATE = "(?!#{Regexp.union(PRIVATE_PREFIXES.map { |prefix| "#{prefix}#{SEGMENT_SEPARATOR}" }).source})"
      private_constant :NOT_PRIVATE

      # @param name [String]
      # @return [Boolean]
      def self.wildcard?(name)
        name.split(SEGMENT_SEPARATOR, -1).any? { |seg| seg == '*' || seg == '>' }
      end

      # Compile a subscription pattern into an anchored Regexp. With a
      # wildcard in it, it matches no channel under {PRIVATE_PREFIXES}.
      # @param pattern [String]
      # @return [Regexp]
      def self.compile(pattern)
        parts = pattern.split(SEGMENT_SEPARATOR).map do |seg|
          case seg
          when '*' then '[^.]+'
          when '>' then '.+'
          else Regexp.escape(seg)
          end
        end
        guard = wildcard?(pattern) ? NOT_PRIVATE : ''
        Regexp.new('\A' + guard + parts.join('\.') + '\z')
      end

      # @param pattern [String]
      # @raise [ArgumentError] for empty patterns, empty segments, or non-trailing `>`.
      def self.validate_subscription!(pattern)
        error = subscription_error(pattern)
        raise ArgumentError, error if error
      end

      # Why +pattern+ can't be subscribed to, or +nil+ when it can. The
      # rules {.validate_subscription!} and +Types::ChannelPattern+ enforce.
      #
      # @param pattern [String]
      # @return [String, nil]
      def self.subscription_error(pattern)
        return 'channel pattern must not be empty' if pattern.empty?

        segments = pattern.split(SEGMENT_SEPARATOR, -1)
        return "empty segment in channel pattern #{pattern.inspect}" if segments.any?(&:empty?)

        if segments[0...-1].include?('>')
          "`>` wildcard must be the last segment in #{pattern.inspect}"
        end
      end

      # @raise [ArgumentError] for empty names, empty segments, or any wildcard token.
      def self.validate_publish!(channel_name)
        raise ArgumentError, 'channel name must not be empty' if channel_name.empty?

        segments = channel_name.split(SEGMENT_SEPARATOR, -1)
        if segments.any?(&:empty?)
          raise ArgumentError, "empty segment in channel name #{channel_name.inspect}"
        end
        if segments.any? { |s| s == '*' || s == '>' }
          raise ArgumentError,
                "wildcards are not allowed when publishing: #{channel_name.inspect}"
        end
      end
    end
  end
end
