#!/usr/bin/ruby
# Runs the test groups CI selected for a PR on this Mac, from a clean checkout of the exact commit
# its newest CI run tests, and records each full pass on that commit. CI's required check accepts the
# record for a job that got no Mac from GitHub and, for the policy checks and the iOS tests, skips the job
# if the record is there before it starts. The code runs as you, so PRs from forks are refused.
#
# --x86sim runs the iOS tests on Linux instead, on a booted x86Sim iPhone (https://github.com/x86sim/x86sim).
require 'fileutils'
require 'tmpdir'
require_relative 'local-run'

class RecordLocalPass
  include LocalRun

  USAGE = 'Usage: record-local-pass.rb PR [mac|policy|ios]... [--simulator UDID [--simulator-set PATH] | --x86sim DEVICE]'.freeze

  def initialize(arguments)
    @groups = []
    until arguments.empty?
      case argument = arguments.shift
      when '--simulator' then @simulator = arguments.shift || abort(USAGE)
      when '--simulator-set' then @simulator_set = arguments.shift || abort(USAGE)
      when '--x86sim' then @x86sim = arguments.shift || abort(USAGE)
      when *LostMacJobs::RECORDS.keys then @groups << argument
      when /\A[1-9]\d*\z/ then @number ? abort(USAGE) : @number = argument
      else abort USAGE
      end
    end
    abort USAGE unless @number && (@simulator || !@simulator_set) && !(@x86sim && @simulator)
    return unless @x86sim

    abort 'x86Sim runs only the iOS tests.' unless (@groups - ['ios']).empty?
    @groups = ['ios']
  end

  def run
    ENV['GITHUB_REPOSITORY'] ||= capture('git', '-C', __dir__, 'remote', 'get-url', 'origin')[%r{github\.com[:/](.+?)(?:\.git)?\z}, 1]
    @owner = LostMacJobs.api('').fetch('owner').fetch('id')
    refuse 'Only the owner of the repository can record a pass that counts.' unless
      Integer(capture(gh, 'api', 'user', '--jq', '.id')) == @owner

    find_run
    require_merge
    @xcode = @x86sim ? select_x86sim : select_xcode(here('show', "#{@commit}:.github/actions/xcode/action.yml"))
    choose_groups
    if @groups.empty?
      puts 'Nothing to record: every selected job passed or has a local pass.'
      return rerun_gate
    end

    require_lease if @groups.include?('ios')
    @groups.each { |group| require_no_other_result(group) }
    test
    rerun_gate
  end

  private

  def find_run
    pull = LostMacJobs.api("pulls/#{@number}")
    head = pull.fetch('head')
    refuse "PR #{@number} is not open." unless pull.fetch('state') == 'open'
    refuse "PR #{@number} comes from a fork, and its code would run as you." unless
      head['repo'] && head['repo'].fetch('full_name') == LostMacJobs.repository

    branch = URI.encode_www_form_component(head.fetch('ref'))
    @run = LostMacJobs.api("actions/workflows/ci.yml/runs?event=pull_request&branch=#{branch}&per_page=50")
                      .fetch('workflow_runs').select do |entry|
      entry.fetch('head_sha') == head.fetch('sha') &&
        entry.dig('head_repository', 'full_name') == LostMacJobs.repository
    end.max_by { |entry| entry.fetch('id') }
    refuse "CI has not started for the newest commit of PR #{@number}." unless @run

    # A later attempt keeps the run's commit, and lists the job again without its annotations.
    selections = LostMacJobs.jobs(@run.fetch('id'), 1).select { |job| job.fetch('name') == LostMacJobs::SELECT }
    named = selections.flat_map { |job| LostMacJobs.api("check-runs/#{job.fetch('id')}/annotations?per_page=100") }
                      .select { |note| note['title'] == 'Tested commit' }.map { |note| note.fetch('message') }
    match = named.length == 1 &&
            named.first.match(/\Acommit=(\h{40}) mac=(true|false) mac_tests=(true|false) ios=(true|false)\z/)
    refuse 'This CI run does not name its commit yet. Let Select PR checks finish, or push again.' unless match

    @commit = match[1]
    @head = head.fetch('sha')
    @base = pull.fetch('base').fetch('ref')
    @selected = LostMacJobs.groups(*match.captures.drop(1))
  end

  # The CI run only claims which commit it tests, and that commit's code will run as you. So prove it is
  # nothing but the merge of the PR's head into its current base branch before checking it out.
  def require_merge
    branch = @base.split('/').map { |part| URI.encode_www_form_component(part).gsub('+', '%20') }.join('/')
    tip = LostMacJobs.api("git/ref/heads/#{branch}").fetch('object').fetch('sha')
    here('fetch', '--quiet', '--no-tags', '--no-write-fetch-head', 'origin', @commit, @head, tip)
    parents = here('rev-parse', "#{@commit}^@").split
    refuse "#{@commit} does not merge the newest commit of PR #{@number}." unless parents.length == 2 && parents.last == @head
    refuse "#{@commit} does not merge into #{@base}. Push again." unless
      system('git', '-C', __dir__, 'merge-base', '--is-ancestor', parents.first, tip)

    merged, status = Open3.capture2('git', '-C', __dir__, 'merge-tree', '--write-tree', parents.first, @head)
    refuse "#{@commit} holds more than the merge of PR #{@number}." unless
      status.success? && merged.strip == here('rev-parse', "#{@commit}^{tree}")
  end

  def here(*arguments)
    capture('git', '-C', __dir__, *arguments)
  end

  def require_no_other_result(group)
    LostMacJobs.asking do
      attempt = LostMacJobs.api("actions/runs/#{@run.fetch('id')}").fetch('run_attempt')
      LostMacJobs.require_no_other_result(@run.fetch('id'), attempt, @selected.key(group))
    end
  end

  def choose_groups
    unknown = @groups - @selected.values
    refuse "CI did not select #{unknown.join(', ')} for this PR." unless unknown.empty?
    return unless @groups.empty?

    listed = LostMacJobs.jobs(@run.fetch('id'), @run.fetch('run_attempt'))
    @groups = @selected.reject do |name, group|
      listed.any? { |job| job.fetch('name') == name && job['conclusion'] == 'success' } ||
        LostMacJobs.local_pass(@commit, group, @owner)
    end.values
  end

  def test
    @work = Dir.mktmpdir('snip-snap-local-pass-', File.realpath(@x86sim ? '/var/tmp' : '/tmp'))
    @source = File.join(@work, 'source')
    remote = here('remote', 'get-url', 'origin')
    capture('git', 'init', '--quiet', @source)
    git('remote', 'add', 'origin', remote)
    git('fetch', '--quiet', '--no-tags', '--depth', '1', 'origin', @commit)
    git('checkout', '--quiet', '--detach', @commit)

    @groups.each do |group|
      passed = test_group(group)
      # GitHub may have run the job meanwhile.
      require_no_other_result(group)
      record(group, 'success', passed)
    end
    FileUtils.rm_rf(@work)
  rescue LostMacJobs::Refused, LostMacJobs::Unanswered
    if @work
      FileUtils.rm_rf(derived_data)
      warn "The log and any failure evidence are in #{@work}."
    end
    raise
  ensure
    empty_user_folders
  end

  def git(*arguments)
    capture('git', '-C', @source, *arguments)
  end

  # Returns what passed, for the record.
  def test_group(group)
    log = File.join(@work, "#{group}.log")
    command = @x86sim ? ['./scripts/test-ios-x86sim.sh'] : ['./scripts/test.sh', "--#{group}-only"]
    puts "Running #{command.join(' ')} on #{@commit}. Log: #{log}"
    child = Process.spawn(test_environment(group), *command,
                          chdir: @source, in: File::NULL, out: log, err: %i[child out], unsetenv_others: true)
    stopped = false
    previous = %w[INT TERM].map do |signal|
      [signal, trap(signal) do
        stopped = true
        Process.kill('TERM', child)
      end]
    end
    _, status = Process.wait2(child)
    previous.each { |signal, handler| trap(signal, handler) }
    refuse "The #{group} run was stopped." if stopped || status.signaled?
    if tests_failed?(group, log, status)
      record(group, 'failure', 'The tests failed.')
      refuse "The #{group} tests failed."
    end
    refuse "The #{group} run ended before its tests did (#{status.exitstatus})." unless status.success?
    refuse 'The checkout changed while it was tested.' unless
      git('rev-parse', 'HEAD') == @commit && git('status', '--porcelain').empty?

    full_pass(group, log)
  end

  # Only a test that ran and failed says anything about the commit; a failed build or boot may not.
  # Swift Testing starts its lines with a symbol that depends on the fonts installed.
  def tests_failed?(group, log, status)
    return true if File.readlines(log, encoding: 'UTF-8').any? { |line| line.scrub.start_with?('Policy checks failed', 'iOS bundle check: ') }
    package = package_lines(log)
    return true if package.any? do |line|
      line.match?(/Executed \d+ tests?, with (?:\d+ tests? skipped and )?[1-9]\d* failures?| Test run with \d+ tests? .*failed after |exited with unexpected signal code/i)
    end
    # A test process that exits by itself ends the run without a result.
    return true if !status.success? && package.grep(/ Test run started\./).length > package.grep(/ Test run with \d+ tests? /).length

    Dir.glob(File.join(derived_data, group, 'Logs/Test/*.xcresult')).any? { |bundle| result(bundle, 'summary').fetch('failedTests').positive? }
  end

  def record(group, state, result)
    description = "#{result} #{@xcode}."
    LostMacJobs.api("statuses/#{@commit}", '-f', "state=#{state}", '-f', "context=#{LostMacJobs::RECORDS.fetch(group)}",
                    '-f', "description=#{description}")
    puts "Recorded #{state} for #{group}: #{description}"
  end

  # Starts only the required check again, and only once it would pass.
  def rerun_gate
    id = @run.fetch('id')
    run = LostMacJobs.api("actions/runs/#{id}")
    gate = LostMacJobs.jobs(id, run.fetch('run_attempt')).find { |job| job.fetch('name') == LostMacJobs::GATE }
    # The check may have looked just before the record.
    while run.fetch('status') != 'completed' && gate && gate.fetch('status') != 'queued'
      sleep Float(ENV.fetch('SNIP_SNAP_RETRY_SECONDS', '5').split.first)
      run = LostMacJobs.api("actions/runs/#{id}")
    end
    return puts('CI is still running. Its required check will read the record if GitHub loses a Mac job.') unless run.fetch('status') == 'completed'
    return puts('CI already passed.') if run.fetch('conclusion') == 'success'

    replaced = 'A newer CI run or attempt replaced this one, so its check was left alone.'
    return puts(replaced) unless LostMacJobs.newest?(run)

    attempt = run.fetch('run_attempt')
    listed = LostMacJobs.jobs(id, attempt)
    # The check of a run that skipped its jobs, as a draft's does, can't change. The next run reads the record.
    return puts('Mark the PR ready for review, or run all of its CI jobs again, for CI to use the record.') if
      listed.any? { |job| @selected.key?(job.fetch('name')) && job.fetch('conclusion') == 'skipped' }

    @selected.each do |name, group|
      next if listed.find { |job| job.fetch('name') == name }.fetch('conclusion') == 'success'

      LostMacJobs.asking { LostMacJobs.replacement(id, attempt, name, group, @commit, @owner) }
    end
    gate = listed.find { |job| job.fetch('name') == LostMacJobs::GATE }
    # Again, because a rerun of an older run would cancel a newer one that started meanwhile.
    return puts(replaced) unless LostMacJobs.newest?(run)

    LostMacJobs.api("actions/jobs/#{gate.fetch('id')}/rerun", '--method', 'POST')
    puts "Started #{LostMacJobs::GATE} again."
  end
end

if $PROGRAM_NAME == __FILE__
  $stdout.sync = true
  begin
    RecordLocalPass.new(ARGV.dup).run
  rescue LostMacJobs::Refused, LostMacJobs::Unanswered, KeyError => error
    abort "error: #{error.message}"
  end
end
