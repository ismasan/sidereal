# frozen_string_literal: true

require 'securerandom'
require 'tempfile'
require 'plumb'
require_relative 'pubsub/pattern'

module Sidereal
  module Types
    include Plumb::Types

    AutoUUID = UUID::V4.default { SecureRandom.uuid }

    # A channel pattern that can be subscribed to, as
    # {PubSub::Pattern.validate_subscription!} accepts: +*+ and a trailing +>+
    # are wildcards.
    ChannelPattern = String >> lambda { |result|
      error = PubSub::Pattern.subscription_error(result.value)
      error ? result.invalid(errors: error) : result
    }

    # A file uploaded through a multipart form, in the shape provided by Rack.
    # Declare a command attribute with it, refining it as any struct:
    #
    #   attribute :report, Sidereal::Types::UploadedFile.where(type: 'application/pdf')
    #
    # Both of Sidereal's formats carry it. A form posts the Rack upload Hash, which
    # decodes as it is. JSON has no file type, so a store or pub/sub frame carries
    # the file's bytes Base64-encoded, and decoding writes them to a new Tempfile.
    class UploadedFile < Data
      attribute :filename, String
      attribute :type, String
      attribute :name, String
      attribute :tempfile, ::Tempfile
      attribute :head, String
    end

    # The JSON form of an {UploadedFile}: its fields, with +tempfile+ replaced by
    # +data+, the file's bytes in strict Base64.
    class UploadedFileJSONEncoder < Plumb::Encoder[
      Plumb::Types::Hash[filename: String, type: String, name: String, head: String, data: String] => UploadedFile
    ]
      def encode(file)
        {
          filename: file.filename,
          type: file.type,
          name: file.name,
          head: file.head,
          data: [read(file.tempfile)].pack('m0')
        }
      end

      def decode(hash)
        tempfile = ::Tempfile.new(['sidereal-upload', File.extname(hash[:filename])], binmode: true)
        tempfile.write(hash[:data].unpack1('m0'))
        tempfile.rewind
        UploadedFile.new(
          filename: hash[:filename],
          type: hash[:type],
          name: hash[:name],
          head: hash[:head],
          tempfile:
        )
      end

      private

      # Reads the whole file and puts the handle back where it was, since the
      # handler that holds the upload may be partway through reading it.
      def read(io)
        pos = io.pos
        begin
          io.rewind
          io.read.b
        ensure
          io.pos = pos
        end
      end
    end

    # The +:max_size+ policy: an {UploadedFile} whose file size, in bytes, is
    # outside the limit is invalid. The limit is an Integer maximum, or a Range
    # of Integers for a minimum, a maximum or both:
    #
    #   attribute :avatar, Sidereal::Types::UploadedFile.max_size(2 * 1024 * 1024)
    #   attribute :scan, Sidereal::Types::UploadedFile.max_size(1024..(5 * 1024 * 1024))
    #   attribute :photo, Sidereal::Types::UploadedFile.max_size(10_000..)
    #
    # It reads the file's size from disk, not its contents.
    module MaxSizePolicy
      UNITS = %w[bytes KB MB GB].freeze

      def self.call(type, limit)
        range = to_range(limit)
        type.check(message(range)) { |file| range === file.tempfile.size }
      end

      def self.for_type = UploadedFile
      def self.helper = true

      def self.to_range(limit)
        case limit
        in ::Integer if limit.positive?
          0..limit
        in ::Range if valid_range?(limit)
          limit
        else
          raise ::ArgumentError,
                "max_size must be a positive Integer or a non-empty Range of Integers, in bytes, but got #{limit.inspect}"
        end
      end

      def self.valid_range?(range)
        bounds = [range.begin, range.end].compact
        return false if bounds.empty?
        return false unless bounds.all? { |b| b.is_a?(::Integer) && !b.negative? }

        range.begin.nil? || range.end.nil? || !range.none?
      end

      def self.message(range)
        min = range.begin
        max = range.end
        if min.nil? || min.zero?
          range.exclude_end? ? "must be less than #{format_bytes(max)}" : "must be at most #{format_bytes(max)}"
        elsif max.nil?
          "must be at least #{format_bytes(min)}"
        elsif range.exclude_end?
          "must be at least #{format_bytes(min)} and less than #{format_bytes(max)}"
        else
          "must be between #{format_bytes(min)} and #{format_bytes(max)}"
        end
      end

      # 2097152 => "2 MB", 1536 => "1.5 KB"
      def self.format_bytes(bytes)
        exp = 0
        size = bytes.to_f
        while size >= 1024 && exp < UNITS.size - 1
          size /= 1024
          exp += 1
        end
        return "#{bytes} bytes" if exp.zero?

        "#{size.round(1).to_s.delete_suffix('.0')} #{UNITS[exp]}"
      end
      private_class_method :to_range, :valid_range?, :message, :format_bytes
    end

    Plumb.policy :max_size, MaxSizePolicy

    # Registered as this file loads, before any message type is defined, because
    # each codec works out its encoders and pass-through types on its first compile.
    #
    # Forms passes the Tempfile Rack hands over through unchanged. The rewriter
    # recurses into the struct, and the Tempfile is the only field it can't decode.
    Plumb::Codec::Forms.noop(::Tempfile)
    Plumb::Codec::JSON.encoder(UploadedFileJSONEncoder)

    # A payload's JSON Schema describes the upload's file as binary content, the
    # way OpenAPI describes a file.
    Plumb::JSONSchemaVisitor.on(::Tempfile) do |_node, props|
      props.merge('type' => 'string', 'format' => 'binary')
    end
  end
end
