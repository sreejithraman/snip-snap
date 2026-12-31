#!/usr/bin/ruby
# GitHub sometimes gives a Mac job no machine and cancels it after about 15 minutes
# (actions/runner-images#15291). `gate` decides CI's required check. For a job without a machine, it
# accepts a pass that the repository's owner recorded with scripts/record-local-pass.rb. `recorded` finds
# the passes that are there before the jobs start, so that CI asks for no Mac. `restart` starts lost jobs
# again, once. `gate` and `restart` refuse whenever GitHub's record leaves any doubt.
require 'json'
require 'open3'
require 'uri'

module LostMacJobs
  LOST = 'The job was not acquired by Runner of type hosted even after multiple attempts'.freeze
  SELECT = 'Select PR checks'.freeze
  MAC = 'Mac and shared tests'.freeze
  IOS = 'iOS tests and bundle checks'.freeze
  GATE = 'Tests and iOS compile check'.freeze
  # The commit status that records a local pass of each scripts/test.sh group.
  RECORDS = { 'mac' => 'Local Mac tests', 'policy' => 'Local policy checks', 'ios' => 'Local iOS tests' }.freeze
  # The groups whose pass counts before GitHub is asked for a Mac. The Mac tests are not among them: a
  # local run leaves out the tests that need a key window.
  EARLY = %w[policy ios].freeze
  # Only a docs-only change skips the Mac job, which runs the policy checks for every other change;
  # any other selection without it is a selection bug.
  SELECTIONS = %w[true:true:true true:true:false true:false:true true:false:false false:false:false].freeze

  class Refused < StandardError; end
  # GitHub gave no usable answer, so ask again.
  class Unanswered < StandardError; end

  module_function

  def repository
    ENV.fetch('GITHUB_REPOSITORY')
  end

  def api(path, *options)
    output, _, status = Open3.capture3(ENV.fetch('SNIP_SNAP_GH', 'gh'), 'api', "repos/#{repository}/#{path}".chomp('/'), *options)
    raise Unanswered, "GitHub did not answer #{path.split('?').first}" unless status.success?

    output.strip.empty? ? {} : JSON.parse(output)
  rescue JSON::ParserError
    raise Unanswered, "GitHub's answer to #{path.split('?').first} could not be read"
  end

  # Runs the block again while GitHub has no usable answer. A new attempt's jobs can take seconds to appear.
  def asking
    delays = ENV.fetch('SNIP_SNAP_RETRY_SECONDS', '5 10 15 30').split.map(&:to_f)
    begin
      yield
    rescue Unanswered, KeyError, NoMethodError, TypeError => error
      delay = delays.shift
      raise Refused, "#{error.class == Unanswered ? error.message : "GitHub's answer was incomplete"}." unless delay

      sleep delay
      retry
    end
  end

  # The jobs of one attempt, or of every attempt.
  def jobs(run, attempt = nil)
    answer = api("actions/runs/#{run}/#{attempt ? "attempts/#{attempt}/jobs?" : 'jobs?filter=all&'}per_page=100")
    listed = answer.fetch('jobs')
    raise Unanswered, "The list of jobs in CI run #{run} is incomplete" unless answer.fetch('total_count') == listed.length

    listed
  end

  def machine?(job)
    !job.fetch('runner_name').to_s.empty? || job.fetch('steps') != []
  end

  # A job that a person or a newer run cancelled while it waited has no machine either. Only the
  # annotation tells them apart.
  def lost?(job)
    return false if machine?(job) || job.fetch('conclusion') != 'cancelled'

    messages = api("check-runs/#{Integer(job.fetch('id'))}/annotations?per_page=100").map { |note| note.fetch('message') }
    raise Unanswered, "GitHub does not say why #{job.fetch('name')} ended" if messages.empty?

    messages.all?(LOST)
  end

  # This job in every attempt of every CI run of the PR's head, runs started by hand included.
  def history(id, name)
    head = api("actions/runs/#{id}").fetch('head_sha')
    answer = api("actions/workflows/ci.yml/runs?head_sha=#{head}&per_page=100")
    runs = answer.fetch('workflow_runs').map { |run| run.fetch('id') }
    raise Unanswered, "GitHub's list of CI runs for #{head} is incomplete" unless
      answer.fetch('total_count') == runs.length && runs.include?(id)

    over = answer.fetch('workflow_runs').select { |run| run.fetch('status') == 'completed' }.map { |run| run.fetch('id') }
    listed = runs.flat_map { |run| jobs(run).map { |job| job.merge('run' => run, 'over' => over.include?(run)) } }
                 .select { |job| job.fetch('name') == name }
    [head, listed]
  end

  # GitHub's list of jobs can lag behind a run that is over.
  def lagging?(job)
    job.fetch('over') && job.fetch('conclusion').nil?
  end

  # A local pass may never hide what GitHub found. So on a machine, this job may only have passed. A new
  # push starts afresh.
  def require_no_other_result(id, attempt, name, ended: false)
    head, listed = history(id, name)
    current = listed.find { |job| job.fetch('run') == id && job.fetch('run_attempt') == attempt }
    raise Unanswered, "GitHub does not list #{name} in this attempt yet" unless current

    results = listed.select { |job| machine?(job) }.map { |job| job.fetch('conclusion') }.uniq - ['success']
    raise Refused, "#{name} ran on GitHub for #{head} and did not pass. Fix it and push." if results.any?
    raise Unanswered, "#{name} is still running on GitHub" unless results.empty?
    raise Unanswered, "GitHub does not list how #{name} ended yet" if
      listed.any? { |job| lagging?(job) } || (ended && current.fetch('conclusion').nil?)
  end

  # The owner's newest record for exactly this commit, if it is a pass. Anyone who can push, and some
  # workflows, can also write a status, so only the owner's user ID counts.
  def local_pass(commit, group, owner)
    statuses = api("commits/#{commit}/statuses?per_page=100", '--paginate', '--slurp').flatten(1)
    newest = statuses.select do |status|
      creator = status.fetch('creator')
      status.fetch('context').casecmp?(RECORDS.fetch(group)) && creator && creator.fetch('type') == 'User' && creator.fetch('id') == owner
    end.max_by { |status| status.fetch('id') }
    newest if newest && newest.fetch('state') == 'success'
  end

  # What each selected job ran, keyed by job name.
  def groups(mac, mac_tests, ios)
    raise Refused, 'The selection of checks is not valid.' unless SELECTIONS.include?([mac, mac_tests, ios].join(':'))

    { MAC => (mac_tests == 'true' ? 'mac' : 'policy' if mac == 'true'), IOS => ('ios' if ios == 'true') }.compact
  end

  def replacement(run, attempt, name, group, commit, owner)
    # CI already has this job's result, so GitHub must list it.
    require_no_other_result(run, attempt, name, ended: true)
    local_pass(commit, group, owner) ||
      raise(Refused, "#{name} did not run on GitHub, and there is no local pass for #{commit}. " \
                     'On your own Mac, run scripts/record-local-pass.rb with the PR number.')
  end

  # Whether the required check would take the owner's pass for this job, so that it need not start. Where
  # GitHub has another result, only GitHub can settle it.
  def early?(run, name, group, commit, owner)
    return false unless ENV['GITHUB_EVENT_NAME'] == 'pull_request' && EARLY.include?(group)

    asking do
      local_pass(commit, group, owner) &&
        history(run, name).last.all? { |job| !lagging?(job) && (!machine?(job) || job.fetch('conclusion') == 'success') }
    end
  end

  # Only skips a request for a Mac. The required check reads the record again, and decides.
  def recorded
    selected = groups(*ENV.values_at('MAC_REQUIRED', 'MAC_TESTS_REQUIRED', 'IOS_REQUIRED'))
    run, owner = %w[GITHUB_RUN_ID GITHUB_REPOSITORY_OWNER_ID].map { |name| Integer(ENV.fetch(name)) }
    { 'mac' => MAC, 'ios' => IOS }.each do |output, name|
      found = early?(run, name, selected[name], ENV.fetch('GITHUB_SHA'), owner)
      puts "#{name}: the owner's own machine already passed this commit." if found
      File.write(ENV.fetch('GITHUB_OUTPUT'), "#{output}_recorded=#{found ? true : false}\n", mode: 'a')
    rescue Refused => error
      puts "#{error.message} #{name} runs on GitHub."
      File.write(ENV.fetch('GITHUB_OUTPUT'), "#{output}_recorded=false\n", mode: 'a')
    end
  end

  # The selected jobs that did not pass, and their groups. Refuses results that no local pass can replace.
  def missing(results)
    raise Refused, 'Select PR checks did not pass.' unless results['CHANGES_RESULT'] == 'success'

    selected = groups(*results.values_at('MAC_REQUIRED', 'MAC_TESTS_REQUIRED', 'IOS_REQUIRED'))
    ended = { MAC => results['MAC_RESULT'], IOS => results['IOS_RESULT'] }
    raise Refused, 'A check that was not selected did not skip.' unless
      ended.all? { |name, result| selected.key?(name) || result == 'skipped' }
    early = { MAC => results['MAC_RECORDED'], IOS => results['IOS_RECORDED'] }
    raise Refused, 'The Mac and iOS tests did not run. Drafts skip them; mark the PR ready for review.' if
      selected.any? { |name, group| ended[name] == 'skipped' && !(early[name] == 'true' && EARLY.include?(group)) }

    selected.reject { |name, _| ended[name] == 'success' }
  end

  def gate
    unpassed = missing(ENV.to_h)
    skipped = { MAC => ENV['MAC_RESULT'], IOS => ENV['IOS_RESULT'] }.select { |_, result| result == 'skipped' }
    run, attempt, owner = %w[GITHUB_RUN_ID GITHUB_RUN_ATTEMPT GITHUB_REPOSITORY_OWNER_ID].map { |name| Integer(ENV.fetch(name)) }
    records = unpassed.map do |name, group|
      [name, asking { replacement(run, attempt, name, group, ENV.fetch('GITHUB_SHA'), owner) }]
    end
    records.each do |name, record|
      early = skipped.key?(name)
      note = "#{early ? 'GitHub was not asked for a Mac.' : 'GitHub gave this job no Mac.'} The owner's own machine ran " \
             "the same test group on the same commit: #{record.fetch('description')} Recorded #{record.fetch('created_at')}."
      title = early ? "#{name} ran on the owner's machine" : "#{name} did not run on GitHub"
      puts "::#{early ? 'notice' : 'warning'} title=#{title}::#{note}"
      File.write(ENV.fetch('GITHUB_STEP_SUMMARY'), "### #{title}\n\n#{note}\n", mode: 'a')
    end
  end

  # Re-running an older run cancels the newer one, so act only on the branch's newest.
  def newest?(run)
    branch = URI.encode_www_form_component(run.fetch('head_branch'))
    runs = api("actions/workflows/ci.yml/runs?event=pull_request&branch=#{branch}&per_page=50").fetch('workflow_runs')
    newest = runs.select { |entry| entry.dig('head_repository', 'full_name') == run.fetch('head_repository').fetch('full_name') }
                 .max_by { |entry| entry.fetch('id') }
    newest && newest.values_at('id', 'run_attempt', 'status') == [run.fetch('id'), run.fetch('run_attempt'), 'completed']
  end

  # Why this run should be left alone, or nil if its lost jobs should start again.
  def restart_refusal(run)
    return 'it is not a failed pull request run' unless run.values_at('event', 'conclusion') == %w[pull_request failure]
    return 'it was already restarted' unless run.fetch('run_attempt') == 1

    all = jobs(run.fetch('id'), 1)
    missing = all.select { |entry| [MAC, IOS].include?(entry.fetch('name')) && !machine?(entry) && entry.fetch('conclusion') == 'cancelled' }
    others = all.reject { |entry| missing.include?(entry) || entry.fetch('name') == GATE }
    return 'every job got a machine' if missing.empty?
    return 'another job failed' unless others.all? { |entry| %w[success skipped].include?(entry.fetch('conclusion')) }
    return 'a job was cancelled for another reason' unless missing.all? { |entry| lost?(entry) }
    return 'a newer run replaced it' unless newest?(run)

    owner = run.fetch('head_repository').fetch('owner').fetch('login')
    head = URI.encode_www_form_component("#{owner}:#{run.fetch('head_branch')}")
    ready = api("pulls?state=open&head=#{head}").any? do |pull|
      !pull.fetch('draft') && pull.fetch('head').fetch('sha') == run.fetch('head_sha')
    end
    'its PR is closed, a draft, or has newer commits' unless ready
  end

  def restart(id)
    refusal = asking { restart_refusal(api("actions/runs/#{id}")) }
    if refusal
      puts "Not restarted: #{refusal}."
      return
    end
    begin
      api("actions/runs/#{id}/rerun-failed-jobs", '--method', 'POST')
    rescue Unanswered
      # Someone may have started them by hand since the check above.
      raise Refused, 'GitHub did not restart the jobs.' unless asking { api("actions/runs/#{id}").fetch('run_attempt') } > 1
    end
    puts 'Started the jobs that never got a Mac again.'
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    case ARGV
    when ['gate'] then LostMacJobs.gate
    when ['recorded'] then LostMacJobs.recorded
    when ['restart'] then LostMacJobs.restart(Integer(ENV.fetch('RUN_ID')))
    else abort 'Usage: lost-mac-jobs.rb gate | recorded | restart'
    end
  rescue LostMacJobs::Refused, KeyError, ArgumentError, TypeError => error
    puts "::error::#{error.message}"
    exit 1
  end
end
