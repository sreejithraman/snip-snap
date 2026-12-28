#!/usr/bin/ruby
# Builds the iOS beta here when GitHub has no Mac for it, from the commit that Beta delivery would ship.
# It stops before uploading unless --upload names the build. An upload first claims its build number and
# commit with a public tag, which `delivered` reads for Beta delivery. A claim is never taken back.
require 'net/http'
require 'time'
require 'tmpdir'
require_relative 'local-run'
require_relative 'testflight-notes'

class LocalTestFlight
  include LocalRun

  CLAIM = 'local-testflight-'.freeze
  # The Mac jobs of the Beta candidate workflow. They run scripts/test.sh and scripts/build-matrix.sh.
  TESTS = 'Test beta candidate'.freeze
  MATRIX = 'Build beta candidate matrix'.freeze
  UPLOAD = 'Upload internal TestFlight beta'.freeze
  APPLE_KEY = %w[SHOWROOM_APPLE_KEY_PATH SHOWROOM_APPLE_KEY_ID SHOWROOM_APPLE_ISSUER_ID].freeze
  WEB_CLIENT = 'SNIP_SNAP_CI_WEB_API_TOKEN'.freeze
  CONFIG = %w[Local.xcconfig TestFlight.entitlements].freeze
  APP = 'Products/Applications/Snip Snap iOS.app'.freeze
  SHARE = 'PlugIns/SnipSnapShareExtension.appex'.freeze
  USAGE = 'Usage: local-testflight.rb [--upload BUILD] [--simulator UDID [--simulator-set PATH]]'.freeze

  # Why this build of this commit must not be uploaded, or nil. Apple takes each number once, and testers
  # get the highest, so a lower number would arrive too late. `own` is the caller's own claim.
  def self.delivered(build, commit, own: nil)
    output, status = Open3.capture2('git', '-C', __dir__, 'ls-remote', '--tags', 'origin', "refs/tags/#{CLAIM}*")
    raise LostMacJobs::Refused, 'Could not read which builds were delivered locally.' unless status.success?

    claims = output.lines.map do |line|
      sha, tag = line.chomp.split("\trefs/tags/")
      number = tag[/\A#{CLAIM}([1-9]\d*)\z/, 1]
      raise LostMacJobs::Refused, "The tag #{tag} is not a valid claim of a local delivery. Correct it first." unless number

      [Integer(number), sha]
    end.to_h
    claims.delete(own)
    same = claims.key(commit)
    return "Build #{same} of this commit was already delivered locally." if same

    "Build #{claims.keys.max} was already delivered locally, so build #{build} is too old." if claims.any? && claims.keys.max >= build
  end

  def initialize(arguments, apple: nil)
    until arguments.empty?
      case arguments.shift
      when '--upload' then @upload = Integer(arguments.shift.to_s[/\A[1-9]\d*\z/] || abort(USAGE))
      when '--simulator' then @simulator = arguments.shift || abort(USAGE)
      when '--simulator-set' then @simulator_set = arguments.shift || abort(USAGE)
      else abort USAGE
      end
    end
    abort USAGE if @simulator_set && !@simulator
    @apple = apple
    @tested = {}
  end

  def run
    ENV['GITHUB_REPOSITORY'] ||= capture('git', '-C', __dir__, 'remote', 'get-url', 'origin')[%r{github\.com[:/](.+?)(?:\.git)?\z}, 1]
    refuse 'Only the owner of the repository can deliver a beta.' unless
      Integer(capture(gh, 'api', 'user', '--jq', '.id')) == LostMacJobs.api('').fetch('owner').fetch('id')
    require_inputs

    @work = Dir.mktmpdir('snip-snap-local-testflight-', File.realpath('/tmp'))
    begin
      check_out
      LostMacJobs.asking { check }
      puts "Build #{@build} of #{@commit}, with #{@xcode}."
      require_simulator if @untested.include?(TESTS)
      @untested.each { |name| name == TESTS ? test : build_matrix }
      @ran = @untested
      build
      check_web_client
      check_apple
      @upload ? upload : puts("Build #{@build} is signed. Nothing was uploaded.")
      @tested.each { |name, passed| puts "Tested here: #{name}: #{passed}" }
    rescue StandardError
      keep_logs
      raise
    ensure
      empty_user_folders
      FileUtils.rm_rf(@work)
    end
  end

  private

  def require_inputs
    missing = CONFIG.reject { |name| File.file?(File.join(config, name)) }.map { |name| "Config/#{name}" }
    missing << WEB_CLIENT if ENV[WEB_CLIENT].to_s.empty?
    unset = APPLE_KEY.select { |name| ENV[name].to_s.empty? }
    missing.concat(unset) if unset.length < APPLE_KEY.length
    refuse "Missing #{missing.join(', ')}. See docs/testflight-setup.md." unless missing.empty?
    refuse "#{WEB_CLIENT} is not a CloudKit web client value." if @upload && !web_client_format?
  end

  # Apple's build list and the What to Test text need the key. The upload itself uses the account in Xcode.
  def apple_key?
    @apple || !ENV[APPLE_KEY.first].to_s.empty?
  end

  def web_client_format?
    ENV.fetch(WEB_CLIENT).match?(/\A[0-9A-Za-z]{64}\z/)
  end

  def require_simulator
    require_lease
    return unless @simulator

    set = @simulator_set || File.expand_path('~/Library/Developer/CoreSimulator/Devices')
    model = capture('plutil', '-extract', 'deviceType', 'raw', File.join(set, @simulator, 'device.plist'))
    refuse "The simulator must be an #{IPHONE}, as on GitHub." unless model.end_with?(".#{IPHONE.tr(' ', '-')}")
  end

  def config
    File.expand_path('../Config', __dir__)
  end

  def source
    File.join(@work, 'source')
  end

  def release
    File.join(@work, 'release')
  end

  def archive
    File.join(release, 'SnipSnap-iOS.xcarchive')
  end

  def git(*arguments)
    capture('git', '-C', source, *arguments)
  end

  def workflow_runs(workflow, filter)
    LostMacJobs.api("actions/workflows/#{workflow}/runs?#{filter}")
  end

  # Runs of a real candidate: a push to main or a dispatch on it.
  def candidates(filter)
    answer = workflow_runs('beta-candidate.yml', "branch=main&#{filter}&per_page=100")
    answer.fetch('workflow_runs').select do |run|
      %w[push workflow_dispatch].include?(run.fetch('event')) && run.fetch('head_repository').fetch('full_name') == LostMacJobs.repository
    end
  end

  def check_out
    newest = LostMacJobs.asking { candidates('').max_by { |run| run.fetch('run_number') } }
    refuse 'There is no Beta candidate on main.' unless newest
    @commit = newest.fetch('head_sha')
    capture('git', 'clone', '--quiet', '--no-checkout', capture('git', '-C', __dir__, 'remote', 'get-url', 'origin'), source)
    git('checkout', '--quiet', '--detach', @commit)
    @xcode = select_xcode(File.read(File.join(source, '.github/actions/xcode/action.yml')))
  end

  def check
    require_current
    check_candidate
    check_deliveries
    claimed = self.class.delivered(@build, @commit)
    refuse claimed if claimed
    betas = git('ls-remote', '--tags', 'origin', 'refs/tags/v*-beta.*').scan(/-beta\.(\d+)/).flatten.map(&:to_i)
    refuse "Build #{betas.max} was already published." if betas.any? && betas.max >= @build
  end

  # The same test Beta delivery uses: no later commit on main changed what the app is built from.
  def require_current
    git('fetch', '--quiet', '--no-tags', 'origin', 'main')
    current = capture('/usr/bin/ruby', 'scripts/ci-changes.rb', 'current', @commit, 'FETCH_HEAD', chdir: source)
    refuse 'main has newer changes that no Beta candidate has tested.' unless current == 'current=true'
  end

  # GitHub's newest result of each job counts. A job that never got a Mac must run here instead.
  def check_candidate
    runs = candidates("head_sha=#{@commit}")
    refuse "GitHub is still testing #{@commit}." unless runs.all? { |run| run.fetch('status') == 'completed' }
    @tested_from = runs.map { |run| Time.iso8601(run.fetch('created_at')) }.min
    listed = runs.flat_map { |run| LostMacJobs.jobs(run.fetch('id')).map { |job| job.merge('order' => [run.fetch('id'), job.fetch('run_attempt')]) } }
    @untested = [TESTS, MATRIX].reject do |name|
      jobs = listed.select { |job| job.fetch('name') == name }.sort_by { |job| job.fetch('order') }
      ran = jobs.select { |job| LostMacJobs.machine?(job) }.last
      refuse "#{name} did not pass on GitHub for #{@commit}." if ran && ran.fetch('conclusion') != 'success'
      refuse "#{name} did not wait for a Mac on GitHub for #{@commit}." unless ran || (jobs.any? && LostMacJobs.lost?(jobs.last))
      ran
    end
  end

  # Takes the number of a Beta delivery run that can't upload: one that was skipped, which stays skipped
  # when it is started again, or this commit's own when its upload never got a Mac, because a rerun reads
  # the claim. Refuses if GitHub may have uploaded this commit or a later number, or still can.
  def check_deliveries
    %w[queued in_progress waiting pending requested].each do |status|
      refuse 'A Beta delivery is running on GitHub.' if workflow_runs('beta.yml', "status=#{status}&per_page=1").fetch('total_count').positive?
    end
    answer = workflow_runs('beta.yml', 'per_page=100')
    runs = answer.fetch('workflow_runs')
    refuse 'A Beta delivery is running on GitHub.' unless runs.all? { |run| run.fetch('status') == 'completed' }
    refuse "#{@commit} is too old." if answer.fetch('total_count') > runs.length && runs.all? { |run| started(run) >= @tested_from }

    @offset = Integer(capture('./scripts/release-build-number.sh', '1', chdir: source)) - 1
    skipped, others = runs.partition { |run| run.fetch('conclusion') == 'skipped' }
    # Only a run that started after this commit's candidate can deliver this commit.
    own, older = others.partition { |run| started(run) >= @tested_from }
    lost = own.select { |run| lost_upload?(run) }
    refuse "GitHub tested #{@commit} and can still deliver it." if @untested.empty? && lost.empty?
    refuse 'Beta delivery of this commit would not see a local delivery. Deliver a newer commit.' if
      (@upload || lost.any?) && !File.read(File.join(source, '.github/workflows/beta.yml')).include?('local-testflight.rb delivered')

    wanted = @upload || @build
    chosen = (skipped + lost).select { |run| !wanted || number(run) == wanted }.max_by { |run| number(run) }
    refuse(wanted ? "Build #{wanted} is not free." : 'No Beta delivery has a free build number.') unless
      chosen && (lost.include?(chosen) || LostMacJobs.jobs(chosen.fetch('id')).all? { |job| job.fetch('conclusion') == 'skipped' })
    @build = number(chosen)
    later = older.find { |run| number(run) > @build && lost_upload?(run) }
    refuse "GitHub can still upload build #{number(later)} of an older commit." if later
  end

  def number(run)
    run.fetch('run_number') + @offset
  end

  # Whether the run's upload waited for a Mac and never got one, in any attempt. A job that got one may
  # have uploaded, whatever its result says. False if the run never asked for one.
  def lost_upload?(run)
    uploads = LostMacJobs.jobs(run.fetch('id')).select { |job| job.fetch('name') == UPLOAD }
    refuse "GitHub may already have uploaded build #{number(run)}." if uploads.any? { |job| LostMacJobs.machine?(job) }
    # A later attempt can list the same job again without saying why it ended.
    first = uploads.reject { |job| job.fetch('conclusion') == 'skipped' }.min_by { |job| job.fetch('run_attempt') }
    return false unless first

    LostMacJobs.lost?(first) || refuse("The upload of build #{number(run)} on GitHub was cancelled.")
  end

  def started(run)
    Time.iso8601(run.fetch('created_at'))
  end

  # Only the owner's Apple and simulator settings named here reach a build.
  def build_environment(extra)
    temporary = File.join(@work, 'tmp')
    FileUtils.mkdir_p(temporary)
    ENV.to_h.slice('HOME', 'USER', 'LOGNAME', 'PATH', 'GH_TOKEN', 'GITHUB_REPOSITORY')
       .merge('LANG' => 'en_US.UTF-8', 'TMPDIR' => temporary, 'DEVELOPER_DIR' => ENV.fetch('DEVELOPER_DIR')).merge(extra)
  end

  # False if the command failed. Stops it and everything it started if this script is stopped.
  def step(name, *command, with: {}, environment: build_environment(with))
    log = File.join(@work, "#{name}.log")
    child = Process.spawn(environment, *command, chdir: source, in: File::NULL, out: log, err: %i[child out],
                          unsetenv_others: true, pgroup: true)
    Process.wait(child)
    child = nil
    $?.success?
  ensure
    if child
      Process.kill('TERM', -child)
      Process.wait(child)
    end
  end

  def step!(name, *command, **options)
    step(name, *command, **options) || refuse("The #{name} step failed.")
  end

  # The two halves of scripts/test.sh, as CI runs them.
  def test
    %w[mac ios].each do |group|
      puts "GitHub had no Mac for “#{TESTS}”. Running scripts/test.sh --#{group}-only."
      step!(group, './scripts/test.sh', "--#{group}-only", environment: test_environment(group))
      @tested["#{TESTS}, #{group}"] = full_pass(group, File.join(@work, "#{group}.log"))
      require_clean
    end
  end

  def build_matrix
    puts "GitHub had no Mac for “#{MATRIX}”. Running scripts/build-matrix.sh."
    step!('build-matrix', './scripts/build-matrix.sh', with: { 'SNIP_SNAP_DERIVED_DATA' => File.join(@work, 'matrix') })
    @tested[MATRIX] = 'built.'
    require_clean
  end

  def require_clean
    refuse 'The checkout changed.' unless git('rev-parse', 'HEAD') == @commit && git('status', '--porcelain').empty?
  end

  # Confirming an archive makes it pass the upload's release checks first. Only `upload` uploads.
  def testflight(action, *arguments, confirmed: false)
    with = { 'SNIP_SNAP_TESTFLIGHT_DIR' => release, WEB_CLIENT => ENV.fetch(WEB_CLIENT),
             'SNIP_SNAP_RELEASE_CHECKS_PASSED' => 'YES', 'SNIP_SNAP_RELEASE_SOURCE_RELATION' => 'on-main' }
    with['SNIP_SNAP_CONFIRM_TESTFLIGHT_UPLOAD'] = 'YES' if confirmed
    step("testflight-#{action}", './scripts/testflight.sh', action, '--build-number', @build.to_s, *arguments, with: with)
  end

  def build
    CONFIG.each { |name| FileUtils.cp(File.join(config, name), File.join(source, 'Config', name)) }
    @version = JSON.parse(File.read(File.join(source, 'Config/release.json'))).fetch('version')
    step!('notes', '/usr/bin/ruby', 'scripts/release-notes.rb', 'generate', source, @commit, @version, @build.to_s, 'beta',
          File.join(@work, 'notes'), with: { 'SNIP_SNAP_RELEASE_NOTES_GITHUB_REPO' => LostMacJobs.repository })
    puts 'Archiving.'
    testflight('archive', confirmed: true) || refuse('The release checks or the archive failed.')
    require_clean
    puts 'Signing for the App Store.'
    export
  end

  # Signs the archive the way the upload will, but into a local file, and checks that app.
  def export
    options = File.join(@work, 'ExportOptions.plist')
    team = capture('plutil', '-extract', 'ApplicationProperties.Team', 'raw', File.join(archive, 'Info.plist'))
    capture('zsh', '-c', 'source ./scripts/testflight-policy.sh && testflight_policy_write_export_options "$1" "$2"', 'zsh', options, team, chdir: source)
    capture('plutil', '-replace', 'destination', '-string', 'export', options)
    refuse 'The export would upload.' unless capture('plutil', '-extract', 'destination', 'raw', options) == 'export'
    exported = File.join(@work, 'exported')
    step!('export', 'xcodebuild', '-exportArchive', '-archivePath', archive, '-exportPath', exported,
          '-exportOptionsPlist', options, '-allowProvisioningUpdates')
    packages = Dir.glob(File.join(exported, '*.ipa'))
    refuse 'Xcode did not export one app.' unless packages.length == 1

    signed = File.join(@work, 'signed.xcarchive')
    app = File.join(signed, APP)
    FileUtils.mkdir_p(File.dirname(app))
    FileUtils.cp_r(File.join(archive, 'dSYMs'), signed)
    capture('ditto', '-x', '-k', packages.first, File.join(@work, 'package'))
    FileUtils.mv(File.join(@work, 'package/Payload', File.basename(app)), app)
    testflight('validate', '--archive-path', signed) || refuse('The signed app is not valid.')
    [app, File.join(app, SHARE)].each { |bundle| require_distribution(bundle) }
    @bundle, @container = %w[CFBundleIdentifier SnipSnapCloudKitContainerIdentifier].map do |key|
      capture('plutil', '-extract', key, 'raw', File.join(app, 'Info.plist'))
    end
  end

  # What only an App Store signature has.
  def require_distribution(bundle)
    details, status = Open3.capture2e('codesign', '-d', '-vv', bundle)
    refuse "#{File.basename(bundle)} is not signed for distribution." unless status.success? && details.match?(/^Authority=(Apple|iPhone) Distribution:/)
    profile = capture('security', 'cms', '-D', '-i', File.join(bundle, 'embedded.mobileprovision'))
    %w[ProvisionedDevices ProvisionsAllDevices].each do |key|
      refuse "#{File.basename(bundle)} has a profile that is not for the App Store." if profile.include?("<key>#{key}</key>")
    end
    entitlements = capture('codesign', '-d', '--entitlements', '-', '--xml', bundle, err: File::NULL)
    refuse "#{File.basename(bundle)} allows debugging." if entitlements.match?(%r{<key>get-task-allow</key>\s*<true/>})
    refuse "#{File.basename(bundle)} does not use production push." if
      bundle.end_with?('.app') && !entitlements.match?(%r{<key>aps-environment</key>\s*<string>production</string>})
  end

  # Without the real value the app can't offer web sign-in. Never shows the value.
  def check_web_client
    return if web_client_format? && cloudkit_answer(ENV.fetch(WEB_CLIENT)) == 'AUTHENTICATION_REQUIRED'

    refuse "Apple did not accept #{WEB_CLIENT}." if @upload
    puts "Apple did not accept #{WEB_CLIENT}, so this build is only a trial. An upload needs the real value."
  end

  # CloudKit asks for a sign-in if it knows the client, and fails otherwise.
  def cloudkit_answer(client)
    uri = URI("https://api.apple-cloudkit.com/database/1/#{@container}/production/public/users/caller")
    uri.query = URI.encode_www_form('ckAPIToken' => client)
    response = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 20, read_timeout: 60) { |http| http.get(uri.request_uri) }
    JSON.parse(response.body)['serverErrorCode']
  rescue JSON::ParserError, SystemCallError, SocketError, IOError, Timeout::Error, OpenSSL::SSL::SSLError
    refuse 'Could not ask Apple about the web client value.'
  end

  def check_apple
    return puts("No App Store Connect key is set, so Apple's list of builds was not checked and What to Test can't be set.") unless apple_key?

    @apple ||= TestFlightNotes::Client.new(token_provider: TestFlightNotes::TokenProvider.new(
      key_path: ENV.fetch(APPLE_KEY[0]), key_id: ENV.fetch(APPLE_KEY[1]), issuer_id: ENV.fetch(APPLE_KEY[2])
    ))
    highest = @apple.highest_build(bundle_id: @bundle)
    refuse "Apple already has build #{highest}." if highest >= @build
  end

  def upload
    LostMacJobs.asking { check }
    refuse 'GitHub no longer shows a result for these tests. Start again.' unless (@untested - @ran).empty?
    kept = File.expand_path("../artifacts/local-testflight-#{@build}", __dir__)
    FileUtils.mkdir_p(kept)
    capture('ditto', archive, File.join(kept, File.basename(archive)))
    capture('ditto', File.join(@work, 'notes'), File.join(kept, 'notes'))

    claim = "#{CLAIM}#{@build}"
    begin
      LostMacJobs.api('git/refs', '-f', "ref=refs/tags/#{claim}", '-f', "sha=#{@commit}")
    rescue LostMacJobs::Unanswered
      refuse "GitHub did not confirm the claim, so nothing was uploaded. If the tag #{claim} exists, this commit and build #{@build} are used up."
    end
    begin
      # GitHub and other local deliveries look for claims after making their own move, so look again after this one.
      LostMacJobs.asking { check_deliveries }
      rival = self.class.delivered(@build, @commit, own: @build)
      refuse rival if rival
      testflight('upload', confirmed: true) || refuse('The upload failed or its result is unknown.')
    rescue StandardError => error
      refuse "#{error.message} Build #{@build} counts as used. Check App Store Connect, and do not try this commit again."
    end
    puts "Apple received build #{@build}."
    describe(kept)
  end

  def describe(kept)
    notes = File.join('notes', "Snip-Snap-#{@version}-beta.#{@build}-ios.txt")
    text = "The text is in #{File.join(kept, notes)}."
    return puts("What to Test is not set, because no App Store Connect key is set. #{text}") unless apple_key?

    step('what-to-test', '/usr/bin/ruby', 'scripts/testflight-notes.rb', @bundle, @version, @build.to_s, File.join(@work, notes),
         with: ENV.to_h.slice(*APPLE_KEY)) || refuse("The build is uploaded, but What to Test is not set. #{text}")
    puts 'What to Test is set.'
  end

  def keep_logs
    logs = Dir.glob(File.join(@work, '{*.log,release/*.log}'))
    return if logs.empty?

    kept = File.expand_path('../artifacts/local-testflight-logs', __dir__)
    FileUtils.rm_rf(kept)
    FileUtils.mkdir_p(kept)
    FileUtils.cp(logs, kept)
    warn "The logs are in #{kept}."
  end
end

if $PROGRAM_NAME == __FILE__
  $stdout.sync = true
  begin
    if ARGV.first == 'delivered'
      abort 'Usage: local-testflight.rb delivered BUILD COMMIT' unless ARGV.length == 3 && ARGV[2].match?(/\A\h{40}\z/)
      puts LocalTestFlight.delivered(Integer(ARGV[1], 10), ARGV[2])
    else
      LocalTestFlight.new(ARGV.dup).run
    end
  rescue LostMacJobs::Refused, LostMacJobs::Unanswered, TestFlightNotes::Error, KeyError, ArgumentError => error
    abort "error: #{error.message}"
  end
end
