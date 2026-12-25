#!/usr/bin/env ruby
# frozen_string_literal: true
#
# Benchmark for the `sidereal.sse.compression` settings: the CPU time, bytes
# and memory each one costs, on renders of the todos example's list.
#
#   bundle exec ruby benchmark/sse_compression.rb
#
# Scenarios, for lists of several sizes:
#
#   stream   an open page. One compressor for the whole stream, so an update can
#            refer back to the previous ones. The first event is the whole list;
#            each update renders it again with a todo added or marked as done.
#   one-off  a `handle` response: a new compressor for a single render.
#
# Times are medians, of rounds that interleave the settings. Memory is the
# growth in RSS per open stream, in a fork per setting.

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
ENV['APP_ENV'] ||= 'production'

require 'stringio'
require 'securerandom'
require 'rack/mock_request'
require_relative '../examples/todos/app'

SETTINGS = {
  'none' => false,
  'gzip 6' => [:gzip],
  **[1, 3, 4, 5, 6, 7, 9, 11].to_h { |q| ["br #{q}", [[:br, { quality: q }]]] }
}.transform_values { |value| Datastar::CompressionConfig.build(value) }

# List size => updates per stream, rounds
SIZES = { 10 => [20, 7], 100 => [10, 5], 500 => [5, 3] }.freeze
STREAMS = 20 # open streams, to measure memory
WORDS = File.read(File.expand_path('../README.md', __dir__)).scan(/[a-z]{3,}/i).freeze
RANDOM = Random.new(42)
APP = TodoApp.new(Rack::Request.new(Rack::MockRequest.env_for('/')))

def todo = Todo.new(todo_id: SecureRandom.uuid, title: WORDS.sample(6, random: RANDOM).join(' '), done: false)

def event(todos)
  html = TodoPage::TodoList.new(todos).call(context: APP)
  "event: datastar-patch-elements\n#{html.lines(chomp: true).map { |l| "data: elements #{l}\n" }.join}\n"
end

def events(size, updates)
  todos = Array.new(size) { todo }
  [event(todos)] + Array.new(updates) do |i|
    i.even? ? todos << todo : todos.sample(random: RANDOM).done = true
    event(todos)
  end
end

def open_socket(setting, io)
  request = Rack::Request.new('HTTP_ACCEPT_ENCODING' => 'br, gzip')
  setting.negotiate(request).wrap_socket(io)
end

def cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID, :float_millisecond)

def timed
  start = cpu
  yield
  cpu - start
end

def median(values) = values.sort[values.size / 2]
def rss_kb = `ps -o rss= -p #{Process.pid}`.to_i

def memory_per_stream(setting, events)
  reader, writer = IO.pipe
  pid = fork do
    GC.start
    before = rss_kb
    sockets = Array.new(STREAMS) do
      open_socket(setting, File.open(File::NULL, 'wb')).tap { |s| events.first(3).each { |e| s << e } }
    end
    writer.puts((rss_kb - before) / sockets.size)
    writer.close
    exit!(0)
  end
  writer.close
  Process.wait(pid)
  reader.read.to_i
end

SIZES.each do |size, (updates, rounds)|
  events = events(size, updates)
  results = Hash.new { |h, k| h[k] = { first: [], update: [], one_off: [] } }

  rounds.times do
    SETTINGS.each do |name, setting|
      result = results[name]
      io = StringIO.new
      socket = open_socket(setting, io)
      result[:first] << timed { socket << events.first }
      result[:first_bytes] = io.string.bytesize
      events.drop(1).each { |e| result[:update] << timed { socket << e } }
      result[:update_bytes] = (io.string.bytesize - result[:first_bytes]) / updates
      socket.close
      result[:one_off] << timed { open_socket(setting, StringIO.new).tap { |s| s << events.last }.close }
    end
  end

  puts "\n#{size} todos, #{(events.first.bytesize / 1024.0).round(1)} KB per render"
  puts format('%-8s %12s %12s %12s %12s %12s %12s', '', 'first ms', 'first bytes', 'update ms', 'update bytes', 'one-off ms', 'KB/stream')
  results.each do |name, r|
    puts format('%-8s %12.3f %12d %12.3f %12d %12.3f %12d', name, median(r[:first]), r[:first_bytes],
                median(r[:update]), r[:update_bytes], median(r[:one_off]), memory_per_stream(SETTINGS[name], events))
  end
end
