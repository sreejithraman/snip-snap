require 'fileutils'
require 'securerandom'
require_relative 'lost-mac-jobs'

# Apple's tools and the sources write UTF-8, whatever the caller's locale.
Encoding.default_external = Encoding::UTF_8

# What the scripts share that do GitHub's Mac work here. They set @work, and @simulator and @simulator_set
# if a simulator was named.
module LocalRun
  IPHONE = 'iPhone 18 Pro'.freeze
  # SnipSnapTests/TestSupport.swift skips these outside CI, because they take the keyboard.
  KEY_WINDOW_SKIP = 'Needs a real key window, which takes keyboard focus; runs on CI only.'.freeze
  # GitHub's Macs skip these too.
  EXPECTED_SKIPS = [
    KEY_WINDOW_SKIP, 'Run the signed Cloud Dev web probe.',
    'Run through scripts/cloud-dev-transport-contract.sh.', 'This simulator has no camera.'
  ].freeze

  private

  def refuse(message)
    raise LostMacJobs::Refused, message
  end

  def gh
    ENV.fetch('SNIP_SNAP_GH', 'gh')
  end

  def capture(*command, **options)
    output, status = Open3.capture2(*command, **options)
    refuse "#{command.first(3).join(' ')} failed." unless status.success?
    output.strip
  end

  def on_path?(name)
    ENV['PATH'].split(':').any? { |folder| File.executable?(File.join(folder, name)) }
  end

  # A stable Xcode of the major version CI pins, and no older. A release candidate can differ from the
  # release yet names itself the same, so only a copy from the App Store, which has no others, counts.
  # Takes the text of .github/actions/xcode/action.yml and returns the name of the Xcode it selected.
  def select_xcode(pinned)
    pins = pinned.scan(%r{/Xcode_(\d+(?:\.\d+)*)\.app/}).flatten.uniq
    refuse 'CI does not pin one Xcode version.' unless pins.length == 1

    developer = ENV['DEVELOPER_DIR'] = capture('xcode-select', '-p')
    version = capture('xcodebuild', '-version')[/\AXcode (\d+(?:\.\d+)*)$/, 1]
    refuse "Select Xcode #{pins.first} or a later release of the same major version." unless
      version && version.to_i == pins.first.to_i && Gem::Version.new(version) >= Gem::Version.new(pins.first)
    refuse 'Select an Xcode from the App Store. Betas and release candidates do not count.' unless
      developer.end_with?('.app/Contents/Developer') && File.file?(File.join(developer, '../_MASReceipt/receipt'))

    "Xcode #{version}"
  end

  # Its xcodebuild stands in for the Xcode it names, so the record names x86Sim.
  def select_x86sim
    refuse 'x86sim is not on PATH.' unless on_path?('x86sim')
    version = capture('x86sim', '--version')[/\Ax86Sim (\d+(?:\.\d+)*)/, 1]
    refuse 'x86sim does not name its version.' unless version

    "x86Sim #{version}"
  end

  def require_lease
    refuse "Lease an #{IPHONE} simulator from SimLock and pass --simulator and --simulator-set." if !@simulator && !@x86sim && on_path?('simlock')
  end

  # One item at a time, because macOS lets nothing remove the TemporaryItems folder that apps use here.
  def empty_user_folders
    return unless @user_folders

    @user_folders.each do |folder|
      Dir.children(folder).each { |name| FileUtils.rm_rf(File.join(folder, name)) }
      Dir.rmdir(folder) if Dir.empty?(folder)
    rescue SystemCallError
      # Cleaning up may not hide how the run ended.
      next
    end
    kept = @user_folders.select { |folder| File.exist?(folder) }
    warn "macOS kept part of #{kept.join(', ')}." unless kept.empty?
  end

  # macOS ignores TMPDIR when an app asks for its temporary folder. This suffix instead gives everything
  # the run starts new folders inside the user's own three, which are emptied when it ends.
  def claim_user_folders
    @suffix = "snip-snap-#{SecureRandom.hex(4)}"
    folders = %w[DARWIN_USER_TEMP_DIR DARWIN_USER_CACHE_DIR DARWIN_USER_DIR].map { |name| File.join(capture('getconf', name), @suffix) }
    # Made here first, because macOS protects one that it makes itself from removal.
    folders.each { |folder| Dir.mkdir(folder, 0o700) }
    @user_folders = folders
  end

  def derived_data
    File.join(@work, 'derived-data')
  end

  # Nothing else from this shell reaches the build or the tests, CI included.
  def test_environment(group)
    if @x86sim
      return ENV.to_h.slice('HOME', 'USER', 'LOGNAME', 'PATH', 'XDG_RUNTIME_DIR', 'DBUS_SESSION_BUS_ADDRESS')
                .merge('LANG' => 'en_US.UTF-8', 'SNIP_SNAP_DERIVED_DATA' => derived_data, 'SNIP_SNAP_X86SIM_DEVICE' => @x86sim)
    end

    kept = ENV.to_h.slice('HOME', 'USER', 'LOGNAME', 'TMPDIR')
    kept.merge!('PATH' => '/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin', 'LANG' => 'en_US.UTF-8',
                'SNIP_SNAP_DERIVED_DATA' => derived_data, 'DEVELOPER_DIR' => ENV.fetch('DEVELOPER_DIR'))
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

  # What a full pass of a group ran. Refuses anything less.
  def full_pass(group, log)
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
    # Without a device's name, x86Sim would read the bundle in any booted one, another run's included.
    reader = @x86sim ? ['x86sim', '--phone', @x86sim, 'xcresulttool'] : %w[xcrun xcresulttool]
    JSON.parse(capture(*reader, 'get', 'test-results', kind, '--path', bundle, '--compact'))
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
end
