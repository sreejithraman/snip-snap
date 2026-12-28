#!/usr/bin/ruby
# GitHub sometimes gives a Mac job no machine and cancels it after about 15 minutes
# (actions/runner-images#15291). `gate` decides CI's required check, and accepts a pass that the
# repository's owner recorded with scripts/record-local-pass.rb in place of such a job. `restart`
# starts such jobs again, once. Both refuse whenever GitHub's record leaves any doubt.
require 'json'
require 'open3'
require 'uri'

module LostMacJobs
  LOST = 'The job was not acquired by Runner of type hosted even after multiple attempts'.freeze
  SUPERSEDED = 'Canceling since a higher priority waiting request for '.freeze
  SELECT = 'Select PR checks'.freeze
  MAC = 'Mac and shared tests'.freeze
  IOS = 'iOS tests and bundle checks'.freeze
  GATE = 'Tests and iOS compile check'.freeze
  # The commit status that records a local pass of each scripts/test.sh group.
  RECORDS = { 'mac' => 'Local Mac tests', 'policy' => 'Local policy checks', 'ios' => 'Local iOS tests' }.freeze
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

  def jobs(run, attempt)
    answer = api("actions/runs/#{run}/attempts/#{attempt}/jobs?per_page=100")
    listed = answer.fetch('jobs')
    raise Unanswered, "Attempt #{attempt}'s list of jobs is incomplete" unless answer.fetch('total_count') == listed.length

    listed
  end

  def job(run, attempt, name)
    found = jobs(run, attempt).select { |job| job.fetch('name') == name }
    raise Unanswered, "Attempt #{attempt} lists #{found.length} jobs named #{name}" unless found.length == 1

    found.first
  end

  def machineless?(job)
    job.fetch('conclusion') == 'cancelled' && job.fetch('runner_name').to_s.empty? && job.fetch('steps') == []
  end

  # A job that a person or a newer run cancelled while it waited has no machine either. Only the
  # annotation tells them apart.
  def lost?(job)
    return false unless machineless?(job)

    messages = api("check-runs/#{Integer(job.fetch('id'))}/annotations?per_page=100").map { |note| note.fetch('message') }
    raise Unanswered, "GitHub does not say why #{job.fetch('name')} ended" if messages.empty?

    messages.all?(LOST)
  end

  # The jobs that really ended, from one job's listings in the order of their attempts. An attempt that
  # does not repeat a job lists it again with its old end, but with a new ID, no annotations and, if it
  # never got a machine, a new start.
  def distinct(listings)
    listings.group_by do |job|
      job.fetch('completed_at') || raise(Unanswered, "GitHub does not say when #{job.fetch('name')} ended")
    end.values.map(&:first)
  end

  # Every attempt counts, so a job that once ran and failed is never replaced.
  def require_lost(run, attempts, name)
    found = (1..attempts).map { |attempt| job(run, attempt, name) }
    raise Unanswered, "#{name} has not ended" unless found.all? { |entry| entry.fetch('status') == 'completed' }

    return if found.all? { |entry| machineless?(entry) } && distinct(found).all? { |entry| lost?(entry) }

    raise Refused, "#{name} did not pass, and GitHub does not say that it never got a Mac in any attempt."
  end

  # A job that ran on a machine and did not pass, unless a newer run cancelled it.
  def failed?(job)
    conclusion = job.fetch('conclusion')
    return false if %w[success skipped].include?(conclusion) || machineless?(job)
    return true unless conclusion == 'cancelled'

    notes = api("check-runs/#{Integer(job.fetch('id'))}/annotations?per_page=100")
    notes.none? { |note| note.fetch('message').start_with?(SUPERSEDED) }
  end

  # Reopening a PR, or marking it ready, starts a new run on the same source. A failure in any run of
  # the PR's head counts until a new push.
  def require_never_failed(id, name)
    head = api("actions/runs/#{id}").fetch('head_sha')
    answer = api("actions/workflows/ci.yml/runs?event=pull_request&head_sha=#{head}&per_page=100")
    runs = answer.fetch('workflow_runs')
    raise Unanswered, "GitHub's list of CI runs for #{head} is incomplete" unless
      answer.fetch('total_count') == runs.length && runs.any? { |run| run.fetch('id') == id }

    runs.each do |run|
      raise Unanswered, "Another CI run for #{head} has not ended" unless run.fetch('id') == id || run.fetch('status') == 'completed'

      ended = (1..run.fetch('run_attempt')).flat_map { |attempt| jobs(run.fetch('id'), attempt) }
                                           .select { |job| job.fetch('name') == name && job.fetch('status') == 'completed' }
      raise Refused, "#{name} ran on GitHub for #{head} and did not pass. Fix it and push." if distinct(ended).any? { |job| failed?(job) }
    end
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

  def replacement(run, attempts, name, group, commit, owner)
    require_lost(run, attempts, name)
    require_never_failed(run, name)
    local_pass(commit, group, owner) ||
      raise(Refused, "GitHub never gave #{name} a Mac, and there is no local pass for #{commit}. " \
                     'On your own Mac, run scripts/record-local-pass.rb with the PR number.')
  end

  # The selected jobs that did not pass, and their groups. Refuses results that no local pass can replace.
  def missing(results)
    raise Refused, 'Select PR checks did not pass.' unless results['CHANGES_RESULT'] == 'success'

    selected = groups(*results.values_at('MAC_REQUIRED', 'MAC_TESTS_REQUIRED', 'IOS_REQUIRED'))
    ended = { MAC => results['MAC_RESULT'], IOS => results['IOS_RESULT'] }
    raise Refused, 'A check that was not selected did not skip.' unless
      ended.all? { |name, result| selected.key?(name) || result == 'skipped' }
    raise Refused, 'The Mac and iOS tests did not run. Drafts skip them; mark the PR ready for review.' if
      selected.any? { |name, _| ended[name] == 'skipped' }

    selected.reject { |name, _| ended[name] == 'success' }
  end

  def gate
    unpassed = missing(ENV.to_h)
    run, attempts, owner = %w[GITHUB_RUN_ID GITHUB_RUN_ATTEMPT GITHUB_REPOSITORY_OWNER_ID].map { |name| Integer(ENV.fetch(name)) }
    records = unpassed.map do |name, group|
      [name, asking { replacement(run, attempts, name, group, ENV.fetch('GITHUB_SHA'), owner) }]
    end
    records.each do |name, record|
      note = "GitHub never gave this job a Mac. The owner's own Mac ran the same test group on the same commit: " \
             "#{record.fetch('description')} Recorded #{record.fetch('created_at')}."
      puts "::warning title=#{name} did not run on GitHub::#{note}"
      File.write(ENV.fetch('GITHUB_STEP_SUMMARY'), "### #{name} did not run on GitHub\n\n#{note}\n", mode: 'a')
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
    missing = all.select { |entry| [MAC, IOS].include?(entry.fetch('name')) && machineless?(entry) }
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
    when ['restart'] then LostMacJobs.restart(Integer(ENV.fetch('RUN_ID')))
    else abort 'Usage: lost-mac-jobs.rb gate | restart'
    end
  rescue LostMacJobs::Refused, KeyError, ArgumentError, TypeError => error
    puts "::error::#{error.message}"
    exit 1
  end
end
