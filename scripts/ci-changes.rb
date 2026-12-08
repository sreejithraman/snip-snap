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

  def self.fetched_current?(source, ref)
    git('fetch', '--quiet', '--no-tags', 'origin', ref)
    current?(source, 'FETCH_HEAD')
  end

  def self.report_stale(source, ref)
    name = ref.delete_prefix('refs/heads/')
    observed = git('rev-parse', 'FETCH_HEAD').strip
    if ENV['GITHUB_STEP_SUMMARY']
      File.write(ENV['GITHUB_STEP_SUMMARY'], <<~SUMMARY, mode: 'a')
        ### Beta candidate stopped

        A newer commit replaced this candidate's release inputs. Dispatch Beta candidate on `#{name}` instead of rerunning this run.

        - Candidate: `#{source}`
        - Observed `#{name}`: `#{observed}`
      SUMMARY
    end
    warn "::error::This candidate is no longer current. Dispatch Beta candidate on #{name} instead."
    false
  end

  # Candidates queue instead of cancelling each other, so an older one stops itself
  # once a newer commit replaces its release inputs, before or while its tests run.
  def self.candidate(source, ref, command, interval)
    return report_stale(source, ref) unless fetched_current?(source, ref)
    return true if command.empty?

    pid = Process.spawn(*command, pgroup: true)
    waiter = Process.detach(pid)
    %w[INT TERM].each { |signal| trap(signal) { stop(pid, signal) } }
    until waiter.join(interval)
      begin
        next if fetched_current?(source, ref)
      rescue StandardError => error
        warn "Could not recheck the candidate; tests continue: #{error.message}"
        next
      end
      stop(pid, 'TERM')
      stop(pid, 'KILL') unless waiter.join(30)
      return report_stale(source, ref)
    end
    waiter.value.success?
  end

  def self.stop(pid, signal)
    Process.kill(signal, -pid)
  rescue Errno::ESRCH
    nil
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
      exit(CIChanges.candidate(base, head, command, interval) ? 0 : 1)
    else
      raise usage
    end
  rescue StandardError => error
    warn error.message
    exit 1
  end
end
