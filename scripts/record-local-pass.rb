#!/usr/bin/ruby
# Runs the test groups CI selected for a PR on this Mac, from a clean checkout of the exact commit
# its newest CI run tests, and records each full pass on that commit. CI's required check accepts the
# record only for a job that got no Mac from GitHub. The code runs as you, so PRs from forks are refused.
require 'erb'
require 'fileutils'
require 'securerandom'
require 'tmpdir'
require_relative 'lost-mac-jobs'

class RecordLocalPass
  IPHONE = 'iPhone 18 Pro'.freeze
  # SnipSnapTests/TestSupport.swift skips these outside CI, because they take the keyboard.
  KEY_WINDOW_SKIP = 'Needs a real key window, which takes keyboard focus; runs on CI only.'.freeze
  # GitHub's Macs skip these too.
  EXPECTED_SKIPS = [
    KEY_WINDOW_SKIP, 'Run the signed Cloud Dev web probe.',
    'Run through scripts/cloud-dev-transport-contract.sh.', 'This simulator has no camera.'
  ].freeze
  USAGE = 'Usage: record-local-pass.rb PR [mac|policy|ios]... [--simulator UDID [--simulator-set PATH]]'.freeze

  def initialize(arguments)
    @groups = []
    until arguments.empty?
      case argument = arguments.shift
      when '--simulator' then @simulator = arguments.shift || abort(USAGE)
      when '--simulator-set' then @simulator_set = arguments.shift || abort(USAGE)
      when *LostMacJobs::RECORDS.keys then @groups << argument
      when /\A[1-9]\d*\z/ then @number ? abort(USAGE) : @number = argument
      else abort USAGE
      end
    end
    abort USAGE unless @number && (@simulator || !@simulator_set)
  end

  def run
    ENV['GITHUB_REPOSITORY'] ||= capture('git', '-C', __dir__, 'remote', 'get-url', 'origin')[%r{github\.com[:/](.+?)(?:\.git)?\z}, 1]
    @owner = LostMacJobs.api('').fetch('owner').fetch('id')
    refuse 'Only the owner of the repository can record a pass that counts.' unless
      Integer(capture(gh, 'api', 'user', '--jq', '.id')) == @owner

    find_run
    require_merge
    require_xcode
    choose_groups
    if @groups.empty?
      puts 'Nothing to record: every selected job passed or has a local pass.'
      return rerun_gate
    end

    refuse 'Lease a simulator from SimLock and pass --simulator and --simulator-set.' if
      @groups.include?('ios') && !@simulator && on_path?('simlock')
    @groups.each { |group| require_no_other_result(group) }
    test
    rerun_gate
  end

  private

  def refuse(message)
    raise LostMacJobs::Refused, message
  end

  def gh
    ENV.fetch('SNIP_SNAP_GH', 'gh')
  end

  def capture(*command)
    output, status = Open3.capture2(*command)
    refuse "#{command.first(3).join(' ')} failed." unless status.success?
    output.strip
  end

  def on_path?(name)
    ENV['PATH'].split(':').any? { |folder| File.executable?(File.join(folder, name)) }
  end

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
    branch = @base.split('/').map { |part| ERB::Util.url_encode(part) }.join('/')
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

  # A stable Xcode of the major version CI pins, and no older. A release candidate can differ from the
  # release yet names itself the same, so only a copy from the App Store, which has no others, counts.
  def require_xcode
    pins = here('show', "#{@commit}:.github/actions/xcode/action.yml").scan(%r{/Xcode_(\d+(?:\.\d+)*)\.app/}).flatten.uniq
    refuse 'CI does not pin one Xcode version.' unless pins.length == 1

    @developer = ENV['DEVELOPER_DIR'] = capture('xcode-select', '-p')
    version = capture('xcodebuild', '-version')[/\AXcode (\d+(?:\.\d+)*)$/, 1]
    refuse "Select Xcode #{pins.first} or a later release of the same major version." unless
      version && version.to_i == pins.first.to_i && Gem::Version.new(version) >= Gem::Version.new(pins.first)
    refuse 'Select an Xcode from the App Store. Betas and release candidates do not count.' unless
      @developer.end_with?('.app/Contents/Developer') && File.file?(File.join(@developer, '../_MASReceipt/receipt'))

    @xcode = "Xcode #{version}"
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
    @work = Dir.mktmpdir('snip-snap-local-pass-', File.realpath('/tmp'))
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
    remove_user_folders(@user_folders) if @user_folders
  end

  # One item at a time, because macOS lets nothing remove the TemporaryItems folder that apps use here.
  def remove_user_folders(folders)
    folders.each do |folder|
      Dir.children(folder).each { |name| FileUtils.rm_rf(File.join(folder, name)) }
      Dir.rmdir(folder) if Dir.empty?(folder)
    end
    kept = folders.select { |folder| File.exist?(folder) }
    warn "macOS kept part of #{kept.join(', ')}." unless kept.empty?
  end

  # macOS ignores TMPDIR when an app asks for its temporary folder. This suffix instead gives everything
  # the run starts new folders inside the user's own three, which are removed when it ends.
  def claim_user_folders
    @suffix = "snip-snap-#{SecureRandom.hex(4)}"
    folders = %w[DARWIN_USER_TEMP_DIR DARWIN_USER_CACHE_DIR DARWIN_USER_DIR].map { |name| File.join(capture('getconf', name), @suffix) }
    # Made here first, because macOS protects one that it makes itself from removal.
    folders.each { |folder| Dir.mkdir(folder, 0o700) }
    @user_folders = folders
  end

  def git(*arguments)
    capture('git', '-C', @source, *arguments)
  end

  def derived_data
    File.join(@work, 'derived-data')
  end

  # Nothing else from this shell reaches the build or the tests, CI included.
  def environment(group)
    kept = ENV.to_h.slice('HOME', 'USER', 'LOGNAME', 'TMPDIR')
    kept.merge!('PATH' => '/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin', 'LANG' => 'en_US.UTF-8',
                'SNIP_SNAP_DERIVED_DATA' => derived_data, 'DEVELOPER_DIR' => @developer)
    # xcodebuild hands the Mac test host only its TEST_RUNNER_ variables. A Simulator keeps its own files.
    unless group == 'ios'
      claim_user_folders unless @user_folders
      kept.merge!('TMPDIR' => @user_folders.first, 'DIRHELPER_USER_DIR_SUFFIX' => @suffix,
                  'TEST_RUNNER_DIRHELPER_USER_DIR_SUFFIX' => @suffix)
    end
    kept['SNIP_SNAP_IOS_TEST_DESTINATION'] = "platform=iOS Simulator,id=#{@simulator}" if @simulator
    kept['SIMLOCK_IOS_DEVICE_SET'] = @simulator_set if @simulator_set
    kept
  end

  # Returns what passed, for the record.
  def test_group(group)
    log = File.join(@work, "#{group}.log")
    puts "Running scripts/test.sh --#{group}-only on #{@commit}. Log: #{log}"
    child = Process.spawn(environment(group), './scripts/test.sh', "--#{group}-only",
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
    if tests_failed?(group, log)
      record(group, 'failure', 'The tests failed.')
      refuse "The #{group} tests failed."
    end
    refuse "The #{group} run ended before its tests did (#{status.exitstatus})." unless status.success?
    refuse 'The checkout changed while it was tested.' unless
      git('rev-parse', 'HEAD') == @commit && git('status', '--porcelain').empty?

    case group
    when 'policy' then 'Policy checks passed.'
    when 'mac'
      app = app_tests('mac')
      counts(app.fetch(:passed) + package_tests(log), app.fetch(:skips))
    when 'ios'
      app = app_tests('ios')
      device = app.fetch(:devices).first
      refuse "The iOS tests must run on one #{IPHONE}, as on GitHub." unless
        app.fetch(:devices).length == 1 && device.fetch('modelName') == IPHONE
      counts(app.fetch(:passed), app.fetch(:skips)) + " #{IPHONE}, iOS #{device.fetch('osVersion')}."
    end
  end

  # Only a test that ran and failed says anything about the commit; a failed build or boot may not.
  # Swift Testing starts its lines with a symbol that depends on the fonts installed.
  def tests_failed?(group, log)
    return true if File.readlines(log, encoding: 'UTF-8').any? { |line| line.scrub.start_with?('Policy checks failed', 'iOS bundle check: ') }
    return true if package_lines(log).any? do |line|
      line.match?(/Executed \d+ tests?, with (?:\d+ tests? skipped and )?[1-9]\d* failures?| Test run with \d+ tests? .*failed after |exited with unexpected signal code/i)
    end

    Dir.glob(File.join(derived_data, group, 'Logs/Test/*.xcresult')).any? { |bundle| result(bundle, 'summary').fetch('failedTests').positive? }
  end

  def counts(passed, skips)
    windows = skips.count(KEY_WINDOW_SKIP)
    only = " (#{windows} need a key window and run only on GitHub)" if windows.positive?
    "#{passed} passed, #{skips.length} skipped#{only}."
  end

  def app_tests(group)
    bundles = Dir.glob(File.join(derived_data, group, 'Logs/Test/*.xcresult'))
    refuse "Expected one #{group} test result, found #{bundles.length}." unless bundles.length == 1

    summary, tests = %w[summary tests].map { |kind| result(bundles.first, kind) }
    skips = skip_reasons(tests.fetch('testNodes'))
    unknown = skips - EXPECTED_SKIPS
    refuse "Tests skipped for a reason this script does not expect: #{unknown.uniq.join('; ')}" unless unknown.empty?
    # A test that fails as it should is a pass.
    passed = summary.fetch('passedTests') + summary.fetch('expectedFailures')
    refuse "The #{group} test result is not a full pass." unless
      summary.fetch('result') == 'Passed' && summary.fetch('failedTests').zero? && passed.positive? &&
      summary.fetch('skippedTests') == skips.length && summary.fetch('totalTestCount') == passed + skips.length
    { passed: passed, skips: skips, devices: summary.fetch('devicesAndConfigurations').map { |entry| entry.fetch('device') } }
  end

  def result(bundle, kind)
    JSON.parse(capture('xcrun', 'xcresulttool', 'get', 'test-results', kind, '--path', bundle, '--compact'))
  end

  def skip_reasons(nodes)
    nodes.flat_map do |node|
      children = node.fetch('children', [])
      next skip_reasons(children) unless node['nodeType'] == 'Test Case'
      next [] unless node['result'] == 'Skipped'

      text = children.map { |child| child.fetch('name') }.join(' ')
      [EXPECTED_SKIPS.find { |reason| text.include?(reason) } || "#{node.fetch('name')}: #{text}"]
    end
  end

  # The policy checks print beside the package tests, and the app tests come after both.
  def package_lines(log)
    File.readlines(log, encoding: 'UTF-8').map(&:scrub)
        .take_while { |line| !line.start_with?('Command line invocation:') }
        .reject { |line| line.start_with?('policy: ') }
  end

  def package_tests(log)
    lines = package_lines(log)
    xctest = lines.each_cons(2).map do |suite, total|
      total[/Executed (\d+) tests?, with 0 failures/, 1] if suite.match?(/\ATest Suite 'All tests' passed at /)
    end
    refuse 'A package test skipped.' if lines.any? { |line| line.match?(/: Test skipped|\A\S+ Test .* skipped/) }
    swift_testing = lines.map { |line| line[/ Test run with (\d+) tests? in \d+ suites? passed /, 1] }
    counted = (xctest + swift_testing).compact.map(&:to_i).sum
    refuse 'The log shows no package tests.' unless counted.positive?
    counted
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
