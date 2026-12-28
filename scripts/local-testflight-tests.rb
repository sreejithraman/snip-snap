# Most of the time goes to starting processes, so run a few tests at once.
ENV['N'] ||= '4'
require 'minitest/autorun'
require 'fileutils'
require 'json'
require 'open3'
require 'tmpdir'
require 'yaml'

require_relative 'local-testflight'

# Runs the local delivery against a stand-in repository, GitHub, Apple and Xcode.
class LocalTestFlightTest < Minitest::Test
  parallelize_me!

  TESTS, MATRIX = LocalTestFlight::TESTS.keys
  UPLOAD = LocalTestFlight::UPLOAD
  LOST = [{ message: LostMacJobs::LOST }].freeze

  FAKE_GH = <<~'RUBY'.freeze
    #!/usr/bin/ruby --disable-gems
    require 'json'
    here = File.dirname(__FILE__)
    answers = JSON.parse(File.read(File.join(here, 'answers.json')))
    path = ARGV.fetch(1)
    if path == 'user'
      puts answers.fetch('user')
      exit
    end
    path = path.delete_prefix('repos/example/app').delete_prefix('/')
    if ARGV.include?('-f')
      File.open(File.join(here, 'log'), 'a') { |file| file.puts("claim #{ARGV.drop(2).join(' ')}") }
      abort 'HTTP 422' if File.exist?(File.join(here, 'refuse-claim'))
      later = File.join(here, 'after-claim.json')
      File.rename(later, File.join(here, 'answers.json')) if File.exist?(later)
      puts '{}'
      exit
    end
    key = path.split('?').first.to_s
    key += "?#{path[/status=\w+/]}" if path.include?('status=')
    abort 'HTTP 404' unless answers.key?(key)
    puts JSON.generate(answers.fetch(key))
  RUBY
  # Every stand-in command writes what it was asked to do, in order.
  LOGGED = %(#!/bin/bash\nbin="$(cat .fixture)"\n).freeze
  XCODEBUILD = <<~'BASH'.freeze
    #!/bin/bash
    if [[ "$1" == -version ]]; then printf 'Xcode %s\nBuild version 1\n' "$(cat "${0%/*}/xcode")"; exit; fi
    echo "xcodebuild $1" >> "${0%/*}/log"
    env > "${0%/*}/export-environment"
    while (( $# )); do
        [[ "$1" != -exportPath ]] || out="$2"
        [[ "$1" != -exportOptionsPlist ]] || cp "$2" "${0%/*}/options"
        shift
    done
    [[ ! -f "${0%/*}/fail-export" ]] || exit 1
    mkdir -p "$out"; touch "$out/App.ipa"
  BASH
  TESTFLIGHT = LOGGED + <<~'BASH'.freeze
    echo "testflight $1 $3 confirmed=${SNIP_SNAP_CONFIRM_TESTFLIGHT_UPLOAD:-no}" >> "$bin/log"
    env > "$bin/testflight-environment"
    [[ ! -f "$bin/fail-$1" ]] || exit 1
    [[ "$1" != archive ]] || mkdir -p "$SNIP_SNAP_TESTFLIGHT_DIR/SnipSnap-iOS.xcarchive/dSYMs"
    [[ -f Config/TestFlight.entitlements && -f Config/Local.xcconfig ]]
  BASH
  RUNNER = <<~'RUBY'.freeze
    require File.join(ARGV.shift, 'local-testflight')
    apple = Object.new
    def apple.highest_build(bundle_id:)
      File.write(File.join(ENV.fetch('FIXTURE'), 'asked-apple'), bundle_id)
      Integer(File.read(File.join(ENV.fetch('FIXTURE'), 'apple')))
    end
    begin
      LocalTestFlight.new(ARGV.dup, apple: File.exist?(File.join(ENV.fetch('FIXTURE'), 'apple')) ? apple : nil).run
    rescue LostMacJobs::Refused, LostMacJobs::Unanswered, KeyError => error
      abort "error: #{error.message}"
    end
  RUBY

  def setup
    @root = File.realpath(Dir.mktmpdir('snip-snap-local-testflight-tests-'))
    @bin = File.join(@root, 'bin')
    @repo = File.join(@root, 'repo')
    @origin = File.join(@root, 'origin.git')
    FileUtils.mkdir_p([@bin, File.join(@repo, 'scripts'), File.join(@repo, 'Config'), File.join(@repo, '.github/actions/xcode')])
    tools
    repository
    write('apple', '404')
    @candidates = [workflow_run(30, 389, 'failure', 'push', '2026-01-02T10:00:00Z')]
    @jobs = { 30 => [job(1, TESTS, nil, 'cancelled'), job(2, MATRIX, 'Mac', 'success')] }
    @deliveries = [workflow_run(51, 415, 'skipped', 'workflow_run', '2026-01-02T10:20:00Z'), workflow_run(50, 414, 'success', 'workflow_run', '2026-01-01T10:00:00Z')]
    @jobs[51] = [job(5, UPLOAD, nil, 'skipped')]
    @jobs[50] = [job(6, UPLOAD, 'Mac', 'success')]
    @notes = { 1 => LOST }
    @user = 42
    @active = {}
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def write(name, text = '')
    File.write(File.join(@bin, name), text)
  end

  def tool(path, text)
    File.write(path, text)
    File.chmod(0o755, path)
  end

  def tools
    write('xcode', '27.3')
    write('runner.rb', RUNNER)
    tool(File.join(@bin, 'gh'), FAKE_GH)
    # The system's git on a Mac runs through the selected Xcode, and this one is empty.
    tool(File.join(@bin, 'git'), "#!/bin/bash\nunset DEVELOPER_DIR\nexec /usr/bin/git \"$@\"\n")
    tool(File.join(@bin, 'xcodebuild'), XCODEBUILD)
    tool(File.join(@bin, 'xcode-select'), "#!/bin/bash\necho '#{@bin}/Xcode.app/Contents/Developer'\n")
    FileUtils.mkdir_p([File.join(@bin, 'Xcode.app/Contents/_MASReceipt'), File.join(@bin, 'Xcode.app/Contents/Developer')])
    write('Xcode.app/Contents/_MASReceipt/receipt')
    tool(File.join(@bin, 'zsh'), "#!/bin/bash\necho upload > \"$4\"\n")
    tool(File.join(@bin, 'plutil'), <<~'BASH')
      #!/bin/bash
      case "$1 $2" in
      '-replace destination') [[ -f "${0%/*}/keep-upload" ]] || echo "$4" > "$5" ;;
      '-extract destination') cat "$4" ;;
      *) echo org.example.app ;;
      esac
    BASH
    tool(File.join(@bin, 'ditto'), <<~'BASH')
      #!/bin/bash
      if [[ "$1" == -x ]]; then mkdir -p "$4/Payload/Snip Snap iOS.app/PlugIns"; else cp -R "$1" "$2"; fi
    BASH
    tool(File.join(@bin, 'codesign'), <<~'BASH')
      #!/bin/bash
      if [[ "$2" == -vv ]]; then cat "${0%/*}/authority" >&2; else cat "${0%/*}/entitlements"; fi
    BASH
    tool(File.join(@bin, 'security'), "#!/bin/bash\ncat \"${0%/*}/profile\"\n")
    write('authority', "Authority=Apple Distribution: Example\n")
    write('entitlements', '<key>aps-environment</key><string>production</string><key>get-task-allow</key><false/>')
    write('profile', '<key>Name</key>')
  end

  def git(*arguments, at: @repo)
    output, status = Open3.capture2e('git', '-C', at, '-c', 'user.name=Test', '-c', 'user.email=test@example.invalid',
                                     '-c', 'commit.gpgsign=false', *arguments)
    raise output unless status.success?
    output.strip
  end

  def repository
    scripts = File.join(@repo, 'scripts')
    %w[local-testflight.rb local-xcode.rb lost-mac-jobs.rb].each { |name| FileUtils.cp(File.join(__dir__, name), scripts) }
    tool(File.join(scripts, 'testflight.sh'), TESTFLIGHT)
    %w[test build-matrix].each do |name|
      tool(File.join(scripts, "#{name}.sh"), LOGGED + <<~BASH)
        echo "#{name} ${SNIP_SNAP_IOS_TEST_DESTINATION:-}" >> "$bin/log"
        [[ ! -f Config/Local.xcconfig ]] || exit 3
        [[ ! -f "$bin/edit" ]] || echo changed > README
        [[ ! -f "$bin/fail-#{name}" ]]
      BASH
    end
    tool(File.join(scripts, 'release-build-number.sh'), "#!/bin/bash\necho $(( $1 + 6 ))\n")
    File.write(File.join(scripts, 'ci-changes.rb'), "puts File.exist?(File.join(File.read('.fixture'), 'stale')) ? 'current=false' : 'current=true'\n")
    File.write(File.join(scripts, 'release-notes.rb'), "require 'fileutils'\nFileUtils.mkdir_p(ARGV.last)\nFile.write(File.join(ARGV.last, 'notes'), ARGV[4])\n")
    File.write(File.join(scripts, 'testflight-notes.rb'), <<~'RUBY')
      here = File.read('.fixture')
      File.write(File.join(here, 'log'), "notes #{ARGV.first(3).join(' ')} #{ENV['SHOWROOM_APPLE_KEY_PATH']}\n", mode: 'a')
      exit !File.exist?(File.join(here, 'fail-notes'))
    RUBY
    File.write(File.join(@repo, 'Config/release.json'), '{"version":"0.7.0"}')
    File.write(File.join(@repo, '.fixture'), @bin)
    File.write(File.join(@repo, '.gitignore'), "/Config/Local.xcconfig\n/Config/TestFlight.entitlements\n/artifacts/\n")
    File.write(File.join(@repo, '.github/actions/xcode/action.yml'), "run: /Applications/Xcode_27.1.app/Contents/Developer\n")
    git('init', '-q', '--initial-branch=main')
    git('add', '.')
    git('commit', '-qm', 'Tested')
    @commit = git('rev-parse', 'HEAD')
    git('clone', '-q', '--bare', @repo, @origin, at: @root)
    git('remote', 'add', 'origin', @origin)
    %w[Local.xcconfig TestFlight.entitlements].each { |name| File.write(File.join(@repo, 'Config', name), name) }
    # The checkout runs the committed stand-in, and the delivery loads this one.
    FileUtils.cp(File.join(__dir__, 'testflight-notes.rb'), scripts)
  end

  def workflow_run(id, number, conclusion, event, created, head: @commit, status: 'completed')
    { id: id, run_number: number, status: status, conclusion: conclusion, event: event, created_at: created, head_sha: head,
      head_repository: { full_name: 'example/app' } }
  end

  def job(id, name, machine, conclusion, attempt: 1)
    { id: id, name: name, runner_name: machine.to_s, steps: machine ? [{}] : [], conclusion: conclusion, run_attempt: attempt }
  end

  def answers
    result = { 'user' => @user, '' => { owner: { id: 42 } },
               'actions/workflows/beta-candidate.yml/runs' => { total_count: @candidates.length, workflow_runs: @candidates },
               'actions/workflows/beta.yml/runs' => { total_count: @total || @deliveries.length, workflow_runs: @deliveries } }
    %w[queued in_progress waiting pending requested].each { |status| result["actions/workflows/beta.yml/runs?status=#{status}"] = { total_count: @active.fetch(status, 0) } }
    @jobs.each { |id, jobs| result["actions/runs/#{id}/jobs"] = { total_count: jobs.length, jobs: jobs } }
    @notes.each { |id, notes| result["check-runs/#{id}/annotations"] = notes }
    JSON.generate(result)
  end

  def deliver(*arguments, environment: {})
    write('answers.json', answers)
    env = { 'PATH' => "#{@bin}:/usr/bin:/bin", 'FIXTURE' => @bin, 'GITHUB_REPOSITORY' => 'example/app', 'SNIP_SNAP_RETRY_SECONDS' => '0',
            'SNIP_SNAP_CI_WEB_API_TOKEN' => 'web', 'HOME' => @root, 'STRAY' => 'yes', 'SHOWROOM_APPLE_KEY_PATH' => 'key' }.merge(environment)
    Open3.capture2e(env, '/usr/bin/ruby', File.join(@bin, 'runner.rb'), File.join(@repo, 'scripts'), *arguments, unsetenv_others: true)
  end

  def log
    path = File.join(@bin, 'log')
    File.exist?(path) ? File.readlines(path, chomp: true) : []
  end

  def refuses(reason, *arguments, environment: {})
    output, status = deliver(*arguments, environment: environment)
    refute status.success?, output
    assert_includes output, reason
    refute log.any? { |line| line.start_with?('testflight upload') }, log.inspect
    assert_no_leftovers
    output
  end

  def refuses_before_building(reason, *arguments, environment: {})
    refuses(reason, *arguments, environment: environment)
    assert_empty log
  end

  def assert_no_leftovers
    refute_includes git('status', '--porcelain'), 'artifacts'
    # The stand-ins receive their folder's path through TMPDIR.
    path = File.join(@bin, 'testflight-environment')
    return unless File.exist?(path)

    refute File.exist?(File.read(path)[/^TMPDIR=(.*)$/, 1])
  end

  def claim(build, commit = @commit)
    git('update-ref', "refs/tags/local-testflight-#{build}", commit, at: @origin)
  end

  def test_by_default_it_tests_archives_signs_and_uploads_nothing
    output, status = deliver
    assert status.success?, output
    assert_equal ['test ', 'testflight archive 421 confirmed=no', 'xcodebuild -exportArchive', 'testflight validate 421 confirmed=no'], log
    assert_equal "export\n", File.read(File.join(@bin, 'options'))
    assert_includes output, 'Build 421 is signed and ready. Nothing was uploaded.'
    assert_equal 'org.example.app', File.read(File.join(@bin, 'asked-apple'))
    %w[testflight-environment export-environment].each do |name|
      refute_match(/STRAY|SHOWROOM/, File.read(File.join(@bin, name)))
    end
    assert_no_leftovers
  end

  def test_an_upload_claims_the_build_first
    output, status = deliver('--upload', '421')
    assert status.success?, output
    assert_equal ["claim -f ref=refs/tags/local-testflight-421 -f sha=#{@commit}", 'testflight upload 421 confirmed=YES',
                  'notes org.example.app 0.7.0 421 key'], log.last(3)
    assert File.directory?(File.join(@repo, 'artifacts/local-testflight-421/SnipSnap-iOS.xcarchive/dSYMs'))
    assert_no_leftovers
  end

  def test_an_upload_needs_the_exact_number_of_a_skipped_delivery
    refuses_before_building('Build 420 does not belong to a skipped Beta delivery.', '--upload', '420')
    refuses_before_building('Build 999 does not belong to a skipped Beta delivery.', '--upload', '999')
    refuses_before_building('Usage:', '--upload')
    refuses_before_building('Usage:', '--upload', 'yes')
    refuses_before_building('Usage:', 'upload')
  end

  def test_a_failed_note_does_not_hide_the_upload
    write('fail-notes')
    output, status = deliver('--upload', '421')
    refute status.success?
    assert_includes output, 'Apple received build 421.'
    assert_includes output, 'The build is uploaded, but its What to Test text is not set.'
  end

  def test_a_failed_or_unknown_upload_keeps_its_claim
    write('fail-upload')
    output, status = deliver('--upload', '421')
    refute status.success?
    assert_includes output, 'Build 421 counts as used.'
    assert_equal 1, log.grep(/\Aclaim/).length
  end

  def test_nothing_uploads_without_the_claim
    write('refuse-claim')
    refuses('GitHub did not answer git/refs', '--upload', '421')
  end

  def test_a_github_delivery_that_starts_meanwhile_stops_the_upload
    @active = { 'in_progress' => 1 }
    write('after-claim.json', answers)
    @active = {}
    refuses('A Beta delivery is running on GitHub. Build 421 counts as used.', '--upload', '421')
  end

  def test_a_commit_or_number_is_never_delivered_twice
    claim(419)
    refuses_before_building('Build 419 of this commit was already delivered locally.')
  end

  def test_a_number_is_never_used_twice
    git('commit', '-q', '--allow-empty', '-m', 'Older')
    other = git('rev-parse', 'HEAD')
    git('push', '-q', 'origin', "#{other}:refs/tags/local-testflight-421")
    refuses_before_building('Build 421 was already delivered locally')
  end

  def test_a_published_beta_blocks_its_number
    git('update-ref', 'refs/tags/v0.7.0-beta.421', @commit, at: @origin)
    refuses_before_building('Build 421 was already published.')
  end

  def test_apple_has_the_last_word_on_numbers
    write('apple', '421')
    refuses('Apple already has build 421.', '--upload', '421')
    assert_empty log.grep(/claim/)
  end

  def test_without_a_key_only_an_upload_is_refused
    File.delete(File.join(@bin, 'apple'))
    output, status = deliver
    assert status.success?, output
    assert_includes output, 'Apple was not asked'
    refuses('Missing SHOWROOM_APPLE_KEY_ID, SHOWROOM_APPLE_ISSUER_ID.', '--upload', '421')
  end

  def test_only_the_owner_can_deliver
    @user = 7
    refuses_before_building('Only the owner of the repository can deliver a beta.')
  end

  def test_missing_inputs_are_named
    File.delete(File.join(@repo, 'Config/TestFlight.entitlements'))
    refuses_before_building('Missing Config/TestFlight.entitlements, SNIP_SNAP_CI_WEB_API_TOKEN.', environment: { 'SNIP_SNAP_CI_WEB_API_TOKEN' => '' })
  end

  def test_the_xcode_must_match_ci
    write('xcode', '27.0')
    refuses_before_building('Select Xcode 27.1 or a later release')
  end

  def test_only_current_main_is_delivered
    write('stale')
    refuses_before_building('main has newer changes')
  end

  def test_a_failure_on_github_blocks
    @jobs[30][1] = job(2, MATRIX, 'Mac', 'failure')
    refuses_before_building("#{MATRIX} did not pass on GitHub")
  end

  def test_a_failure_on_github_still_blocks_after_a_lost_retry
    @jobs[30] = [job(3, TESTS, 'Mac', 'failure'), job(2, MATRIX, 'Mac', 'success'), job(1, TESTS, nil, 'cancelled', attempt: 2)]
    refuses_before_building("#{TESTS} did not pass on GitHub")
  end

  def test_a_job_someone_cancelled_does_not_count_as_lost
    @notes = { 1 => [{ message: 'The run was canceled by @someone.' }] }
    refuses_before_building("#{TESTS} did not wait for a Mac on GitHub")
  end

  def test_a_candidate_still_running_blocks
    @candidates << workflow_run(31, 390, nil, 'workflow_dispatch', '2026-01-02T11:00:00Z', status: 'in_progress')
    @jobs[31] = []
    refuses_before_building('GitHub is still testing')
  end

  def test_a_pull_request_run_is_no_candidate
    @candidates = [workflow_run(30, 389, 'success', 'pull_request', '2026-01-02T10:00:00Z')]
    refuses_before_building('There is no Beta candidate on main.')
  end

  def test_both_lost_jobs_run_here_on_the_leased_simulator
    @jobs[30][1] = job(2, MATRIX, nil, 'cancelled')
    @notes[2] = LOST
    output, status = deliver('--simulator', 'SIM')
    assert status.success?, output
    assert_equal ['test platform=iOS Simulator,id=SIM', 'build-matrix platform=iOS Simulator,id=SIM'], log.first(2)
  end

  def test_simlock_needs_a_leased_simulator
    tool(File.join(@bin, 'simlock'), "#!/bin/bash\n")
    refuses_before_building('Lease a simulator from SimLock')
  end

  def test_a_local_test_failure_blocks_and_keeps_its_log
    write('fail-test')
    refuses('The test step failed.')
    assert_equal ['test '], log
    assert File.file?(File.join(@repo, 'artifacts/local-testflight-logs/test.log'))
  end

  def test_tests_that_change_the_checkout_block
    write('edit')
    refuses('The checkout changed.')
    assert_equal ['test '], log
  end

  def passed_on_github
    @candidates[0][:conclusion] = 'success'
    @jobs[30][0] = job(1, TESTS, 'Mac', 'success')
  end

  def test_a_lost_upload_of_a_tested_commit_is_delivered_without_testing_again
    passed_on_github
    @deliveries.unshift(workflow_run(52, 416, 'failure', 'workflow_run', '2026-01-02T12:00:00Z'))
    @jobs[52] = [job(7, UPLOAD, nil, 'cancelled')]
    @notes[7] = LOST
    output, status = deliver
    assert status.success?, output
    assert_equal 'testflight archive 421 confirmed=no', log.first
  end

  def test_github_goes_first_when_it_can_still_deliver
    passed_on_github
    refuses_before_building('can still deliver it')
  end

  def test_an_upload_job_that_got_a_mac_counts_as_an_upload
    @deliveries.unshift(workflow_run(52, 416, 'failure', 'workflow_run', '2026-01-02T12:00:00Z'))
    @jobs[52] = [job(7, UPLOAD, 'Mac', 'failure'), job(8, UPLOAD, nil, 'cancelled', attempt: 2)]
    refuses_before_building('GitHub may already have uploaded build 422.')
  end

  def test_an_older_commit_with_a_newer_number_blocks
    @deliveries = [workflow_run(52, 416, 'failure', 'workflow_run', '2026-01-02T09:00:00Z'), *@deliveries]
    @jobs[52] = [job(7, UPLOAD, nil, 'cancelled')]
    refuses_before_building('GitHub can still upload build 422 of an older commit.')
  end

  def test_an_active_delivery_blocks
    @active = { 'waiting' => 1 }
    refuses_before_building('A Beta delivery is running on GitHub.')
  end

  def test_a_truncated_list_of_deliveries_blocks
    @total = 300
    @deliveries.pop
    refuses_before_building('is too old.')
  end

  def test_an_export_that_would_upload_never_starts
    write('keep-upload')
    refuses('The export would upload.')
    assert_empty log.grep(/xcodebuild/)
  end

  def test_the_signature_must_be_for_the_app_store
    { 'authority' => ["Authority=Apple Development: Example\n", 'is not signed for distribution'],
      'profile' => ['<key>ProvisionedDevices</key>', 'a profile that is not for the App Store'],
      'entitlements' => ['<key>get-task-allow</key><true/>', 'allows debugging'] }.each do |name, (text, reason)|
      before = File.read(File.join(@bin, name))
      write(name, text)
      refuses(reason)
      write(name, before)
    end
    write('entitlements', '<key>aps-environment</key><string>development</string>')
    refuses('does not use production push')
  end

  def test_failed_steps_block
    %w[archive validate].each do |action|
      write("fail-#{action}")
      refuses(action == 'archive' ? 'The archive failed.' : 'The signed app is not valid.')
      File.delete(File.join(@bin, "fail-#{action}"))
    end
    write('fail-export')
    refuses('The export step failed.')
  end

  def delivered(build, commit)
    Open3.capture2e({ 'PATH' => "#{@bin}:/usr/bin:/bin" }, '/usr/bin/ruby', File.join(@repo, 'scripts/local-testflight.rb'), 'delivered', build.to_s, commit)
  end

  # Runs the step that Beta delivery runs just before it uploads.
  def github_uploads?(build, commit)
    workflow = YAML.load_file(File.expand_path('../.github/workflows/beta.yml', __dir__))
    steps = workflow.fetch('jobs').fetch('ios-upload').fetch('steps')
    index = steps.index { |step| step['id'] == 'upload' }
    environment = { 'PATH' => "#{@bin}:/usr/bin:/bin", 'SNIP_SNAP_BUILD_NUMBER' => build.to_s, 'SOURCE_SHA' => commit }
    output, status = Open3.capture2e(environment, '/bin/bash', '-e', '-c', steps.fetch(index - 1).fetch('run'), chdir: @repo)
    [status.success?, output]
  end

  def test_github_refuses_what_was_delivered_locally
    assert_equal [true, ''], github_uploads?(422, @commit)
    claim(421)
    other = 'a' * 40
    assert_equal [false, "::error::Build 421 of this commit was already delivered locally.\n"], github_uploads?(430, @commit)
    [420, 421].each do |build|
      assert_equal [false, "::error::Build 421 was already delivered locally, so build #{build} is too old.\n"], github_uploads?(build, other)
    end
    assert_equal [true, ''], github_uploads?(422, other)
  end

  def test_github_refuses_when_the_claims_cannot_be_read
    FileUtils.rm_rf(@origin)
    refute github_uploads?(422, @commit).first
    refute delivered(422, @commit).last.success?
  end
end
