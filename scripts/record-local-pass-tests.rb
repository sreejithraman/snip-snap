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
    #!/usr/bin/ruby --disable-gems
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
    # A newer run can appear before the branch's newest run is asked for the third time.
    if path.include?('&branch=') && File.exist?(File.join(here, 'newer-at-third.json'))
      File.open(File.join(here, 'asked'), 'a') { |file| file.puts(path) }
      answers = JSON.parse(File.read(File.join(here, 'newer-at-third.json'))) if File.readlines(File.join(here, 'asked')).length == 3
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
    if [[ -n "${DIRHELPER_USER_DIR_SUFFIX:-}" ]]; then touch "$TMPDIR/leftover"; fi
    group="${1#--}"; group="${group%-only}"
    if [[ "$group" != policy ]]; then
        result="$SNIP_SNAP_DERIVED_DATA/$group/Logs/Test/Test.xcresult"
        mkdir -p "$result"
        cp "$bin/$group-summary.json" "$result/summary"
        cp "$bin/$group-tests.json" "$result/tests"
    fi
    if [[ "$group" == mac ]]; then cat "$bin/package.log"; fi
    if [[ -f "$bin/protect" ]]; then
        mkdir "$TMPDIR/A" "$TMPDIR/TemporaryItems" "$TMPDIR/Z"
        touch "$TMPDIR/TemporaryItems/item"
        chmod 000 "$TMPDIR/TemporaryItems"
    fi
    if [[ -f "$bin/spoil" ]]; then
        read -r state folder < "$bin/spoil"
        for each in "$folder"/snip-snap-*; do
            if [[ "$state" == gone ]]; then rmdir "$each"; else chmod 000 "$each"; fi
        done
    fi
    if [[ -f "$bin/later.json" ]]; then mv "$bin/later.json" "$bin/answers.json"; fi
    if [[ -f "$bin/interrupt" ]]; then kill -TERM $PPID; sleep 5; fi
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
    # The system's git on a Mac runs through the selected Xcode, and this one is empty.
    tool('git', "#!/bin/bash\nunset DEVELOPER_DIR\nexec /usr/bin/git \"$@\"\n")
    @user = File.join(@root, 'user')
    FileUtils.mkdir_p(File.join(@user, 'DARWIN_USER_TEMP_DIR/existing'))
    %w[DARWIN_USER_CACHE_DIR DARWIN_USER_DIR].each { |name| FileUtils.mkdir_p(File.join(@user, name)) }
    tool('getconf', "#!/bin/bash\necho '#{@user}'/\"$1\"/\n")
    tool('xcode-select', "#!/bin/bash\necho '#{@bin}/Xcode.app/Contents/Developer'\n")
    @receipt = File.join(@bin, 'Xcode.app/Contents/_MASReceipt/receipt')
    FileUtils.mkdir_p([File.dirname(@receipt), File.join(@bin, 'Xcode.app/Contents/Developer')])
    FileUtils.touch(@receipt)
    xcode('27.3')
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

  def xcode(version)
    tool('xcodebuild', "#!/bin/bash\nprintf 'Xcode #{version}\\nBuild version 27C47\\n'\n")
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
    %w[record-local-pass.rb lost-mac-jobs.rb local-run.rb].each { |name| FileUtils.cp(File.join(__dir__, name), File.join(@repo, 'scripts')) }
    File.write(File.join(@repo, 'scripts/test.sh'), FAKE_TESTS)
    File.chmod(0o755, File.join(@repo, 'scripts/test.sh'))
    # The Linux runner takes no group, so it asks the same stand-in for the iOS tests.
    File.write(File.join(@repo, 'scripts/test-ios-x86sim.sh'), "#!/bin/bash\nexec ./scripts/test.sh --ios-only\n")
    File.chmod(0o755, File.join(@repo, 'scripts/test-ios-x86sim.sh'))
    File.write(File.join(@repo, '.fixture'), @bin)
    File.write(File.join(@repo, 'README'), 'base')
    FileUtils.mkdir_p(File.join(@repo, '.github/actions/xcode'))
    File.write(File.join(@repo, '.github/actions/xcode/action.yml'),
               "run: echo DEVELOPER_DIR=/Applications/Xcode_27.1.app/Contents/Developer\n")
    git('add', '.')
    git('commit', '-qm', 'Base')
    @base = git('rev-parse', 'HEAD')
    git('checkout', '-qb', 'fix')
    git('commit', '-q', '--allow-empty', '-m', 'Head')
    @head = git('rev-parse', 'HEAD')
    @commit = merge(@base, @head)
    git('remote', 'add', 'origin', @repo)
  end

  def merge(*parents, tree: "#{@head}^{tree}")
    git('commit-tree', tree, *parents.flat_map { |parent| ['-p', parent] }, '-m', 'Merge')
  end

  def tested(commit)
    @answers['check-runs/1/annotations'].first['message'] = "commit=#{commit} mac=true mac_tests=true ios=true"
  end

  def job(id, name, conclusion, runner: 'GitHub Actions 1', steps: [{}])
    { 'id' => id, 'name' => name, 'status' => 'completed', 'conclusion' => conclusion, 'runner_name' => runner,
      'steps' => steps, 'run_attempt' => 1 }
  end

  def github(selected: 'mac=true mac_tests=true ios=true', mac: 'cancelled', ios: 'cancelled')
    source = { 'full_name' => 'example/app', 'owner' => { 'login' => 'example' } }
    run = { 'id' => RUN, 'head_sha' => @head, 'head_branch' => 'fix', 'head_repository' => source, 'event' => 'pull_request',
            'status' => 'completed', 'conclusion' => 'failure', 'run_attempt' => 1 }
    jobs = [job(1, J::SELECT, 'success'), job(4, J::GATE, 'failure')]
    { 2 => [J::MAC, mac], 3 => [J::IOS, ios] }.each do |id, (name, conclusion)|
      lost = %w[cancelled skipped].include?(conclusion)
      jobs << job(id, name, conclusion, runner: lost ? '' : 'GitHub Actions 1', steps: lost ? [] : [{}])
    end
    @answers = {
      'user' => OWNER, '' => { 'owner' => { 'id' => OWNER } },
      'pulls/7' => { 'state' => 'open', 'draft' => false, 'head' => { 'sha' => @head, 'ref' => 'fix', 'repo' => source },
                     'base' => { 'ref' => 'main' } },
      'git/ref/heads/main' => { 'object' => { 'sha' => @base } },
      'actions/workflows/ci.yml/runs' => { 'total_count' => 1, 'workflow_runs' => [run] }, "actions/runs/#{RUN}" => run,
      "actions/runs/#{RUN}/jobs" => { 'total_count' => jobs.length, 'jobs' => jobs },
      "actions/runs/#{RUN}/attempts/1/jobs" => { 'total_count' => jobs.length, 'jobs' => jobs },
      'check-runs/1/annotations' => [{ 'title' => 'Tested commit', 'message' => "commit=#{@commit} #{selected}" }],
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
      '(1 need a key window and run only on GitHub). Xcode 27.3.',
      "statuses/#{@commit} -f state=success -f context=Local iOS tests -f description=6 passed, 1 skipped. " \
      'iPhone 18 Pro, iOS 27.0. Xcode 27.3.',
      'actions/jobs/4/rerun --method POST'
    ], lines('posts')
    assert lines('posts').all? { |post| post[/description=(.*)/, 1].to_s.length <= 140 }
    environment = lines('environment')
    assert_includes environment, 'SNIP_SNAP_IOS_TEST_DESTINATION=platform=iOS Simulator,id=LEASED'
    assert_includes environment, 'SIMLOCK_IOS_DEVICE_SET=/devices'
    assert_empty environment.grep(/\ATEST_RUNNER_/), 'A Simulator keeps its own temporary folder'
    assert_includes environment, "DEVELOPER_DIR=#{@bin}/Xcode.app/Contents/Developer"
    assert_empty environment.grep(/\A(CI|TEST_RUNNER_X|GITHUB_REPOSITORY)=/)
  end

  def test_the_run_keeps_its_temporary_files_to_itself
    %w[0 65].each do |ends|
      File.write(File.join(@bin, 'ends'), ends)
      output, = record('mac')
      work = output[%r{Log: (.+)/mac\.log}, 1]
      environment = lines('environment').map { |line| line.split('=', 2) }.to_h
      suffix = environment.fetch('DIRHELPER_USER_DIR_SUFFIX')
      assert_match(/\Asnip-snap-\h{8}\z/, suffix)
      assert_equal suffix, environment.fetch('TEST_RUNNER_DIRHELPER_USER_DIR_SUFFIX')
      assert_equal File.join(@user, 'DARWIN_USER_TEMP_DIR', suffix), environment.fetch('TMPDIR')
      assert_equal "#{work}/derived-data", environment.fetch('SNIP_SNAP_DERIVED_DATA')
      refute File.exist?(work)
      # Only the run's own folders go.
      assert_equal %w[DARWIN_USER_TEMP_DIR/existing], Dir.glob('*/*', base: @user)
    end
  end

  def test_an_item_macos_protects_does_not_keep_the_others
    FileUtils.touch(File.join(@bin, 'protect'))
    output, = record('mac')
    kept = Dir.glob('DARWIN_USER_TEMP_DIR/snip-snap-*/*', base: @user)
    assert_equal ['TemporaryItems'], kept.map { |path| File.basename(path) }
    assert_equal 1, lines('posts').grep(/state=success/).length, output
    assert_includes output, 'macOS kept part of'
  ensure
    FileUtils.chmod(0o700, Dir.glob(File.join(@user, 'DARWIN_USER_TEMP_DIR/snip-snap-*/TemporaryItems')))
  end

  def test_recorded_passes_restart_a_check_that_still_needs_it
    output, status = record
    assert status.success?, output
    assert_empty lines('tested')
    assert_equal ['actions/jobs/4/rerun --method POST'], lines('posts')

    run = @answers["actions/runs/#{RUN}"]
    { { 'conclusion' => 'success' } => 'CI already passed', { 'status' => 'queued', 'conclusion' => nil } => 'CI is still running' }
      .each do |change, reason|
      @answers["actions/runs/#{RUN}"] = run.merge(change)
      # A run still going has not listed its check yet.
      jobs = @answers["actions/runs/#{RUN}/attempts/1/jobs"]['jobs']
      jobs.reject! { |job| job['name'] == J::GATE } if change['status']
      @answers["actions/runs/#{RUN}/attempts/1/jobs"]['total_count'] = jobs.length
      output, status = record
      assert status.success?, output
      assert_includes output, reason
      assert_empty lines('posts')
    end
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
    # A build or a Simulator that failed says nothing about the tests.
    File.write(File.join(@bin, 'ends'), '65')
    assert_nothing_recorded record('mac'), 'ended before its tests did (65)'
    File.write(File.join(@bin, 'ends'), '0')
    results('mac', passed: 5, skips: ['A new reason'])
    assert_nothing_recorded record('mac'), 'A new reason'
    results('ios', passed: 5, device: 'iPad mini')
    assert_nothing_recorded record('ios'), 'must run on one iPhone 18 Pro'
    FileUtils.touch(File.join(@bin, 'edit'))
    assert_nothing_recorded record('ios'), 'checkout changed'
  end

  def assert_failure_recorded(group)
    output, status = record(group)
    refute status.success?, output
    assert_includes output, "The #{group} tests failed."
    assert_equal ["statuses/#{@commit} -f state=failure -f context=#{J::RECORDS.fetch(group)} " \
                  '-f description=The tests failed. Xcode 27.3.'], lines('posts')
  end

  def test_failed_tests_replace_an_earlier_pass
    File.write(File.join(@bin, 'ends'), '65')
    results('ios', passed: 5, failed: 1)
    assert_failure_recorded 'ios'
    ["\t Executed 4 tests, with 1 failure (0 unexpected) in 0.1 (0.1) seconds\n",
     "✘ Test run with 3 tests in 1 suite failed after 0.1 seconds with 1 issue.\n",
     "\u{10105E} Test run with 1 test failed after 0.1 seconds with 1 issue.\n",
     "error: Process '/x/xctest /y.xctest' exited with unexpected signal code 6\n",
     "Policy checks failed (status 1).\n"].each do |line|
      File.write(File.join(@bin, 'package.log'), line)
      assert_failure_recorded 'mac'
    end
  end

  def test_a_test_process_that_exits_by_itself_is_a_failure
    File.write(File.join(@bin, 'package.log'), "\u{10105E} Test run started.\n\u{10105E} Test example() started.\n")
    File.write(File.join(@bin, 'ends'), '1')
    assert_failure_recorded 'mac'
  end

  def test_a_failed_cleanup_hides_nothing
    { 'gone' => 'DARWIN_USER_CACHE_DIR', 'unreadable' => 'DARWIN_USER_DIR' }.each do |state, name|
      File.write(File.join(@bin, 'spoil'), "#{state} #{@user}/#{name}")
      # The restart still happens, once GitHub lists the pass.
      output, status = record('mac')
      assert status.success?, output
      assert_equal 'actions/jobs/4/rerun --method POST', lines('posts').last
      File.write(File.join(@bin, 'edit'), '')
      assert_nothing_recorded record('mac'), 'checkout changed'
      FileUtils.rm(File.join(@bin, 'edit'))
      FileUtils.chmod(0o700, Dir.glob(File.join(@user, name, 'snip-snap-*')))
    end
  end

  def test_an_interrupted_run_records_nothing
    results('mac', passed: 5, failed: 1)
    File.write(File.join(@bin, 'interrupt'), '')
    assert_nothing_recorded record('mac'), 'The mac run was stopped'
  end

  def test_a_failure_on_github_blocks_a_pass
    github(mac: 'failure')
    assert_nothing_recorded record('mac'), 'did not pass. Fix it and push.', tested: false
    # GitHub's own job failed while the tests ran here.
    github
    late = @answers.dup
    github(mac: 'failure')
    File.write(File.join(@bin, 'later.json'), JSON.generate(@answers))
    @answers = late
    assert_nothing_recorded record('mac'), 'did not pass. Fix it and push.'
    assert_equal %w[--mac-only], lines('tested')
  end

  def test_only_a_stable_xcode_that_ci_could_pin_counts
    %w[27.0.1 26.9 28.0].each do |version|
      xcode(version)
      assert_nothing_recorded record('mac'), 'Select Xcode 27.1 or a later release', tested: false
    end
    xcode('27.10')
    assert record('mac').last.success?
    FileUtils.rm(@receipt)
    assert_nothing_recorded record('mac'), 'Betas and release candidates', tested: false
  end

  def test_only_the_real_merge_into_the_current_base_is_tested
    git('checkout', '-q', '--orphan', 'other')
    git('commit', '-qm', 'Unrelated')
    unrelated = git('rev-parse', 'HEAD')
    git('checkout', '-q', 'fix')
    File.write(File.join(@repo, 'README'), 'extra')
    extra = git('commit-tree', git('stash', 'create') + '^{tree}', '-m', 'Extra')
    git('checkout', '-q', '.')
    { @head => 'does not merge the newest commit', merge(@base) => 'does not merge the newest commit',
      merge(@head, @base) => 'does not merge the newest commit', merge(@base, @head, unrelated) => 'does not merge the newest commit',
      merge(unrelated, @head) => 'does not merge into main',
      merge(@base, @head, tree: "#{extra}^{tree}") => 'holds more than the merge' }.each do |commit, reason|
      tested(commit)
      assert_nothing_recorded record('mac'), reason, tested: false
    end
    # Retargeted since its CI run.
    tested(@commit)
    @answers['pulls/7']['base']['ref'] = 'next/one'
    @answers['git/ref/heads/next/one'] = { 'object' => { 'sha' => unrelated } }
    assert_nothing_recorded record('mac'), 'does not merge into next/one', tested: false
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
    @answers['check-runs/1/annotations'] = []
    assert_nothing_recorded record('mac'), 'does not name its commit', tested: false
  end

  def test_leaves_the_check_alone_when_it_would_not_pass_or_is_not_the_newest
    github(ios: 'failure')
    output, status = record('mac')
    refute status.success?
    assert_includes output, 'iOS tests and bundle checks ran on GitHub'
    assert_equal 1, lines('posts').length

    github
    newer = @answers["actions/runs/#{RUN}"].merge('id' => RUN + 1, 'head_sha' => 'b' * 40)
    @answers['actions/workflows/ci.yml/runs']['workflow_runs'] << newer
    @answers['actions/workflows/ci.yml/runs']['total_count'] = 2
    @answers["actions/runs/#{RUN + 1}/jobs"] = { 'total_count' => 0, 'jobs' => [] }
    output, status = record('mac')
    assert status.success?, output
    assert_includes output, 'A newer CI run or attempt replaced this one'
    assert_equal 1, lines('posts').length
  end

  def test_a_run_that_starts_just_before_the_restart_is_left_alone
    newer = @answers["actions/runs/#{RUN}"].merge('id' => RUN + 1)
    changed = @answers.merge('actions/workflows/ci.yml/runs' => { 'total_count' => 1, 'workflow_runs' => [newer] })
    File.write(File.join(@bin, 'newer-at-third.json'), JSON.generate(changed))
    output, status = record('mac')
    assert status.success?, output
    assert_equal 3, lines('asked').length
    assert_includes output, 'A newer CI run or attempt replaced this one'
    assert_equal 1, lines('posts').length
  end

  def test_x86sim_records_the_ios_tests_without_xcode
    %w[xcode-select xcodebuild getconf xcrun].each { |name| FileUtils.rm(File.join(@bin, name)) }
    assert_nothing_recorded record('--x86sim', 'phone-1'), 'x86sim is not on PATH', tested: false
    tool('x86sim', <<~BASH)
      #!/bin/bash
      if [[ "$1" == --version ]]; then echo 'x86Sim 0.23.0 (Darling 0315691, userns mode)'; exit; fi
      [[ "$1 $2 $3 $4 $5" == '--phone phone-1 xcresulttool get test-results' && "$7" == --path ]] || exit 1
      cat "$8/$6"
    BASH
    output, status = record('--x86sim', 'phone-1', CI: 'true')
    assert status.success?, output
    assert_equal %w[--ios-only], lines('tested')
    assert_equal "statuses/#{@commit} -f state=success -f context=Local iOS tests -f description=6 passed, 1 skipped. " \
                 'iPhone 18 Pro, iOS 27.0. x86Sim 0.23.0.', lines('posts').first
    assert_includes lines('environment'), 'SNIP_SNAP_X86SIM_DEVICE=phone-1'
    assert_empty lines('environment').grep(/\A(CI|DEVELOPER_DIR)=/)
    results('ios', passed: 6, device: 'iPhone 17 Pro')
    assert_nothing_recorded record('--x86sim', 'phone-1'), 'must run on one iPhone 18 Pro'
    assert_nothing_recorded record('mac', '--x86sim', 'phone-1'), 'only the iOS tests', tested: false
    assert_nothing_recorded record('--simulator', 'A', '--x86sim', 'phone-1'), 'Usage', tested: false
  end

  # Both run the same tests in the same way, or a pass on x86Sim would mean something else.
  def test_x86sim_runs_what_the_ios_group_runs
    ours, theirs = %w[test-ios-x86sim.sh test.sh].map { |name| File.read(File.join(__dir__, name)) }
    theirs = theirs[/^    ios_xcodebuild\(\).*\z/m]
    options = ours[/^ios_xcodebuild\(\).*?^source/m].scan(/^ +(-?[A-Za-z][^\\\n]*?) ?\\?$/).flatten.reject { |line| line.match?(/\A(x86sim|-project|-destination|-derivedDataPath)/) }
    assert_operator options.length, :>=, 8
    options.each { |option| assert_includes theirs, option }
    assert_equal theirs.scan(/-(?:skip|only)-testing:\S+/), ours.scan(/-(?:skip|only)-testing:\S+/)
  end

  def test_a_draft_keeps_its_record_for_when_it_is_ready
    github(mac: 'skipped', ios: 'skipped')
    @answers['pulls/7']['draft'] = true
    output, status = record('ios')
    assert status.success?, output
    assert_equal 1, lines('posts').length
    assert_includes output, 'Mark the PR ready for review'
  end

  # CI found the iOS pass before it started, and then lost the Mac job.
  def test_an_early_pass_does_not_keep_a_lost_job_from_its_own
    github(ios: 'skipped')
    output, status = record('mac')
    assert status.success?, output
    assert_equal 'actions/jobs/4/rerun --method POST', lines('posts').last
  end

  def test_x86sim_runner_checks_the_built_bundle
    root = File.join(@root, 'runner')
    app = File.join(root, 'derived/ios/Build/Products/Debug-iphonesimulator/Snip Snap iOS.app')
    share = File.join(app, 'PlugIns/SnipSnapShareExtension.appex')
    FileUtils.mkdir_p([File.join(root, 'scripts'), share])
    %w[test-ios-x86sim.sh ios-bundle-check.sh].each { |name| FileUtils.cp(File.join(__dir__, name), File.join(root, 'scripts')) }
    files = [File.join(app, 'Snip Snap iOS'), File.join(app, 'PrivacyInfo.xcprivacy')] +
            %w[Info.plist SnipSnapShareExtension PrivacyInfo.xcprivacy].map { |name| File.join(share, name) }
    FileUtils.touch(files)
    tool('x86sim', "#!/bin/bash\necho \"$@\" >> '#{@bin}/x86sim-calls'\n[[ ! -f '#{@bin}/fail' ]]\n")
    run = lambda do
      Open3.capture2e({ 'PATH' => "#{@bin}:/usr/bin:/bin", 'SNIP_SNAP_X86SIM_DEVICE' => 'phone-1', 'SNIP_SNAP_DERIVED_DATA' => File.join(root, 'derived') },
                      File.join(root, 'scripts/test-ios-x86sim.sh'))
    end
    output, status = run.call
    assert status.success?, output
    assert_equal [true, true], lines('x86sim-calls').map { |call| call.start_with?('tool xcodebuild ') && call.include?('name=phone-1') }
    files.each do |file|
      FileUtils.rm(file)
      output, status = run.call
      refute status.success?, file
      assert_includes output, 'iOS bundle check: '
      FileUtils.touch(file)
    end
    FileUtils.touch(File.join(@bin, 'fail'))
    refute run.call.last.success?
  end

  def test_needs_a_leased_simulator_where_simlock_is_installed
    tool('simlock', "#!/bin/bash\n")
    assert_nothing_recorded record('ios'), 'Lease an iPhone 18 Pro simulator', tested: false
  end
end
