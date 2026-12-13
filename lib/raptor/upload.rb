# rbs_inline: enabled
# frozen_string_literal: true

require "stringio"
require "tempfile"

require "atomic-ruby/atom"
require "atomic-ruby/atomic_condition_variable"

module Raptor
  # Owns receive buffers in the main Ractor, including work awaiting dispatch.
  class Uploads
    # @rbs @threshold: Integer?
    # @rbs @buffers: Atom

    # @rbs (Integer? threshold) -> void
    def initialize(threshold)
      @threshold = threshold
      @buffers = Atom.new({})
    end

    # @rbs (Integer key) -> Upload?
    def fetch(key)
      existing = @buffers.value&.[](key)
      return existing if existing

      candidate = Upload.new(@threshold)
      buffers = @buffers.swap { |current| current && (current.key?(key) ? current : current.merge(key => candidate)) }
      buffers && buffers[key]
    end

    # @rbs (Integer key) -> void
    def discard(key)
      Thread.handle_interrupt(Exception => :never) do
        buffer = nil
        @buffers.swap do |current|
          buffer = current && current[key]
          current && current.reject { |id, _| id == key }
        end
        buffer&.cancel
      end
    end

    # @rbs () -> void
    def cancel
      Thread.handle_interrupt(Exception => :never) do
        buffers = nil
        @buffers.swap do |current|
          buffers = current
          nil
        end
        buffers&.each_value(&:cancel)
      end
    end
  end

  # A lease keeps cancellation from closing an IO during a blocking write.
  # Cancellation never waits for disk I/O on the selector thread.
  class Upload
    # @rbs @threshold: Integer?
    # @rbs @state: Atom
    # @rbs @available: AtomicConditionVariable
    # @rbs @io: (StringIO | Tempfile)?

    # @rbs (Integer? threshold) -> void
    def initialize(threshold)
      @threshold = threshold
      @state = Atom.new(:idle)
      @available = AtomicConditionVariable.new
      @io = StringIO.new.set_encoding(Encoding::ASCII_8BIT)
    end

    # @rbs (String bytes) -> bool?
    def append(bytes)
      with_io do
        if @threshold && @io.is_a?(StringIO) && @io.size + bytes.bytesize > @threshold
          file = Tempfile.new("raptor-body")
          begin
            file.binmode
            # Closing an idle buffer on the selector must not flush writes.
            file.sync = true
            file.write(@io.string)
            @io = file
          ensure
            file.close! unless @io.equal?(file)
          end
        end
        @io.write(bytes)
        true
      end
    end

    # The caller masks interrupts until it has installed its own IO cleanup.
    #
    # @rbs () -> (StringIO | Tempfile)?
    def take
      with_io do
        @io.rewind
        io = @io
        @io = nil
        io
      end
    end

    # @rbs () -> void
    def cancel
      Thread.handle_interrupt(Exception => :never) do
        previous = nil
        @state.swap do |state|
          previous = state
          state == :busy || state == :cancelled_busy ? :cancelled_busy : :cancelled
        end
        close if previous == :idle
        @available.broadcast
      end
    end

    private

    # @rbs () { () -> untyped } -> untyped
    def with_io
      acquired = false
      Thread.handle_interrupt(Exception => :never) do
        @available.wait do
          previous = nil
          @state.swap do |state|
            previous = state
            state == :idle ? :busy : state
          end
          acquired = previous == :idle
          acquired || previous == :cancelled
        end
        return unless acquired

        failed = true
        begin
          result = yield
          failed = false
          result
        ensure
          previous = nil
          @state.swap do |state|
            previous = state
            state == :cancelled_busy || failed || !@io ? :cancelled : :idle
          end
          close if previous == :cancelled_busy || failed
          @available.broadcast
        end
      end
    end

    # @rbs () -> void
    def close
      io = @io
      @io = nil
      io.close! if io.respond_to?(:close!)
    end
  end
end
