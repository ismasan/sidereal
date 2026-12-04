# frozen_string_literal: true

require 'spec_helper'
require 'json'
require 'rack/test'
require 'sourced/store/message_codec'

UploadedFileReport = Sidereal::Message.define('uploaded_file_spec.report') do
  attribute :title, Sidereal::Types::String
  attribute :report, Sidereal::Types::UploadedFile.where(type: 'application/pdf')
end

SmallUploadedFileReport = Sidereal::Message.define('uploaded_file_spec.small_report') do
  attribute :report, Sidereal::Types::UploadedFile.where(type: 'application/pdf').max_size(13)
end

RSpec.describe Sidereal::Types::UploadedFile do
  include Rack::Test::Methods

  # Not valid UTF-8, so a codec that treats the bytes as text breaks the round trip.
  let(:bytes) { "%PDF-1.7\n\xFF\xFE\x00\x01".b }

  let(:tempfile) do
    Tempfile.new(['report', '.pdf'], binmode: true).tap do |f|
      f.write(bytes)
      f.rewind
    end
  end

  # What Rack parses a multipart file field into.
  def rack_upload(type: 'application/pdf')
    {
      filename: 'report.pdf',
      type:,
      name: 'command[payload][report]',
      tempfile:,
      head: "Content-Disposition: form-data; name=\"command[payload][report]\"; filename=\"report.pdf\"\r\n"
    }
  end

  def report_message
    UploadedFileReport.new(payload: { title: 'Q3', report: described_class.new(rack_upload) })
  end

  describe 'JSON Schema' do
    it "describes the file as binary content" do
      schema = UploadedFileReport::Payload.to_json_schema

      expect(schema.dig('properties', 'report', 'properties', 'tempfile')).to eq('type' => 'string', 'format' => 'binary')
    end
  end

  describe 'from a form' do
    let(:test_app) { Class.new(Sidereal::App) { handle UploadedFileReport } }

    it 'decodes the Rack upload hash into an UploadedFile' do
      result = test_app.forms_codec.resolve('uploaded_file_spec.report', { title: 'Q3', report: rack_upload })

      expect(result).to be_valid
      expect(result.value.report).to be_a(described_class)
      expect(result.value.report.filename).to eq('report.pdf')
      expect(result.value.report.tempfile.read).to eq(bytes)
    end

    it "applies the attribute's own constraints" do
      result = test_app.forms_codec.resolve('uploaded_file_spec.report', { title: 'Q3', report: rack_upload(type: 'image/png') })

      expect(result).not_to be_valid
      expect(result.errors[:report]).to include('application/pdf')
    end

    it 'rejects a field that is not an upload' do
      result = test_app.forms_codec.resolve('uploaded_file_spec.report', { title: 'Q3', report: 'report.pdf' })

      expect(result).not_to be_valid
    end
  end

  describe 'the max_size policy' do
    let(:test_app) { Class.new(Sidereal::App) { handle SmallUploadedFileReport } }

    it 'accepts a file exactly the size of the limit' do
      result = test_app.forms_codec.resolve('uploaded_file_spec.small_report', { report: rack_upload })

      expect(result).to be_valid
    end

    it 'rejects a file larger than the limit' do
      tempfile.seek(0, IO::SEEK_END)
      tempfile.write('more bytes')
      tempfile.rewind
      result = test_app.forms_codec.resolve('uploaded_file_spec.small_report', { report: rack_upload })

      expect(result).not_to be_valid
      expect(result.errors[:report]).to eq('must be at most 13 bytes')
    end

    it 'gives the limit in the largest whole unit' do
      type = described_class.max_size(1536)
      tempfile.write('x' * 2000)
      tempfile.rewind

      expect(type.resolve(rack_upload).errors).to eq('must be at most 1.5 KB')
    end

    it 'can be applied with #policy too' do
      tempfile.seek(0, IO::SEEK_END)
      tempfile.write('more bytes')
      tempfile.rewind

      expect(described_class.policy(max_size: 13).resolve(rack_upload).errors).to eq('must be at most 13 bytes')
    end

    describe 'with a Range' do
      def upload_of(size)
        tempfile.truncate(0)
        tempfile.write('x' * size)
        tempfile.rewind
        rack_upload
      end

      it 'accepts a file within the range, bounds included' do
        type = described_class.max_size(1000..5000)

        expect(type.resolve(upload_of(1000))).to be_valid
        expect(type.resolve(upload_of(5000))).to be_valid
      end

      it 'rejects a file outside the range' do
        type = described_class.max_size(1024..2048)

        expect(type.resolve(upload_of(1023)).errors).to eq('must be between 1 KB and 2 KB')
        expect(type.resolve(upload_of(2049)).errors).to eq('must be between 1 KB and 2 KB')
      end

      it 'excludes the end of an exclusive range' do
        type = described_class.max_size(1024...2048)

        expect(type.resolve(upload_of(2048)).errors).to eq('must be at least 1 KB and less than 2 KB')
      end

      it 'takes a minimum only' do
        type = described_class.max_size(1024..)

        expect(type.resolve(upload_of(1023)).errors).to eq('must be at least 1 KB')
        expect(type.resolve(upload_of(100_000))).to be_valid
      end

      it 'takes a maximum only' do
        type = described_class.max_size(..1024)

        expect(type.resolve(upload_of(1025)).errors).to eq('must be at most 1 KB')
        expect(type.resolve(upload_of(0))).to be_valid
      end
    end

    it 'raises for a limit that is not a positive Integer or a non-empty Range of Integers' do
      ['1024', 0, 5000..1000, 10...10, 1.5..3, -1..10, nil..nil].each do |limit|
        expect { described_class.max_size(limit) }.to raise_error(ArgumentError, /max_size must be/), limit.inspect
      end
    end

    it 'only applies to uploaded files' do
      expect { Sidereal::Types::String.max_size(10) }.to raise_error(Plumb::Policies::UnknownPolicyError)
    end
  end

  describe 'rendering a form' do
    let(:test_app) { Class.new(Sidereal::App) { handle UploadedFileReport } }

    let(:context) do
      Class.new do
        def initialize(forms_codec) = @forms_codec = forms_codec
        def url(addr = nil, *) = addr.to_s
        attr_reader :forms_codec
      end.new(test_app.forms_codec)
    end

    it 'renders a file_field in a multipart form, with no value' do
      html = Sidereal::Components::Command
        .new(UploadedFileReport, enctype: 'multipart/form-data')
        .call(context:) { |f| f.file_field :report, accept: 'application/pdf' }

      expect(html).to include('enctype="multipart/form-data"')
      input = html[/<input[^>]*type="file"[^>]*>/]
      expect(input).to include('name="command[payload][report]"')
      expect(input).to include('accept="application/pdf"')
      expect(input).not_to include('value=')
      expect(html).to include('id="uploaded_file_spec_report-cmd-report-errors"')
    end

    it 'renders a form for a command that already holds an upload' do
      html = Sidereal::Components::Command
        .new(report_message, enctype: 'multipart/form-data')
        .call(context:) do |f|
          f.text_field :title
          f.file_field :report
        end

      expect(html).to include('value="Q3"')
      expect(html[/<input[^>]*type="file"[^>]*>/]).not_to include('value=')
    end
  end

  describe 'through POST /commands' do
    let(:handled) { [] }

    let(:test_app) do
      captured = handled
      Class.new(Sidereal::App) do
        handle UploadedFileReport do |cmd|
          captured << cmd
          status 200
        end
      end
    end

    def app = test_app

    def upload(content_type)
      Rack::Test::UploadedFile.new(tempfile.path, content_type, true, original_filename: 'report.pdf')
    end

    it 'hands the handler an UploadedFile built from the multipart request' do
      post '/commands', command: { type: 'uploaded_file_spec.report', payload: { title: 'Q3', report: upload('application/pdf') } }

      expect(last_response.status).to eq(200)
      file = handled.first.payload.report
      expect(file.filename).to eq('report.pdf')
      expect(file.type).to eq('application/pdf')
      expect(file.tempfile.read).to eq(bytes)
    end

    it 'does not handle an upload that fails its constraints' do
      post '/commands', command: { type: 'uploaded_file_spec.report', payload: { title: 'Q3', report: upload('image/png') } }

      expect(handled).to be_empty
    end
  end

  describe 'over JSON' do
    [Sidereal.message_codec.class, Sourced::Store::MessageCodec].each do |codec_class|
      context "with #{codec_class}" do
        let(:codec) { codec_class.new.compile! }

        it 'carries the file bytes as Base64 and decodes them into a new Tempfile' do
          wire = JSON.parse(JSON.dump(codec.encode(report_message)))
          expect(wire.dig('payload', 'report', 'data')).to eq([bytes].pack('m0'))

          file = codec.decode(wire).payload.report
          expect(file).to be_a(described_class)
          expect(file.tempfile).to be_a(Tempfile)
          expect(file.tempfile.path).not_to eq(tempfile.path)
          expect(file.tempfile.read).to eq(bytes)
          expect(file.filename).to eq('report.pdf')
        end

        it 'leaves the original file where it was being read' do
          tempfile.read(4)
          codec.encode(report_message)

          expect(tempfile.pos).to eq(4)
        end

        it "applies the attribute's own constraints when decoding" do
          wire = JSON.parse(JSON.dump(codec.encode(report_message)))
          wire['payload']['report']['type'] = 'image/png'

          expect { codec.decode(wire) }.to raise_error(Sourced::Message::Codec::DecodeError, /application\/pdf/)
        end
      end
    end
  end
end
