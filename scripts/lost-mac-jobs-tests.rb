# Most of the time goes to starting processes, so run a few tests at once.
ENV['N'] ||= '4'
require 'minitest/autorun'
require 'fileutils'
require 'json'
require 'open3'
require 'tmpdir'
require 'yaml'

require_relative 'lost-mac-jobs'

# Runs the required check and the restart as CI does, against recorded GitHub answers.
class LostMacJobsTest < Minitest::Test
  parallelize_me!

  J = LostMacJobs
  SCRIPT = File.expand_path('lost-mac-jobs.rb', __dir__)
  REPOSITORY = 'example/app'.freeze
  OWNER = 42
  RUN = 900
  COMMIT = 'c' * 40
  HEAD = 'a' * 40
  SUPERSEDED = 'Canceling since a higher priority waiting request for ci-CI-refs/pull/7/merge exists'.freeze
  BY_HAND = 'The run was canceled by @someone.'.freeze

  FAKE_GH = <<~'RUBY'.freeze
    #!/usr/bin/ruby --disable-gems
    require 'json'
    here = File.dirname(__FILE__)
    path = ARGV.fetch(1).delete_prefix('repos/example/app/')
    File.open(File.join(here, 'calls'), 'a') { |file| file.puts(ARGV.drop(1).join(' ')) }
    answers = JSON.parse(File.read(File.join(here, 'answers.json')))
    key = ARGV.include?('POST') ? "POST #{path}" : path.split('?').first
    abort 'HTTP 502' unless answers.key?(key)
    puts JSON.generate(answers.fetch(key))
  RUBY

  def setup
    @root = Dir.mktmpdir('snip-snap-lost-jobs-')
    File.write(File.join(@root, 'gh'), FAKE_GH)
    File.chmod(0o755, File.join(@root, 'gh'))
    @notes = {}
    @answers = {}
    @listed = {}
    @next_id = 100
    attempt(1, mac: lost, ios: passed)
    statuses(COMMIT, status)
    ci_runs(run_record)
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def job(conclusion, runner:, steps: [{ 'name' => 'Run tests' }], notes: [])
    id = @next_id += 1
    @notes[id] = notes
    { 'id' => id, 'status' => 'completed', 'conclusion' => conclusion, 'runner_name' => runner, 'steps' => steps,
      'started_at' => "start #{id}", 'completed_at' => "end #{id}" }
  end

  # How GitHub lists a job in an attempt that did not repeat it: a new ID and no annotations, and a new
  # start and no runner if it never had one.
  def relisted(job)
    again = job.merge('id' => @next_id += 1)
    again.merge!('runner_name' => nil, 'started_at' => "start #{again.fetch('id')}") if job.fetch('runner_name').empty?
    @notes[again.fetch('id')] = []
    again
  end

  def passed
    job('success', runner: 'GitHub Actions 1')
  end

  def failed
    job('failure', runner: 'GitHub Actions 1', notes: ['Process completed with exit code 65.'])
  end

  def lost(notes: [J::LOST])
    job('cancelled', runner: '', steps: [], notes: notes)
  end

  def skipped
    job('skipped', runner: '', steps: [])
  end

  def recorded(selected, event: 'pull_request', draft: 'false')
    output = File.join(@root, 'output')
    FileUtils.rm_f(output)
    names = %w[MAC_REQUIRED MAC_TESTS_REQUIRED IOS_REQUIRED].zip(selected.split(':')).to_h
    text, status = script('recorded', names.merge('GITHUB_SHA' => COMMIT, 'GITHUB_EVENT_NAME' => event, 'DRAFT' => draft, 'GITHUB_RUN_ID' => RUN.to_s, 'GITHUB_REPOSITORY_OWNER_ID' => OWNER.to_s,
                                                  'GITHUB_OUTPUT' => output))
    assert status.success?, text
    File.readlines(output, chomp: true)
  end

  def attempt(number, mac:, ios:, gate: failed, run: RUN)
    jobs = { J::SELECT => passed, J::MAC => mac, J::IOS => ios, J::GATE => gate }
           .compact.map { |name, job| job.merge('name' => name) }
    @listed[run] = @listed.fetch(run, {}).merge(number => jobs.map { |job| job.merge('run_attempt' => number) })
    @answers["actions/runs/#{run}/attempts/#{number}/jobs"] = { 'total_count' => jobs.length, 'jobs' => jobs }
    every = @listed.fetch(run).values.flatten(1)
    @answers["actions/runs/#{run}/jobs"] = { 'total_count' => every.length, 'jobs' => every }
  end

  def status(state: 'success', context: 'Local Mac tests', creator: OWNER, type: 'User', id: 1)
    { 'id' => id, 'state' => state, 'context' => context, 'description' => '9 passed, 0 skipped.',
      'created_at' => '2026-01-01T00:00:00Z', 'creator' => { 'id' => creator, 'type' => type } }
  end

  # gh --slurp wraps each page in a list.
  def statuses(commit, *entries)
    @answers["commits/#{commit}/statuses"] = [entries]
  end

  def ci_runs(*runs)
    @answers["actions/runs/#{RUN}"] = runs.find { |run| run.fetch('id') == RUN }
    @answers['actions/workflows/ci.yml/runs'] = { 'total_count' => runs.length, 'workflow_runs' => runs }
  end

  def script(mode, environment)
    @notes.each { |id, notes| @answers["check-runs/#{id}/annotations"] ||= notes.map { |text| { 'message' => text } } }
    File.write(File.join(@root, 'answers.json'), JSON.generate(@answers))
    FileUtils.rm_f(File.join(@root, 'calls'))
    environment = { 'SNIP_SNAP_GH' => File.join(@root, 'gh'), 'SNIP_SNAP_RETRY_SECONDS' => '0 0',
                    'GITHUB_REPOSITORY' => REPOSITORY, 'GITHUB_STEP_SUMMARY' => File.join(@root, 'summary') }.merge(environment)
    Open3.capture2e(environment, '/usr/bin/ruby', SCRIPT, mode)
  end

  def calls
    path = File.join(@root, 'calls')
    File.exist?(path) ? File.readlines(path, chomp: true) : []
  end

  def gate(mac: 'cancelled', ios: 'success', selected: 'true:true:true', changes: 'success', attempts: 1,
           mac_recorded: 'false', ios_recorded: 'false')
    mac_required, mac_tests, ios_required = selected.split(':')
    script('gate', 'CHANGES_RESULT' => changes, 'MAC_REQUIRED' => mac_required, 'MAC_TESTS_REQUIRED' => mac_tests,
                   'IOS_REQUIRED' => ios_required, 'MAC_RESULT' => mac, 'IOS_RESULT' => ios, 'GITHUB_SHA' => COMMIT,
                   'GITHUB_RUN_ID' => RUN.to_s, 'GITHUB_RUN_ATTEMPT' => attempts.to_s, 'GITHUB_REPOSITORY_OWNER_ID' => OWNER.to_s,
                   'MAC_RECORDED' => mac_recorded, 'IOS_RECORDED' => ios_recorded)
  end

  def assert_accepted(result)
    assert result.last.success?, result.first
  end

  def assert_refused(result, reason)
    refute result.last.success?, result.first
    assert_includes result.first, reason
  end

  def test_passing_jobs_need_no_answer_from_github
    @answers.clear
    assert_accepted gate(mac: 'success')
    assert_accepted gate(mac: 'success', ios: 'skipped', selected: 'true:true:false')
    assert_accepted gate(mac: 'skipped', ios: 'skipped', selected: 'false:false:false')
    assert_empty calls
  end

  # Only a docs-only change skips the Mac job, and a missing selection fails.
  def test_every_selection_and_result_passes_only_when_each_selected_job_did
    names = %w[MAC_REQUIRED MAC_TESTS_REQUIRED IOS_REQUIRED CHANGES_RESULT MAC_RESULT IOS_RESULT]
    ['true', 'false', '', nil].repeated_permutation(3) do |mac_required, mac_tests, ios_required|
      ['success', 'failure', 'cancelled', 'skipped', nil].repeated_permutation(3) do |changes, mac, ios|
        values = [mac_required, mac_tests, ios_required, changes, mac, ios]
        passed = begin
          J.missing(names.zip(values).to_h).empty?
        rescue J::Refused
          false
        end
        consistent = mac_required == 'true' ? %w[true false].include?(mac_tests) : [mac_required, mac_tests, ios_required].all?('false')
        expected = changes == 'success' && consistent && %w[true false].include?(ios_required) &&
                   mac == (mac_required == 'true' ? 'success' : 'skipped') && ios == (ios_required == 'true' ? 'success' : 'skipped')
        assert_equal expected, passed, values.inspect
      end
    end
  end

  def test_invalid_selection_and_unselected_jobs_are_refused
    assert_refused gate(mac: 'success', changes: 'failure'), 'Select PR checks did not pass'
    assert_refused gate(mac: 'success', selected: 'false:true:true'), 'selection of checks is not valid'
    assert_refused gate(mac: 'success', selected: '::'), 'selection of checks is not valid'
    assert_refused gate(mac: 'success', ios: 'success', selected: 'true:true:false'), 'did not skip'
  end

  def test_a_draft_that_skipped_its_tests_is_refused
    assert_refused gate(mac: 'skipped', ios: 'skipped'), 'Drafts skip them'
    assert_refused gate(mac: 'success', ios: 'skipped'), 'Drafts skip them'
    assert_refused gate(mac: 'cancelled', ios: 'skipped'), 'Drafts skip them'
  end

  # The job was skipped because Select PR checks had already found the pass.
  def test_a_pass_recorded_before_the_job_started_replaces_it
    attempt(1, mac: passed, ios: skipped)
    statuses(COMMIT, status(context: 'Local iOS tests'))
    output, status = gate(mac: 'success', ios: 'skipped', ios_recorded: 'true')
    assert status.success?, output
    assert_includes output, '::notice title=iOS tests and bundle checks ran on the owner'
    statuses(COMMIT)
    assert_refused gate(mac: 'success', ios: 'skipped', ios_recorded: 'true'), 'no local pass'
    statuses(COMMIT, status(context: 'Local iOS tests', creator: 7))
    assert_refused gate(mac: 'success', ios: 'skipped', ios_recorded: 'true'), 'no local pass'
    # GitHub already found a failure in the same code.
    statuses(COMMIT, status(context: 'Local iOS tests'))
    attempt(1, mac: passed, ios: failed)
    attempt(2, mac: passed, ios: skipped)
    assert_refused gate(mac: 'success', ios: 'skipped', attempts: 2, ios_recorded: 'true'), 'did not pass'
  end

  # CI already has the job's result, but GitHub's list still shows it waiting.
  def test_a_result_that_github_does_not_list_yet_is_not_a_lost_job
    ci_runs(run_record(status: 'in_progress', conclusion: nil))
    waiting = lost.merge('status' => 'queued', 'conclusion' => nil)
    attempt(1, mac: waiting, ios: passed)
    assert_refused gate(mac: 'failure'), "GitHub does not list how #{J::MAC} ended yet"
  end

  def test_a_failure_in_a_run_started_by_hand_blocks_a_pass
    ci_runs(run_record, run_record.merge('id' => RUN + 1, 'event' => 'workflow_dispatch'))
    attempt(1, mac: failed, ios: passed, run: RUN + 1)
    assert_refused gate, 'did not pass'
    asked = calls.grep(%r{workflows/ci\.yml/runs})
    assert asked.any? && asked.all? { |call| call.include?("head_sha=#{HEAD}") && !call.include?('event=') }, asked.inspect
    # That run is over, but GitHub still lists its job as waiting.
    attempt(1, mac: lost.merge('status' => 'queued', 'conclusion' => nil), ios: passed, run: RUN + 1)
    assert_refused gate, "GitHub does not list how #{J::MAC} ended yet"
    # Another run that has only not started the job says nothing.
    ci_runs(run_record, run_record.merge('id' => RUN + 1, 'event' => 'workflow_dispatch', 'status' => 'queued', 'conclusion' => nil))
    assert_accepted gate
  end

  def test_a_mac_pass_recorded_before_the_job_started_must_be_for_the_selected_group
    attempt(1, mac: skipped, ios: passed)
    statuses(COMMIT, status)
    assert_accepted gate(mac: 'skipped', ios: 'success', mac_recorded: 'true')
    assert_refused gate(mac: 'skipped', ios: 'success', selected: 'true:false:true', mac_recorded: 'true'), 'no local pass'
    statuses(COMMIT, status(context: 'Local policy checks'))
    assert_accepted gate(mac: 'skipped', ios: 'success', selected: 'true:false:true', mac_recorded: 'true')
    assert_refused gate(mac: 'skipped', ios: 'success', mac_recorded: 'true'), 'no local pass'
    assert_refused gate(mac: 'skipped', ios: 'success', mac_recorded: 'false'), 'Drafts skip them'
  end

  def test_select_finds_the_passes_that_already_count
    every = J::RECORDS.values.map.with_index { |context, id| status(context: context, id: id) }
    statuses(COMMIT, *every)
    # The jobs have not started, so GitHub does not list them yet.
    attempt(1, mac: nil, ios: nil, gate: nil)
    assert_equal %w[mac_recorded=true ios_recorded=true], recorded('true:true:true')
    assert_equal %w[mac_recorded=true ios_recorded=true], recorded('true:false:true')
    assert_equal %w[mac_recorded=true ios_recorded=false], recorded('true:true:false')
    assert_equal %w[mac_recorded=false ios_recorded=false], recorded('false:false:false')
    assert_equal %w[mac_recorded=false ios_recorded=false], recorded('true:false:true', event: 'workflow_dispatch')
    # A draft whose checks are all run again must fail again, whatever is recorded.
    ['true', '', nil].each do |draft|
      assert_equal %w[mac_recorded=false ios_recorded=false], recorded('true:true:true', draft: draft)
    end
    # A policy pass is no pass of the Mac tests.
    statuses(COMMIT, status(context: 'Local policy checks'))
    assert_equal %w[mac_recorded=false ios_recorded=false], recorded('true:true:true')
    statuses(COMMIT, *every)
    # The required check would refuse the record, so only another run on GitHub can help.
    attempt(1, mac: skipped, ios: failed)
    assert_equal %w[mac_recorded=true ios_recorded=false], recorded('true:false:true')
    statuses(COMMIT, status(context: 'Local iOS tests', state: 'failure'))
    assert_equal %w[mac_recorded=false ios_recorded=false], recorded('true:false:true')
    # Without an answer, GitHub runs the job.
    @answers.delete("commits/#{COMMIT}/statuses")
    assert_equal %w[mac_recorded=false ios_recorded=false], recorded('true:false:true')
  end

  def test_a_lost_job_with_the_owners_pass_is_accepted_and_reported
    output, status = gate
    assert status.success?, output
    assert_includes output, '::warning title=Mac and shared tests did not run on GitHub'
    assert_includes File.read(File.join(@root, 'summary')), 'ran the same test group on the same commit: 9 passed, 0 skipped.'
    # GitHub words a lost job's result in more than one way; only its record counts.
    assert_accepted gate(mac: 'abandoned')
  end

  def test_no_pass_is_refused
    statuses(COMMIT)
    assert_refused gate, 'there is no local pass'
  end

  def test_only_the_owners_own_pass_counts
    [status(creator: 41), status(creator: OWNER, type: 'Bot'), status.merge('creator' => nil)].each do |other|
      statuses(COMMIT, other)
      assert_refused gate, 'there is no local pass'
    end
    # Someone else's newer status can't take the owner's away either.
    statuses(COMMIT, status(creator: 41, state: 'failure', id: 2), status)
    assert_accepted gate
  end

  def test_a_pass_for_another_commit_is_refused
    statuses(COMMIT)
    statuses(HEAD, status)
    assert_refused gate, 'there is no local pass'
  end

  def test_each_group_needs_its_own_pass
    attempt(1, mac: lost, ios: lost)
    assert_refused gate(ios: 'cancelled'), 'iOS tests and bundle checks did not run on GitHub'
    statuses(COMMIT, status, status(context: 'Local iOS tests'))
    assert_accepted gate(ios: 'cancelled')
    # A policy-only run doesn't stand in for the Mac tests.
    statuses(COMMIT, status(context: 'Local policy checks'))
    assert_refused gate, 'there is no local pass'
    assert_accepted gate(selected: 'true:false:true')
  end

  def test_the_owners_newest_record_wins
    statuses(COMMIT, status(id: 1), status(id: 2, state: 'failure'))
    assert_refused gate, 'there is no local pass'
  end

  def stopped(*notes)
    job('cancelled', runner: 'GitHub Actions 1', notes: notes)
  end

  def test_a_job_that_ran_and_did_not_pass_is_refused
    timed_out = 'The job has exceeded the maximum execution time of 20m0s'
    [failed, job('timed_out', runner: 'GitHub Actions 1'), stopped(BY_HAND), stopped(SUPERSEDED), stopped(timed_out),
     job('cancelled', runner: '')].each do |result|
      attempt(1, mac: result, ios: passed)
      assert_refused gate, 'did not pass. Fix it and push.'
    end
  end

  def test_a_bad_result_in_an_earlier_attempt_or_run_is_refused
    ci_runs(run_record(run_attempt: 2))
    attempt(1, mac: failed, ios: passed)
    attempt(2, mac: lost, ios: passed)
    assert_refused gate(attempts: 2), 'did not pass. Fix it and push.'

    # Reopening a PR, or marking it ready, starts a second run on the same head.
    other = RUN - 1
    @listed.clear
    attempt(1, mac: lost, ios: passed)
    ci_runs(run_record, run_record(id: other, run_attempt: 2))
    attempt(1, mac: failed, ios: passed, run: other)
    attempt(2, mac: passed, ios: passed, run: other)
    assert_refused gate, 'did not pass. Fix it and push.'
  end

  def test_results_that_hide_nothing_do_not_block
    other = RUN - 1
    ci_runs(run_record, run_record(id: other))
    # Another job's failure says nothing about this one.
    [passed, lost, lost(notes: [BY_HAND]), job('skipped', runner: nil, steps: []), nil].each do |result|
      attempt(1, mac: result, ios: failed, run: other)
      assert_accepted gate
    end
    # Without a machine there is no result, whoever cancelled the job.
    [BY_HAND, SUPERSEDED].each do |reason|
      attempt(1, mac: lost(notes: [reason]), ios: passed)
      assert_accepted gate
    end
  end

  def test_a_pass_recorded_after_the_loss_is_accepted_when_only_the_check_runs_again
    mac = lost
    ios = passed
    statuses(COMMIT)
    attempt(1, mac: mac, ios: ios)
    assert_refused gate, 'there is no local pass'

    statuses(COMMIT, status)
    ci_runs(run_record(run_attempt: 2))
    attempt(2, mac: relisted(mac), ios: relisted(ios))
    assert_accepted gate(attempts: 2)
  end

  def test_missing_and_partial_answers_are_refused_after_asking_again
    @answers.delete("commits/#{COMMIT}/statuses")
    assert_refused gate, 'GitHub did not answer'
    assert_equal 3, calls.count { |call| call.include?('/statuses') }
    statuses(COMMIT, { 'state' => 'success' })
    assert_refused gate, 'incomplete'
    statuses(COMMIT, status)

    attempt(1, mac: failed.merge('status' => 'in_progress', 'conclusion' => nil), ios: passed)
    assert_refused gate, 'still running'
    attempt(1, mac: nil, ios: passed)
    assert_refused gate, 'does not list Mac and shared tests in this attempt yet'
    attempt(1, mac: lost.reject { |key, _| key == 'runner_name' }, ios: passed)
    assert_refused gate, 'incomplete'
    attempt(1, mac: lost, ios: passed)
    # The new attempt's failure may not be listed yet.
    assert_refused gate(attempts: 2), 'in this attempt yet'
    @answers.fetch("actions/runs/#{RUN}/jobs")['total_count'] = 5
    assert_refused gate, 'incomplete'
    @answers.delete("actions/runs/#{RUN}/jobs")
    assert_refused gate, 'GitHub did not answer'
  end

  def test_an_incomplete_list_of_runs_is_refused
    other = RUN - 1
    ci_runs(run_record, run_record(id: other))
    assert_refused gate, 'GitHub did not answer'
    attempt(1, mac: passed, ios: passed, run: other)
    @answers['actions/workflows/ci.yml/runs']['total_count'] = 3
    assert_refused gate, 'incomplete'
    @answers['actions/workflows/ci.yml/runs'] = { 'total_count' => 0, 'workflow_runs' => [] }
    assert_refused gate, 'incomplete'
  end

  def run_record(**changes)
    { 'id' => RUN, 'event' => 'pull_request', 'status' => 'completed', 'conclusion' => 'failure', 'run_attempt' => 1,
      'head_branch' => 'fix/a&b', 'head_sha' => HEAD,
      'head_repository' => { 'full_name' => REPOSITORY, 'owner' => { 'login' => 'example' } } }
      .merge(changes.transform_keys(&:to_s))
  end

  def restart(run: run_record, runs: [run], draft: false, head: HEAD)
    @answers["actions/runs/#{RUN}"] = run
    @answers['actions/workflows/ci.yml/runs'] = { 'workflow_runs' => runs }
    @answers['pulls'] = [{ 'draft' => draft, 'head' => { 'sha' => head } }]
    result = script('restart', 'RUN_ID' => RUN.to_s)
    [result, calls.any? { |call| call.include?('rerun-failed-jobs --method POST') }]
  end

  def assert_left_alone(reason, **options)
    result, restarted = restart(**options)
    assert_accepted result
    assert_includes result.first, reason
    refute restarted, reason
  end

  def test_lost_jobs_restart_once
    @answers["POST actions/runs/#{RUN}/rerun-failed-jobs"] = {}
    result, restarted = restart
    assert_accepted result
    assert restarted, result.first
    assert_includes calls.join("\n"), 'branch=fix%2Fa%26b'
    assert_left_alone 'already restarted', run: run_record(run_attempt: 2)
  end

  def test_other_results_are_not_restarted
    @answers["POST actions/runs/#{RUN}/rerun-failed-jobs"] = {}
    assert_left_alone 'not a failed pull request run', run: run_record(event: 'workflow_dispatch')
    assert_left_alone 'not a failed pull request run', run: run_record(conclusion: 'cancelled')
    assert_left_alone 'a newer run replaced it', runs: [run_record, run_record(id: RUN + 1)]
    assert_left_alone 'a draft', draft: true
    assert_left_alone 'newer commits', head: 'b' * 40
    attempt(1, mac: lost, ios: failed)
    assert_left_alone 'another job failed'
    attempt(1, mac: failed, ios: passed)
    assert_left_alone 'every job got a machine'
    attempt(1, mac: lost(notes: [BY_HAND]), ios: passed)
    assert_left_alone 'cancelled for another reason'
    attempt(1, mac: lost(notes: [SUPERSEDED]), ios: lost)
    assert_left_alone 'cancelled for another reason'
  end

  def test_a_failed_restart_is_reported
    result, = restart
    assert_refused result, 'did not restart'
  end

  def test_workflows_use_these_scripts_with_the_permissions_they_need
    workflows = File.expand_path('../.github/workflows', __dir__)
    ci = YAML.load_file(File.join(workflows, 'ci.yml'))
    jobs = ci.fetch('jobs')
    assert_equal [J::SELECT, J::MAC, J::IOS, J::GATE], %w[changes mac ios test].map { |id| jobs.fetch(id).fetch('name') }
    gate = jobs.fetch('test')
    assert_equal({ 'actions' => 'read', 'contents' => 'read', 'statuses' => 'read' }, gate.fetch('permissions'))
    step = gate.fetch('steps').last
    assert_equal '/usr/bin/ruby scripts/lost-mac-jobs.rb gate', step.fetch('run')
    changes = jobs.fetch('changes')
    assert_equal({ 'actions' => 'read', 'contents' => 'read', 'statuses' => 'read' }, changes.fetch('permissions'))
    assert_equal '/usr/bin/ruby scripts/lost-mac-jobs.rb recorded', changes.fetch('steps').find { |entry| entry['id'] == 'recorded' }.fetch('run')
    %w[mac ios].each do |id|
      assert_equal "${{ steps.recorded.outputs.#{id}_recorded }}", changes.fetch('outputs').fetch("#{id}_recorded")
      assert_includes jobs.fetch(id).fetch('if'), "needs.changes.outputs.#{id}_recorded != 'true'"
      assert_equal "${{ needs.changes.outputs.#{id}_recorded }}", step.fetch('env').fetch("#{id.upcase}_RECORDED")
    end
    # YAML reads the key `on` as true.
    assert_equal({ 'types' => %w[opened synchronize reopened ready_for_review] }, ci.fetch(true).fetch('pull_request'))
    restart = YAML.load_file(File.join(workflows, 'restart.yml'))
    assert_equal({ 'workflow_run' => { 'workflows' => [ci.fetch('name')], 'types' => ['completed'] } }, restart.fetch(true))
  end
end
