#!/usr/bin/ruby
require 'fileutils'

# A separate group contains only this invocation and children that inherit it.
class OwnedCommand
  # stop_signal asks the group to exit; grace is how long it gets before KILL. An owned command that
  # runs other owned commands needs a longer grace than theirs, so they can stop their own groups first.
  # SwiftPM cleans up its test processes, which run in groups of their own, only on INT.
  def initialize(timeout:, marker:, command:, grace: 2, stop_signal: 'TERM',
                 clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
    @timeout = timeout
    @grace = grace
    @stop_signal = stop_signal
    @marker = marker
    @command = command
    @clock = clock
    @cancelled = nil
    %w[INT TERM].each { |signal| Signal.trap(signal) { @cancelled = signal } }
  end

  def run
    started = monotonic_time
    @pid = Process.spawn(*@command, pgroup: true)
    File.write(@marker, "#{@pid}\n")
    result = nil
    loop do
      waited = Process.waitpid2(@pid, Process::WNOHANG)
      if waited
        @reaped = true
        result = @cancelled ? cancellation_status : (waited.last.exitstatus || 128 + waited.last.termsig)
        break
      end
      if @cancelled
        result = cancellation_status
        break
      end
      if @timeout.positive? && monotonic_time - started >= @timeout
        warn "Owned command timed out after #{@timeout}s; stopping its command group."
        result = 124
        break
      end
      sleep 0.05
    end
    result
  ensure
    if @pid
      stop_group
      Process.waitpid(@pid) unless @reaped
      FileUtils.rm_f(@marker)
    end
  end

  private

  def cancellation_status
    @cancelled == 'INT' ? 130 : 143
  end

  def monotonic_time
    @clock.call
  end

  def group_running?
    if !@reaped && Process.waitpid(@pid, Process::WNOHANG)
      @reaped = true
    end
    Process.kill(0, -@pid)
    true
  rescue Errno::ESRCH
    false
  rescue Errno::EPERM
    true
  end

  def signal_group(signal)
    Process.kill(signal, -@pid)
  rescue Errno::ESRCH, Errno::EPERM
    nil
  end

  def stop_group
    return unless group_running?

    signal_group(@stop_signal)
    deadline = monotonic_time + @grace
    sleep 0.05 while group_running? && monotonic_time < deadline
    signal_group('KILL') if group_running?
    unless @reaped
      Process.waitpid(@pid)
      @reaped = true
    end
    # Keep the slot marker while any owned process can still write build output.
    sleep 0.05 while group_running?
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    grace = 2.0
    stop_signal = 'TERM'
    while ARGV.first&.start_with?('--')
      case ARGV.shift
      when '--grace'
        grace = Float(ARGV.shift)
        raise ArgumentError unless grace.finite? && grace >= 0
      when '--signal'
        stop_signal = ARGV.shift
        raise ArgumentError unless %w[INT TERM].include?(stop_signal)
      else
        raise ArgumentError
      end
    end
    timeout = Float(ARGV.shift)
    marker = ARGV.shift
    raise ArgumentError unless timeout.finite? && timeout >= 0 && marker && !ARGV.empty?
    exit OwnedCommand.new(timeout: timeout, marker: marker, command: ARGV, grace: grace, stop_signal: stop_signal).run
  rescue ArgumentError, TypeError
    warn 'Usage: owned-command.rb [--grace SECONDS] [--signal INT|TERM] TIMEOUT_SECONDS MARKER COMMAND [ARGUMENT...] (0 disables timeout)'
    exit 2
  end
end
