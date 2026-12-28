# Most of the time goes to starting processes, so run a few tests at once.
ENV['N'] ||= '4'
require 'minitest/autorun'
require 'fileutils'
require 'json'
require 'open3'
require 'tmpdir'

require_relative 'record-local-pass'

# Runs the recorder against a stand-in repository, GitHub and Xcode.
class RecordLocalPassTest < Minitest::Test
  parallelize_me!

  J = LostMacJobs
  SCRIPT = File.expand_path('record-local-pass.rb', __dir__)
  RUN = 900
  OWNER = 42

  FAKE_GH = <<~'RUBY'.freeze
    #!/usr/bin/ruby
    require 'json'
    here = File.dirname(__FILE__)
    answers = JSON.parse(File.read(File.join(here, 'answers.json')))
    if ARGV.fetch(1) == 'user'
      puts answers.fetch('user')
      exit
    end
    path = ARGV.fetch(1).delete_prefix('repos/example/app').delete_prefix('/')
    if ARGV.include?('POST') || ARGV.include?('-f')
      File.open(File.join(here, 'posts'), 'a') { |file| file.puts(([path] + ARGV.drop(2)).join(' ')) }
      puts '{}'
      exit
    end
    key = path.split('?').first.to_s
    abort 'HTTP 404' unless answers.key?(key)
    puts JSON.generate(answers.fetch(key))
  RUBY
  # Stands in for the tested commit's own test runner. It writes the results a fixture asks for.
  FAKE_TESTS = <<~'BASH'.freeze
    #!/bin/bash
    bin="$(cat .fixture)"
    echo "$1" >> "$bin/tested"
    env > "$bin/environment"
    group="${1#--}"; group="${group%-only}"
    if [[ "$group" != policy ]]; then
        result="$SNIP_SNAP_DERIVED_DATA/$group/Logs/Test/Test.xcresult"
        mkdir -p "$result"
        cp "$bin/$group-summary.json" "$result/summary"
        cp "$bin/$group-tests.json" "$result/tests"
    fi
    if [[ "$group" == mac ]]; then cat "$bin/package.log"; fi
    if [[ -f "$bin/edit" ]]; then echo changed > README; fi
    exit "$(cat "$bin/ends")"
  BASH
  FAKE_XCRUN = "#!/bin/bash\n[[ \"$1 $2 $3\" == 'xcresulttool get test-results' && \"$5\" == --path ]] || exit 1\ncat \"$6/$4\"\n".freeze

  def setup
    @root = File.realpath(Dir.mktmpdir('snip-snap-record-'))
    @bin = File.join(@root, 'bin')
    @repo = File.join(@root, 'repo')
    FileUtils.mkdir_p([@bin, File.join(@repo, 'scripts')])
    tool('gh', FAKE_GH)
    tool('xcrun', FAKE_XCRUN)
    tool('xcodebuild', "#!/bin/bash\nprintf 'Xcode 27.3\\nBuild version 27C47\\n'\n")
    tool('sysctl', "#!/bin/bash\necho MacBookPro18,1\n")
    tool('sw_vers', "#!/bin/bash\necho 27.2\n")
    File.write(File.join(@bin, 'ends'), '0')
    File.write(File.join(@bin, 'package.log'), <<~LOG)
      Test Suite 'All tests' passed at 2026-01-01 00:00:00.000.
      policy: another lane's line
      \t Executed 4 tests, with 0 failures (0 unexpected) in 0.1 (0.1) seconds
      ✔ Test run with 3 tests in 1 suite passed after 0.1 seconds.
      Command line invocation:
      Test Suite 'All tests' passed at 2026-01-01 00:00:00.000.
      \t Executed 99 tests, with 0 failures (0 unexpected) in 0.1 (0.1) seconds
    LOG
    results('mac', passed: 5, skips: [RecordLocalPass::KEY_WINDOW_SKIP, 'Run the signed Cloud Dev web probe.'])
    results('ios', passed: 6, skips: ['This simulator has no camera.'])
    repository
    github
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def tool(name, text)
    File.write(File.join(@bin, name), text)
    File.chmod(0o755, File.join(@bin, name))
  end

  def results(group, passed:, skips: [], failed: 0, device: 'iPhone 18 Pro')
    summary = { result: failed.zero? ? 'Passed' : 'Failed', passedTests: passed - 1, expectedFailures: 1, failedTests: failed,
                skippedTests: skips.length, totalTestCount: passed + failed + skips.length,
                devicesAndConfigurations: [{ device: { modelName: device, osVersion: '27.0' } }] }
    cases = skips.map do |reason|
      { name: 'testSkipped()', nodeType: 'Test Case', result: 'Skipped',
        children: [{ name: "Test skipped - #{reason}", nodeType: 'Failure Message' }] }
    end
    tests = { testNodes: [{ name: 'Plan', nodeType: 'Test Plan', result: 'Passed', children: cases }] }
    File.write(File.join(@bin, "#{group}-summary.json"), JSON.generate(summary))
    File.write(File.join(@bin, "#{group}-tests.json"), JSON.generate(tests))
  end

  def git(*arguments)
    output, status = Open3.capture2e('git', '-C', @repo, '-c', 'user.name=Test', '-c', 'user.email=test@example.invalid',
                                     '-c', 'commit.gpgsign=false', *arguments)
    raise output unless status.success?
    output.strip
  end

  # A PR head and GitHub's merge of it, which no branch holds.
  def repository
    git('init', '-q', '--initial-branch=main')
    git('config', 'uploadpack.allowAnySHA1InWant', 'true')
    git('config', 'maintenance.auto', 'false')
    %w[record-local-pass.rb lost-mac-jobs.rb].each { |name| FileUtils.cp(File.join(__dir__, name), File.join(@repo, 'scripts')) }
    File.write(File.join(@repo, 'scripts/test.sh'), FAKE_TESTS)
    File.chmod(0o755, File.join(@repo, 'scripts/test.sh'))
    File.write(File.join(@repo, '.fixture'), @bin)
    File.write(File.join(@repo, 'README'), 'base')
    git('add', '.')
    git('commit', '-qm', 'Base')
    base = git('rev-parse', 'HEAD')
    git('checkout', '-qb', 'fix')
    git('commit', '-q', '--allow-empty', '-m', 'Head')
    @head = git('rev-parse', 'HEAD')
    @commit = git('commit-tree', "#{@head}^{tree}", '-p', base, '-p', @head, '-m', 'Merge')
    git('remote', 'add', 'origin', @repo)
  end

  def job(id, name, conclusion, runner: 'GitHub Actions 1', steps: [{}])
    { 'id' => id, 'name' => name, 'status' => 'completed', 'conclusion' => conclusion, 'runner_name' => runner,
      'steps' => steps, 'started_at' => "start #{id}", 'completed_at' => "end #{id}" }
  end

  def github(selected: 'mac=true mac_tests=true ios=true', mac: 'cancelled', ios: 'cancelled')
    source = { 'full_name' => 'example/app', 'owner' => { 'login' => 'example' } }
    run = { 'id' => RUN, 'head_sha' => @head, 'head_branch' => 'fix', 'head_repository' => source, 'event' => 'pull_request',
            'status' => 'completed', 'conclusion' => 'failure', 'run_attempt' => 1 }
    jobs = [job(1, J::SELECT, 'success'), job(4, J::GATE, 'failure')]
    { 2 => [J::MAC, mac], 3 => [J::IOS, ios] }.each do |id, (name, conclusion)|
      lost = conclusion == 'cancelled'
      jobs << job(id, name, conclusion, runner: lost ? '' : 'GitHub Actions 1', steps: lost ? [] : [{}])
    end
    @answers = {
      'user' => OWNER, '' => { 'owner' => { 'id' => OWNER } },
      'pulls/7' => { 'state' => 'open', 'head' => { 'sha' => @head, 'ref' => 'fix', 'repo' => source } },
      'actions/workflows/ci.yml/runs' => { 'workflow_runs' => [run] }, "actions/runs/#{RUN}" => run,
      "actions/runs/#{RUN}/attempts/1/jobs" => { 'total_count' => jobs.length, 'jobs' => jobs },
      'check-runs/1/annotations' => [{ 'title' => 'Tested commit', 'message' => "commit=#{@commit} #{selected}" }],
      'check-runs/2/annotations' => [{ 'message' => J::LOST }], 'check-runs/3/annotations' => [{ 'message' => J::LOST }],
      "commits/#{@commit}/statuses" => [J::RECORDS.values.map.with_index do |context, index|
        { 'id' => index, 'state' => 'success', 'context' => context, 'creator' => { 'id' => OWNER, 'type' => 'User' } }
      end]
    }
  end

  def record(*arguments, **environment)
    %w[posts tested].each { |name| FileUtils.rm_f(File.join(@bin, name)) }
    File.write(File.join(@bin, 'answers.json'), JSON.generate(@answers))
    environment = { 'PATH' => "#{@bin}:/usr/bin:/bin", 'GITHUB_REPOSITORY' => 'example/app', 'SNIP_SNAP_GH' => nil,
                    'SNIP_SNAP_RETRY_SECONDS' => '0' }.merge(environment.transform_keys(&:to_s))
    output, status = Open3.capture2e(environment, '/usr/bin/ruby', File.join(@repo, 'scripts/record-local-pass.rb'), '7', *arguments)
    kept = output[/evidence are in (.+)\.$/, 1]
    FileUtils.rm_rf(kept) if kept && File.basename(kept).start_with?('snip-snap-local-pass-')
    [output, status]
  end

  def lines(name)
    path = File.join(@bin, name)
    File.exist?(path) ? File.readlines(path, chomp: true) : []
  end

  def assert_nothing_recorded(result, reason, tested: true)
    refute result.last.success?, result.first
    assert_includes result.first, reason
    assert_empty lines('posts')
    assert_empty lines('tested') unless tested
  end

  def test_records_each_group_on_the_merge_commit_and_restarts_only_the_required_check
    output, status = record('mac', 'ios', '--simulator', 'LEASED', '--simulator-set', '/devices', CI: 'true', TEST_RUNNER_X: '1')
    assert status.success?, output
    assert_equal %w[--mac-only --ios-only], lines('tested')
    assert_equal [
      "statuses/#{@commit} -f state=success -f context=Local Mac tests -f description=12 passed, 2 skipped " \
      '(1 need a key window and run only on GitHub). MacBookPro18,1, macOS 27.2, Xcode 27.3.',
      "statuses/#{@commit} -f state=success -f context=Local iOS tests -f description=6 passed, 1 skipped. " \
      'iPhone 18 Pro, iOS 27.0, Xcode 27.3.',
      'actions/jobs/4/rerun --method POST'
    ], lines('posts')
    assert lines('posts').all? { |post| post[/description=(.*)/, 1].to_s.length <= 140 }
    environment = lines('environment')
    assert_includes environment, 'SNIP_SNAP_IOS_TEST_DESTINATION=platform=iOS Simulator,id=LEASED'
    assert_includes environment, 'SIMLOCK_IOS_DEVICE_SET=/devices'
    assert_empty environment.grep(/\A(CI|TEST_RUNNER_X|GITHUB_REPOSITORY)=/)
  end

  def test_runs_the_selected_groups_that_have_no_pass_yet
    github(selected: 'mac=true mac_tests=false ios=true', ios: 'success')
    @answers["commits/#{@commit}/statuses"] = [[]]
    output, status = record
    assert_equal %w[--policy-only], lines('tested'), output
    # GitHub's list still lacks the new record here, so the check is not started again.
    refute status.success?
    assert_equal 1, lines('posts').length
    assert_includes lines('posts').first, 'context=Local policy checks -f description=Policy checks passed.'

    github
    assert_includes record.first, 'Nothing to record'
    assert_nothing_recorded record('policy'), 'CI did not select policy', tested: false
  end

  def test_records_nothing_without_a_full_pass
    File.write(File.join(@bin, 'ends'), '65')
    assert_nothing_recorded record('mac'), 'tests failed (65)'
    File.write(File.join(@bin, 'ends'), '0')
    results('mac', passed: 5, failed: 1)
    assert_nothing_recorded record('mac'), 'not a full pass'
    results('mac', passed: 5, skips: ['A new reason'])
    assert_nothing_recorded record('mac'), 'A new reason'
    results('ios', passed: 5, device: 'iPad mini')
    assert_nothing_recorded record('ios'), 'must run on one iPhone 18 Pro'
    FileUtils.touch(File.join(@bin, 'edit'))
    assert_nothing_recorded record('ios'), 'checkout changed'
  end

  def test_a_skipped_package_test_records_nothing
    File.write(File.join(@bin, 'package.log'), "x.swift:1: -[A b] : Test skipped - Root bypasses directory permissions.\n")
    assert_nothing_recorded record('mac'), 'A package test skipped'
  end

  def test_refuses_code_that_is_not_the_owners_before_running_it
    fork = { 'full_name' => 'someone/app' }
    @answers['pulls/7']['head']['repo'] = fork
    assert_nothing_recorded record('mac'), 'comes from a fork', tested: false
    @answers['pulls/7']['head']['repo'] = nil
    assert_nothing_recorded record('mac'), 'comes from a fork', tested: false
    github
    @answers['actions/workflows/ci.yml/runs']['workflow_runs'].first['head_repository'] = fork
    assert_nothing_recorded record('mac'), 'CI has not started', tested: false
    github
    @answers['user'] = 41
    assert_nothing_recorded record('mac'), 'Only the owner', tested: false
    github
    @answers['check-runs/1/annotations'].first['message'].sub!(@commit, @head)
    assert_nothing_recorded record('mac'), "is not GitHub's merge", tested: false
    github
    @answers['check-runs/1/annotations'] = []
    assert_nothing_recorded record('mac'), 'does not name its commit', tested: false
  end

  def test_leaves_the_check_alone_when_it_would_not_pass_or_is_not_the_newest
    github(ios: 'failure')
    output, status = record('mac')
    refute status.success?
    assert_includes output, 'iOS tests and bundle checks did not pass'
    assert_equal 1, lines('posts').length

    github
    newer = @answers["actions/runs/#{RUN}"].merge('id' => RUN + 1, 'head_sha' => 'b' * 40)
    @answers['actions/workflows/ci.yml/runs']['workflow_runs'] << newer
    output, status = record('mac')
    assert status.success?, output
    assert_includes output, 'A newer CI run replaced this one'
    assert_equal 1, lines('posts').length
  end

  def test_needs_a_leased_simulator_where_simlock_is_installed
    tool('simlock', "#!/bin/bash\n")
    assert_nothing_recorded record('ios'), 'Lease a simulator', tested: false
  end
end
