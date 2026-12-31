require 'open3'
require 'time'
require 'yaml'

module CIChanges
  SHARED_MAC_PATHS = %w[
    SnipSnap/SnipListIconCatalog.swift
    SnipSnapTests/AppFeedbackTests.swift
  ].freeze

  def self.git(*args)
    output, status = Open3.capture2e('git', *args)
    raise "Could not inspect CI changes: #{output.strip}" unless status.success?
    output
  end

  def self.paths(base, head)
    merge_base = git('merge-base', base, head).strip
    git('diff', '--name-only', '--no-renames', '-z', merge_base, head, '--').split("\0")
  end

  def self.documentation?(path)
    path.start_with?('docs/') || (path.start_with?('.agents/') && path.end_with?('.md')) ||
      (!path.include?('/') && path.end_with?('.md')) ||
      %w[LICENSE appcast.xml].include?(path)
  end

  # Paths only the iOS app, its extension and their tests build from. No Mac target compiles them.
  IOS_ONLY_PREFIXES = %w[
    SnipSnapiOS/ SnipSnapiOSTests/ SnipSnapiOSUITests/ SnipSnapShareExtension/
    Config/iOS Config/LocalIOS. Config/LocalDev.iOS. Config/CloudDev.iOS.
  ].freeze
  # The package's SwiftPM test targets. No app target links them; SnipSnapTestSupport, which the
  # iOS tests link, lives beside them and runs both groups.
  PACKAGE_TEST_TARGETS = %w[
    Packages/SnipSnapLibrary/Tests/SnipSnapCoreTests/ Packages/SnipSnapLibrary/Tests/SnipSnapPersistenceTests/
    Packages/SnipSnapLibrary/Tests/SnipSnapCloudTests/ Packages/SnipSnapLibrary/Tests/SnipSnapCLITests/
  ].freeze
  # Every script and action the Mac and iOS test jobs run, besides the policy checks, which run
  # for every non-doc change. A change to any other script or workflow can't change their results.
  CI_TEST_INPUTS = %w[
    .github/workflows/ci.yml .github/actions/xcode/ scripts/ci-changes.rb scripts/test.sh
    scripts/policy-checks.sh scripts/derived-data.sh scripts/test-failure-evidence.sh
    scripts/owned-command.rb scripts/ios-bundle-check.sh scripts/ci-boot-ios-simulator.sh
    scripts/ci-simulator-crash-reports.sh
  ].freeze

  # Release, delivery, local development and policy tooling the test jobs never run, by exact path:
  # a change to it alone needs only the policy checks. Any other tooling, a new file included,
  # runs every test until it is reviewed and listed here.
  SKIPPABLE_TOOLING = %w[
    .github/workflows/beta-candidate.yml .github/workflows/beta.yml .github/workflows/promote-stable.yml
    .github/workflows/restart.yml
    scripts/build-matrix-tests.sh scripts/build-matrix.sh scripts/build-tests.sh scripts/build.sh
    scripts/changelog-tests.rb scripts/ci-apple-setup.sh scripts/ci-boot-ios-simulator-tests.sh
    scripts/ci-changes-tests.rb scripts/ci-simulator-crash-reports-tests.sh
    scripts/cloud-dev-run-tests.py scripts/cloud-dev-run-tests.sh scripts/cloud-dev-tests.sh
    scripts/cloud-dev-transport-contract-tests.sh scripts/cloud-dev-transport-contract.sh
    scripts/cloud-dev.sh scripts/cloudkit-release-preflight.sh scripts/cloudkit-schema-tests.rb
    scripts/cloudkit-schema.rb scripts/derived-data-tests.sh scripts/dev-app.sh
    scripts/dev-ios-simulator.sh scripts/dev-slot-tests.sh scripts/dev-slot.sh
    scripts/ios-simulator-policy-tests.sh scripts/ios-target-policy-tests.sh
    scripts/ios-test-selection-tests.sh scripts/ios-test-selection.rb scripts/local-share-fixture.py
    scripts/local-testflight-tests.rb scripts/local-testflight.rb scripts/local-run.rb
    scripts/lost-mac-jobs-tests.rb scripts/lost-mac-jobs.rb
    scripts/localization-policy-tests.sh scripts/mac-test-signing-tests.sh
    scripts/owned-command-tests.sh scripts/promote-release.sh scripts/prune-dev-builds.py scripts/publish-beta.sh
    scripts/record-local-pass-tests.rb scripts/record-local-pass.rb
    scripts/release-automation-tests.sh scripts/release-automation.sh scripts/release-build-number.sh
    scripts/release-matrix-tests-tests.sh scripts/release-matrix-tests.sh scripts/release-notes-tests.rb
    scripts/release-notes.rb scripts/release-policy-tests.sh scripts/release-policy.sh
    scripts/release.sh scripts/run-cloud-dev.sh scripts/run-ios-device.sh scripts/run-ios-simulator.sh
    scripts/run.sh scripts/set-release.sh scripts/setup-local-signing-tests.sh
    scripts/setup-local-signing.sh scripts/share-fixture-tests.py scripts/share-fixture.sh
    scripts/showroom-delivery-tests.sh scripts/showroom-delivery.sh scripts/showroom-ios-delivery.sh
    scripts/signed-lane-preflight.sh scripts/signing-policy-tests.sh scripts/signing-policy.sh
    scripts/snip-snap-beta.rb.template scripts/snip-snap.rb.template scripts/test-diagnostic-tests.sh
    scripts/test-diagnostic.sh scripts/test-runner-tests.sh scripts/testflight-notes-tests.rb
    scripts/testflight-notes.rb scripts/testflight-policy-tests.sh scripts/testflight-policy.sh
    scripts/testflight-tests.sh scripts/testflight.sh scripts/tracked-input-policy-tests.sh
    scripts/test-ios-x86sim.sh scripts/tracked-input-policy.sh scripts/update-symbol-availability.py
  ].freeze

  def self.mac_only?(path)
    return false if SHARED_MAC_PATHS.include?(path)
    path.start_with?('SnipSnap/', 'SnipSnapTests/') || path.match?(%r{\AConfig/(?:Mac|Debug\.|Release\.)})
  end

  def self.ci_test_input?(path)
    CI_TEST_INPUTS.any? { |input| input.end_with?('/') ? path.start_with?(input) : path == input }
  end

  # A script or workflow the test jobs never run: the policy checks cover it.
  def self.tooling_only?(path)
    !ci_test_input?(path) &&
      SKIPPABLE_TOOLING.include?(path)
  end

  # mac: the Mac job runs, with the policy checks. mac_tests: it also runs the package and Mac
  # app tests. ios: the iOS job runs.
  def self.pr_checks(base, head)
    selection(paths(base, head))
  end

  def self.selection(changed)
    changed = changed.reject { |path| documentation?(path) }
    {
      'mac' => !changed.empty?,
      'mac_tests' => changed.any? { |path| !path.start_with?(*IOS_ONLY_PREFIXES) && !tooling_only?(path) },
      'ios' => changed.any? do |path|
        !mac_only?(path) && !path.start_with?(*PACKAGE_TEST_TARGETS) && !tooling_only?(path)
      end
    }
  end

  def self.current?(source, main)
    # Publishing metadata and docs may advance main without replacing its tested app inputs.
    return false unless git('merge-base', source, main).strip == git('rev-parse', source).strip
    workflow = YAML.load_file('.github/workflows/beta-candidate.yml')
    watched = workflow.fetch('on', workflow[true]).fetch('push').fetch('paths')
    changed = git('log', '--first-parent', '--format=%H', "#{source}..#{main}", '--',
                  *watched.map { |path| ":(glob)#{path}" })
    changed.empty?
  end

  # Betas of the source commit published after `since`, the candidate run's creation time. Such a
  # beta came from another candidate testing the same commit at the same time, so this one would
  # ship it twice. A beta published earlier leaves a later dispatch free to deliver the commit again.
  # The beta numbered `build` is this delivery's own, from an earlier attempt of the same run.
  def self.delivered(source, since, build)
    commit = git('rev-parse', "#{source}^{commit}").strip
    started = Time.iso8601(since)
    tags = git('ls-remote', '--tags', 'origin', 'refs/tags/v*-beta.*').lines.map do |line|
      sha, ref = line.chomp.split("\t")
      tag = ref.delete_prefix('refs/tags/').delete_suffix('^{}')
      tag if sha == commit && tag.match?(/\Av\d+\.\d+\.\d+-beta\.\d+\z/) && !tag.end_with?("-beta.#{build}")
    end.compact.uniq
    tags.select do |tag|
      output, status = Open3.capture2e(ENV.fetch('SNIP_SNAP_GH', 'gh'), 'api',
                                       "repos/#{ENV.fetch('GITHUB_REPOSITORY')}/releases/tags/#{tag}",
                                       '--jq', '.published_at')
      # A tag whose release was deleted has no published beta.
      next false if !status.success? && output.include?('HTTP 404')
      raise "Could not read the #{tag} release: #{output.strip}" unless status.success?

      Time.iso8601(output.strip) > started
    end
  end

  # Runs git fetch for at most `limit` seconds, so a stalled network cannot hold a candidate.
  def self.fetched_current?(source, ref, limit)
    fetch = Process.spawn('git', 'fetch', '--quiet', '--no-tags', 'origin', ref, pgroup: true)
    waiter = Process.detach(fetch)
    unless waiter.join(limit)
      kill_group(fetch)
      raise "git fetch origin #{ref} did not finish within #{limit} seconds"
    end
    raise "git fetch origin #{ref} failed" unless waiter.value.success?
    current?(source, 'FETCH_HEAD')
  end

  def self.report_stale(source, ref)
    name = ref.delete_prefix('refs/heads/')
    observed = git('rev-parse', 'FETCH_HEAD').strip
    summary = ENV['GITHUB_STEP_SUMMARY'].to_s
    unless summary.empty?
      File.write(summary, <<~SUMMARY, mode: 'a')
        ### Beta candidate stopped

        A newer commit on `#{name}` replaced this candidate's release inputs, and that commit's own candidate tests it.

        - Candidate: `#{source}`
        - Observed `#{name}`: `#{observed}`
      SUMMARY
    end
    warn "::error::A newer commit on #{name} replaced this candidate."
    false
  end

  # Candidates never cancel each other, because GitHub may admit back-to-back pushes in either order.
  # An older candidate stops itself once a newer commit replaces its release inputs, before or while
  # its tests run. A recheck that fails or stalls leaves the tests running.
  def self.candidate(source, ref, command, interval)
    return report_stale(source, ref) unless fetched_current?(source, ref, 2 * interval)
    return true if command.empty?

    tests = Process.spawn(*command, pgroup: true)
    waiter = Process.detach(tests)
    until waiter.join(interval)
      begin
        next if fetched_current?(source, ref, 2 * interval)
      rescue StandardError => error
        warn "Could not recheck the candidate; tests continue: #{error.message}"
        next
      end
      kill_group(tests)
      return report_stale(source, ref)
    end
    waiter.value.success?
  end

  # Kills the whole group at once, descendants included. The runner removes anything else at job end.
  def self.kill_group(leader)
    Process.kill('KILL', -leader)
  rescue Errno::ESRCH, Errno::EPERM
    # The group has already exited. macOS answers EPERM while its last members await reaping.
  end
end

if $PROGRAM_NAME == __FILE__
  usage = 'Use pr BASE HEAD, current SOURCE MAIN, delivered SOURCE SINCE BUILD, or candidate SOURCE REF [-- COMMAND...]'
  begin
    mode, base, head, separator, *command = ARGV
    case mode
    when 'pr'
      raise usage unless ARGV.length == 3
      CIChanges.pr_checks(base, head).each { |key, value| puts "#{key}=#{value}" }
    when 'current'
      raise usage unless ARGV.length == 3
      puts "current=#{CIChanges.current?(base, head)}"
    when 'delivered'
      raise usage unless ARGV.length == 4
      puts CIChanges.delivered(base, head, ARGV[3])
    when 'candidate'
      raise usage unless ARGV.length == 3 || (separator == '--' && !command.empty?)
      interval = Float(ENV.fetch('SNIP_SNAP_CANDIDATE_POLL_SECONDS', '60'))
      raise 'SNIP_SNAP_CANDIDATE_POLL_SECONDS must be positive' unless interval.positive?
      exit(CIChanges.candidate(base, head, command, interval) ? 0 : 1)
    else
      raise usage
    end
  rescue StandardError => error
    warn error.message
    exit 1
  end
end
