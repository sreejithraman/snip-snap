require 'open3'
require 'yaml'

module CIChanges
  SHARED_MAC_PATHS = %w[
    SnipSnap/SnipListIconCatalog.swift
    SnipSnapTests/AppFeedbackTests.swift
  ].freeze

  def self.git(*args)
    output, status = Open3.capture2e('git', *args)
    raise "Could not inspect CI changes: #{output.strip}" unless status.success?
    output
  end

  def self.paths(base, head)
    merge_base = git('merge-base', base, head).strip
    git('diff', '--name-only', '--no-renames', '-z', merge_base, head, '--').split("\0")
  end

  def self.documentation?(path)
    path.start_with?('docs/') || (path.start_with?('.agents/') && path.end_with?('.md')) ||
      (!path.include?('/') && path.end_with?('.md')) ||
      %w[LICENSE appcast.xml].include?(path)
  end

  def self.pr_checks(base, head)
    changed = paths(base, head).reject { |path| documentation?(path) }
    mac_only = changed.all? do |path|
      next false if SHARED_MAC_PATHS.include?(path)
      path.start_with?('SnipSnap/', 'SnipSnapTests/') ||
        path.match?(%r{\AConfig/(?:Mac|Debug\.|Release\.)})
    end
    { 'mac' => !changed.empty?, 'ios' => !changed.empty? && !mac_only }
  end

  def self.current?(source, main)
    # Publishing metadata and docs may advance main without replacing its tested app inputs.
    return false unless git('merge-base', source, main).strip == git('rev-parse', source).strip
    workflow = YAML.load_file('.github/workflows/beta-candidate.yml')
    watched = workflow.fetch('on', workflow[true]).fetch('push').fetch('paths')
    changed = git('log', '--first-parent', '--format=%H', "#{source}..#{main}", '--',
                  *watched.map { |path| ":(glob)#{path}" })
    changed.empty?
  end

  # Runs git fetch for at most `limit` seconds, so a stalled network cannot hold a candidate.
  def self.fetched_current?(source, ref, limit)
    fetch = Process.spawn('git', 'fetch', '--quiet', '--no-tags', 'origin', ref, pgroup: true)
    waiter = Process.detach(fetch)
    unless waiter.join(limit)
      stop_group(fetch)
      raise "git fetch origin #{ref} did not finish within #{limit} seconds"
    end
    raise "git fetch origin #{ref} failed" unless waiter.value.success?
    current?(source, 'FETCH_HEAD')
  end

  def self.report_stale(source, ref)
    name = ref.delete_prefix('refs/heads/')
    observed = git('rev-parse', 'FETCH_HEAD').strip
    summary = ENV['GITHUB_STEP_SUMMARY'].to_s
    unless summary.empty?
      File.write(summary, <<~SUMMARY, mode: 'a')
        ### Beta candidate stopped

        A newer commit on `#{name}` replaced this candidate's release inputs, and that commit's own candidate tests it.

        - Candidate: `#{source}`
        - Observed `#{name}`: `#{observed}`
      SUMMARY
    end
    warn "::error::A newer commit on #{name} replaced this candidate."
    false
  end

  # Candidates never cancel each other, because GitHub may admit back-to-back pushes in either order.
  # An older candidate stops itself once a newer commit replaces its release inputs, before or while
  # its tests run. A recheck that fails or stalls leaves the tests running.
  def self.candidate(source, ref, command, interval)
    return report_stale(source, ref) unless fetched_current?(source, ref, 2 * interval)
    return true if command.empty?

    tests = Process.spawn(*command, pgroup: true)
    waiter = Process.detach(tests)
    until waiter.join(interval)
      begin
        next if fetched_current?(source, ref, 2 * interval)
      rescue StandardError => error
        warn "Could not recheck the candidate; tests continue: #{error.message}"
        next
      end
      stop_group(tests, [30, 10 * interval].min)
      return report_stale(source, ref)
    end
    waiter.value.success?
  end

  # Stops every process in the group, including descendants that outlive the group leader.
  # Waits at most `grace` seconds after KILL; the runner removes anything left at job end.
  def self.stop_group(leader, grace = 30)
    signal_group(leader, 'TERM')
    deadline = Time.now + grace
    sleep 0.1 while signal_group(leader, 0) && Time.now < deadline
    signal_group(leader, 'KILL')
    deadline = Time.now + grace
    sleep 0.05 while signal_group(leader, 0) && Time.now < deadline
  end

  def self.signal_group(leader, signal)
    Process.kill(signal, -leader)
    true
  # macOS answers EPERM, not ESRCH, while the group's last members await reaping.
  rescue Errno::ESRCH, Errno::EPERM
    false
  end
end

if $PROGRAM_NAME == __FILE__
  usage = 'Use pr BASE HEAD, current SOURCE MAIN, or candidate SOURCE REF [-- COMMAND...]'
  begin
    mode, base, head, separator, *command = ARGV
    case mode
    when 'pr'
      raise usage unless ARGV.length == 3
      CIChanges.pr_checks(base, head).each { |key, value| puts "#{key}=#{value}" }
    when 'current'
      raise usage unless ARGV.length == 3
      puts "current=#{CIChanges.current?(base, head)}"
    when 'candidate'
      raise usage unless ARGV.length == 3 || (separator == '--' && !command.empty?)
      interval = Float(ENV.fetch('SNIP_SNAP_CANDIDATE_POLL_SECONDS', '60'))
      raise 'SNIP_SNAP_CANDIDATE_POLL_SECONDS must be positive' unless interval.positive?
      exit(CIChanges.candidate(base, head, command, interval) ? 0 : 1)
    else
      raise usage
    end
  rescue StandardError => error
    warn error.message
    exit 1
  end
end
