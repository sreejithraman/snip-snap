require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require 'open3'
require 'yaml'
require 'json'
require 'rexml/document'
require 'pathname'

require_relative 'ci-changes'

class CIChangesTest < Minitest::Test
  SCRIPT = File.expand_path('ci-changes.rb', __dir__)
  DELIVERY_SCRIPTS = %w[ci-changes.rb release-build-number.sh release-automation.sh local-testflight.rb local-xcode.rb
                        lost-mac-jobs.rb testflight-notes.rb].freeze
  PROJECT = File.expand_path('..', __dir__)
  ALL = %w[mac=true mac_tests=true ios=true].freeze
  NONE = %w[mac=false mac_tests=false ios=false].freeze
  MAC_ONLY = %w[mac=true mac_tests=true ios=false].freeze
  IOS_ONLY = %w[mac=true mac_tests=false ios=true].freeze
  POLICY_ONLY = %w[mac=true mac_tests=false ios=false].freeze

  def setup
    @repo = Dir.mktmpdir('snip-snap-ci-changes-')
    git('init', '-q', '--initial-branch=main')
    git('config', 'user.name', 'Test')
    git('config', 'user.email', 'test@example.invalid')
    git('config', 'commit.gpgsign', 'false')
    git('config', 'maintenance.auto', 'false')
    FileUtils.mkdir_p(File.join(@repo, '.github/workflows'))
    FileUtils.cp(File.expand_path('../.github/workflows/beta-candidate.yml', __dir__),
                 File.join(@repo, '.github/workflows/beta-candidate.yml'))
    git('add', '.')
    git('commit', '-qm', 'Initial')
    @base = git('rev-parse', 'HEAD')
  end

  def teardown
    FileUtils.remove_entry(@repo)
  end

  def git(*args)
    output, status = Open3.capture2e('git', '-C', @repo, *args)
    raise output unless status.success?
    output.strip
  end

  def commit(path)
    FileUtils.mkdir_p(File.dirname(File.join(@repo, path)))
    File.write(File.join(@repo, path), git('rev-parse', 'HEAD'))
    git('add', '--', path)
    git('commit', '-qm', path)
    git('rev-parse', 'HEAD')
  end

  def selection(mode, base = @base, head = 'HEAD')
    output, status = Open3.capture2e('/usr/bin/ruby', SCRIPT, mode, base, head, chdir: @repo)
    assert status.success?, output
    output.lines.map(&:strip)
  end

  def test_shared_ios_and_unknown_inputs_keep_both_groups
    ['Shared/Sync.swift', 'SnipSnap.xcodeproj/project.pbxproj', 'Packages/SnipSnapLibrary/Package.swift',
     'Packages/SnipSnapLibrary/Sources/SnipSnapPersistence/MacStore.swift',
     'SnipSnap/SnipListIconCatalog.swift',
     '.agents/skills/example/scripts/verify.sh',
     *CIChanges::CI_TEST_INPUTS.map { |input| input.end_with?('/') ? "#{input}action.yml" : input },
     'new-build-input'].each do |path|
      commit(path)
      assert_equal ALL, selection('pr')
      @base = git('rev-parse', 'HEAD')
    end
  end

  def test_overlapping_prs_select_only_changes_since_the_merge_base
    { 'docs' => ['docs/guide.md', NONE],
      'mac' => ['SnipSnap/Panel.swift', MAC_ONLY] }.each do |name, (path, expected)|
      git('checkout', '-qb', name, @base)
      head = commit(path)
      git('checkout', '-q', 'main')
      commit('Shared/Sync.swift')
      commit('SnipSnap.xcodeproj/project.pbxproj')
      assert_equal expected, selection('pr', 'main', head), name
    end
  end

  def test_ios_target_members_inside_mac_directories_run_both_groups
    shared_paths = project_targets.select { |name, _| ios_target?(name) }.values.flat_map { |target| target[:paths] }
                                  .uniq.select { |path| path.start_with?('SnipSnap/', 'SnipSnapTests/') }
    refute_empty shared_paths
    shared_paths.each do |path|
      commit(path)
      assert_equal ALL, selection('pr'), path
      @base = git('rev-parse', 'HEAD')
    end
  end

  def test_deletion_and_rename_into_other_platform_are_checked
    commit('SnipSnap/Panel.swift')
    @base = git('rev-parse', 'HEAD')
    FileUtils.mkdir_p(File.join(@repo, 'SnipSnapiOS'))
    git('mv', 'SnipSnap/Panel.swift', 'SnipSnapiOS/Panel.swift')
    git('commit', '-qm', 'Move to iOS')
    assert_equal ALL, selection('pr')
    @base = git('rev-parse', 'HEAD')
    git('rm', 'SnipSnapiOS/Panel.swift')
    git('commit', '-qm', 'Remove')
    assert_equal IOS_ONLY, selection('pr')
  end

  def test_docs_and_publishing_metadata_do_not_discard_tested_app
    commit('SnipSnap/Panel.swift')
    @base = git('rev-parse', 'HEAD')
    assert_equal ['current=true'], selection('current')
    commit('docs/releases/build.md')
    commit('appcast.xml')
    assert_equal ['current=true'], selection('current')
  end

  def test_a_later_release_input_replaces_candidate
    ['SnipSnap/Panel.swift', 'SnipSnapiOS/Composer.swift', 'Shared/Sync.swift',
     'scripts/release.sh', '.github/workflows/ci.yml', 'Config/release.json'].each do |path|
      commit(path)
      assert_equal ['current=false'], selection('current')
      @base = git('rev-parse', 'HEAD')
    end
  end

  def test_change_followed_by_revert_does_not_revive_an_older_candidate
    path = 'SnipSnap/Panel.swift'
    commit(path)
    @base = git('rev-parse', 'HEAD')
    original = File.read(File.join(@repo, path))
    commit(path)
    File.write(File.join(@repo, path), original)
    git('add', path)
    git('commit', '-qm', 'Revert app change')
    assert_empty git('diff', '--name-only', @base, 'HEAD')
    assert_equal ['current=false'], selection('current')
  end

  def test_stable_promotion_and_beta_delivery_share_a_non_cancelling_queue
    concurrency = %w[beta.yml promote-stable.yml].map do |name|
      YAML.load_file(File.expand_path("../.github/workflows/#{name}", __dir__)).fetch('concurrency')
    end
    refute_empty concurrency.first.fetch('group')
    assert_equal concurrency.first.fetch('group'), concurrency.last.fetch('group')
    concurrency.each do |config|
      assert_equal 'max', config['queue']
      assert_equal false, config['cancel-in-progress']
    end
  end

  def test_candidate_from_another_branch_cannot_publish
    git('checkout', '-qb', 'side')
    source = commit('SnipSnap/Panel.swift')
    git('checkout', '-q', 'main')
    commit('docs/notes.md')
    assert_equal ['current=false'], selection('current', source)
  end

  # Evaluates the delivery's own condition for each kind of run that can trigger it.
  def test_only_a_candidate_from_main_of_this_repository_starts_a_delivery
    jobs = YAML.load_file(File.expand_path('../.github/workflows/beta.yml', __dir__)).fetch('jobs')
    condition = jobs.fetch('prepare').fetch('if')
    assert_empty jobs.reject { |name, job| name == 'prepare' || Array(job['needs']).any? }.keys, 'Every other job must follow prepare'
    starts = lambda do |run|
      values = { 'github.repository' => 'example/app', 'github.event.workflow_run.conclusion' => 'success',
                 'github.event.workflow_run.head_repository.full_name' => 'example/app',
                 'github.event.workflow_run.head_branch' => 'main', 'github.event.workflow_run.event' => 'push' }
               .merge(run.transform_keys { |key| "github.event.workflow_run.#{key}" })
      expression = condition.gsub(/github\.[a-z_.]+/) { |name| values.fetch(name).inspect }
      assert_match(/\A(?:"[^"]*"|'[a-z_]*'|==|&&|\|\||[()\s])+\z/, expression)
      eval(expression)
    end
    assert starts.call({})
    assert starts.call('event' => 'workflow_dispatch')
    [{ 'conclusion' => 'failure' }, { 'event' => 'pull_request' }, { 'event' => 'pull_request_target' },
     { 'head_branch' => 'next' }, { 'head_repository.full_name' => 'someone/app' },
     { 'event' => 'pull_request', 'head_repository.full_name' => 'someone/app' }].each do |run|
      refute starts.call(run), run.inspect
    end
  end

  def test_delivery_step_uses_fetched_main_and_preserves_tested_checkout
    FileUtils.mkdir_p(File.join(@repo, 'scripts'))
    FileUtils.cp(DELIVERY_SCRIPTS.map { |name| File.join(__dir__, name) }, File.join(@repo, 'scripts'))
    git('add', '.')
    git('commit', '-qm', 'CI tools')
    source = git('rev-parse', 'HEAD')
    remote = File.join(@repo, 'origin.git')
    git('init', '-q', '--bare', remote)
    git('remote', 'add', 'origin', remote)
    workflow = YAML.load_file(File.expand_path('../.github/workflows/beta.yml', __dir__))
    command = workflow.fetch('jobs').fetch('prepare').fetch('steps').find { |step| step['id'] == 'source' }.fetch('run')
    ['docs/guide.md', 'appcast.xml', 'SnipSnap/Panel.swift'].each do |path|
      git('checkout', '-q', 'main')
      main = commit(path)
      git('push', '-q', 'origin', 'main')
      git('checkout', '-q', '--detach', source)
      output_file = File.join(@repo, 'source-output')
      summary_file = File.join(@repo, 'step-summary')
      File.write(output_file, '')
      File.write(summary_file, '')
      env = { 'SOURCE_SHA' => source, 'SOURCE_CREATED' => '2026-12-08T12:00:00Z', 'GITHUB_RUN_NUMBER' => '144',
              'GITHUB_OUTPUT' => output_file, 'GITHUB_STEP_SUMMARY' => summary_file }
      output, status = Open3.capture2e(env, '/bin/bash', '-e', '-c', command, chdir: @repo)
      assert status.success?, output
      superseded = path == 'SnipSnap/Panel.swift'
      assert_equal "current=#{!superseded}", File.read(output_file).strip
      assert_equal source, git('rev-parse', 'HEAD')
      summary = File.read(summary_file)
      if superseded
        assert_includes summary, 'Beta delivery skipped'
        assert_includes summary, "Tested candidate: `#{source}`"
        assert_includes summary, "Observed `main`: `#{main}`"
      else
        assert_empty summary
      end
    end
  end

  # A manual dispatch can test a commit while its push candidate is still testing it. Whichever
  # delivers second must not ship the commit again; a dispatch after the beta shipped still may.
  def test_delivery_skips_a_beta_another_candidate_shipped_while_this_one_tested
    FileUtils.mkdir_p(File.join(@repo, 'scripts'))
    FileUtils.cp(DELIVERY_SCRIPTS.map { |name| File.join(__dir__, name) }, File.join(@repo, 'scripts'))
    git('add', '.')
    git('commit', '-qm', 'CI tools')
    source = git('rev-parse', 'HEAD')
    remote = File.join(@repo, 'origin.git')
    git('init', '-q', '--bare', '--initial-branch=main', remote)
    git('remote', 'add', 'origin', remote)
    git('push', '-q', 'origin', 'main')
    git('tag', 'v0.6.0-beta.139', @base)
    git('tag', 'v0.6.1', source)
    git('push', '-q', 'origin', '--tags')
    # Stands in for gh: a release's publish time, or its lookup error, comes from a file named for
    # its tag. A tag with neither has no release.
    published = File.join(@repo, 'published')
    errors = File.join(@repo, 'errors')
    FileUtils.mkdir_p([published, errors])
    fake_gh = File.join(@repo, 'fake-gh')
    File.write(fake_gh, <<~SH)
      #!/bin/sh
      tag="${2##*/}"
      [ "$*" = "api repos/example/snip-snap/releases/tags/$tag --jq .published_at" ] || exit 9
      [ -f "#{errors}/$tag" ] && { cat "#{errors}/$tag" >&2; exit 1; }
      cat "#{published}/$tag" 2>/dev/null || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
    SH
    File.chmod(0o755, fake_gh)
    workflow = YAML.load_file(File.expand_path('../.github/workflows/beta.yml', __dir__))
    command = workflow.fetch('jobs').fetch('prepare').fetch('steps').find { |step| step['id'] == 'source' }.fetch('run')
    run = lambda do
      output_file = File.join(@repo, 'source-output')
      summary_file = File.join(@repo, 'step-summary')
      File.write(output_file, '')
      File.write(summary_file, '')
      # Run 144 delivers build 150.
      env = { 'SOURCE_SHA' => source, 'SOURCE_CREATED' => '2026-12-08T12:00:00Z', 'GITHUB_REPOSITORY' => 'example/snip-snap',
              'GITHUB_RUN_NUMBER' => '144', 'SNIP_SNAP_GH' => fake_gh, 'GITHUB_OUTPUT' => output_file, 'GITHUB_STEP_SUMMARY' => summary_file }
      output, status = Open3.capture2e(env, '/bin/bash', '-e', '-c', command, chdir: @repo)
      [status.success?, File.read(output_file).strip, File.read(summary_file), output]
    end

    # Neither an older commit's beta nor a stable tag on this commit counts as this commit's beta.
    assert_equal [true, 'current=true', ''], run.call.first(3)

    { 'lightweight' => [], 'annotated' => ['-a', '-m', 'Beta'] }.each do |kind, options|
      git('tag', *options, 'v0.6.1-beta.140', source)
      git('push', '-q', 'origin', 'v0.6.1-beta.140')

      File.write(File.join(published, 'v0.6.1-beta.140'), "2026-12-08T12:30:00Z\n")
      passed, output, summary, log = run.call
      assert passed, log
      assert_equal 'current=false', output, kind
      assert_includes summary, 'Beta delivery skipped'
      assert_includes summary, "`#{source}` already shipped as `v0.6.1-beta.140` after this candidate run was created"

      File.write(File.join(published, 'v0.6.1-beta.140'), "2026-12-08T12:00:00Z\n")
      assert_equal [true, 'current=true', ''], run.call.first(3), "#{kind}: a beta published as the run was created"
      File.write(File.join(published, 'v0.6.1-beta.140'), "2026-12-08T11:30:00Z\n")
      assert_equal [true, 'current=true', ''], run.call.first(3), "#{kind}: a later dispatch could not deliver again"

      git('push', '-q', 'origin', ':refs/tags/v0.6.1-beta.140')
      git('tag', '-d', 'v0.6.1-beta.140')
    end

    git('push', '-q', 'origin', "#{source}:refs/tags/local-testflight-149")
    passed, output, summary, log = run.call
    assert passed, log
    assert_equal 'current=false', output
    assert_includes summary, 'Build 149 of this commit was already delivered locally.'
    git('push', '-q', 'origin', ':refs/tags/local-testflight-149')

    # A rerun of this delivery isn't stopped by the beta its earlier attempt published.
    git('tag', 'v0.6.1-beta.150', source)
    git('push', '-q', 'origin', 'v0.6.1-beta.150')
    File.write(File.join(published, 'v0.6.1-beta.150'), "2026-12-08T12:30:00Z\n")
    assert_equal [true, 'current=true', ''], run.call.first(3), 'A rerun skipped its own beta'

    # A beta tag whose release was deleted shipped nothing, but a failed lookup stops delivery rather
    # than risk a second copy.
    git('tag', 'v0.6.1-beta.141', source)
    git('push', '-q', 'origin', 'v0.6.1-beta.141')
    assert_equal [true, 'current=true', ''], run.call.first(3), 'A deleted release blocked delivery'
    File.write(File.join(errors, 'v0.6.1-beta.141'), "gh: Server Error (HTTP 502)\n")
    passed, output, _, log = run.call
    refute passed, 'Delivery continued without reading an existing beta release'
    assert_empty output
    assert_includes log, 'Could not read the v0.6.1-beta.141 release: gh: Server Error (HTTP 502)'
  end

  def test_signed_build_source_guards_accept_started_candidate_after_main_advances
    FileUtils.mkdir_p(File.join(@repo, 'scripts'))
    FileUtils.mkdir_p(File.join(@repo, 'Config'))
    FileUtils.cp(File.expand_path('release-policy.sh', __dir__), File.join(@repo, 'scripts/release-policy.sh'))
    File.write(File.join(@repo, 'Config/release.json'), '{"version":"0.7.0"}')
    File.write(File.join(@repo, 'Config/Shared.xcconfig'), "MARKETING_VERSION = 0.7.0\nCURRENT_PROJECT_VERSION = 1\n")
    File.write(File.join(@repo, 'appcast.xml'), '<rss><channel></channel></rss>')
    git('add', '.')
    git('commit', '-qm', 'Release inputs')
    source = git('rev-parse', 'HEAD')
    Dir.mktmpdir('snip-snap-source-remote-') do |root|
      remote = File.join(root, 'origin.git')
      git('init', '-q', '--bare', remote)
      git('remote', 'add', 'origin', remote)
      gh = File.join(root, 'gh')
      File.write(gh, "#!/bin/sh\ncase \"$*\" in\n  'repo view '*) echo false ;;\n  *compare*) echo \"${COMPARE_STATUS:-ahead}\" ;;\n  *) exit 1 ;;\nesac\n")
      File.chmod(0755, gh)
      commit('docs/guide.md')
      git('push', '-q', 'origin', 'main')
      git('checkout', '-q', '--detach', source)
      env = { 'SNIP_SNAP_GH' => gh, 'SNIP_SNAP_RELEASE_SOURCE_RELATION' => nil }
      guards = {
        'mac-build' => File.read(File.expand_path('release.sh', __dir__)).lines.find do |line|
          line.start_with?('release_policy_preflight ')
        end,
        'ios-upload' => File.read(File.expand_path('testflight.sh', __dir__)).match(
          /^    release_policy_require_source .*\\\n[^\n]+/)[0]
      }
      jobs = YAML.load_file(File.expand_path('../.github/workflows/beta.yml', __dir__)).fetch('jobs')
      guards.each do |job, guard|
        command = 'source scripts/release-policy.sh; repo_dir="$PWD"; release_repo=test/repo; requested_build=7; ' + guard
        output, status = Open3.capture2e(env, '/bin/zsh', '-e', '-c', command, chdir: @repo)
        refute status.success?, "Default local guard accepted an older commit: #{output}"
        relation = jobs.fetch(job).fetch('env')['SNIP_SNAP_RELEASE_SOURCE_RELATION']
        assert_equal 'on-main', relation
        output, status = Open3.capture2e(env.merge('SNIP_SNAP_RELEASE_SOURCE_RELATION' => relation),
                                       '/bin/zsh', '-e', '-c', command, chdir: @repo)
        assert status.success?, "#{job} rejected its started candidate: #{output}"
        output, status = Open3.capture2e(env.merge('SNIP_SNAP_RELEASE_SOURCE_RELATION' => relation,
                                                'COMPARE_STATUS' => 'diverged'),
                                       '/bin/zsh', '-e', '-c', command, chdir: @repo)
        refute status.success?, "#{job} accepted an off-main source: #{output}"
      end
    end
  end

  def test_partial_retry_rechecks_stable_version_before_archive_upload_or_new_publication
    FileUtils.mkdir_p(File.join(@repo, 'scripts'))
    FileUtils.mkdir_p(File.join(@repo, 'Config'))
    FileUtils.cp(File.expand_path('release-policy.sh', __dir__), File.join(@repo, 'scripts/release-policy.sh'))
    File.write(File.join(@repo, 'Config/release.json'), '{"version":"0.7.0"}')
    git('add', '.')
    git('commit', '-qm', 'Prepared beta source')
    source = git('rev-parse', 'HEAD')
    Dir.mktmpdir('snip-snap-retry-') do |root|
      remote = File.join(root, 'origin.git')
      git('init', '-q', '--bare', remote)
      git('remote', 'add', 'origin', remote)
      git('push', '-q', 'origin', 'main')
      marker = File.join(root, 'published')
      gh = File.join(root, 'gh')
      File.write(gh, <<~SH)
        #!/bin/sh
        case "$*" in
          'repo view '*) echo false ;;
          *compare*) echo ahead ;;
          'release create '*) echo published > "$PUBLISH_MARKER" ;;
          *) exit 1 ;;
        esac
      SH
      File.chmod(0755, gh)
      testflight = File.read(File.expand_path('testflight.sh', __dir__))
      preflight = testflight[/^require_upload_release\(\) \{\n.*?^\}\n/m]
      upload = testflight[/^    upload\)\n(.*?)        \[\[ -d/m, 1]
      archive = testflight[/^    archive\)\n(.*?)^        ;;/m, 1]
      refute_nil preflight
      refute_nil archive
      publish = File.read(File.expand_path('publish-beta.sh', __dir__))[/^if \(\( ! release_exists \)\); then\n.*?^fi/m]
      refute_nil upload
      refute_nil publish
      env = { 'SNIP_SNAP_GH' => gh, 'SNIP_SNAP_RELEASE_SOURCE_RELATION' => 'on-main',
              'SNIP_SNAP_RELEASE_CHECKS_PASSED' => 'YES', 'GITHUB_RUN_ATTEMPT' => '2', 'PUBLISH_MARKER' => marker,
              'SNIP_SNAP_CONFIRM_TESTFLIGHT_UPLOAD' => nil }
      archived = File.join(root, 'archived')
      prefix = 'source scripts/release-policy.sh; release_policy_load_release Config/release.json 7; ' \
               'repo_dir="$PWD"; release_checkout="$PWD"; gh_tool="$SNIP_SNAP_GH"; release_repo=test/repo; release_exists=0; ' \
               "archive_and_check() { touch #{archived}; }; " + preflight
      # Ruby reads an unquoted YES as true; Actions passes the literal text the script compares.
      ios_job = File.read(File.expand_path('../.github/workflows/beta.yml', __dir__))[/^  ios-upload:\n.*?^  ios-notes:/m]
      assert_match(/^      SNIP_SNAP_CONFIRM_TESTFLIGHT_UPLOAD: YES$/, ios_job)
      upload_archive = { 'SNIP_SNAP_CONFIRM_TESTFLIGHT_UPLOAD' => 'YES' }
      [upload, publish, archive].each do |command|
        output, status = Open3.capture2e(env.merge(upload_archive), '/bin/zsh', '-e', '-c', prefix + command, chdir: @repo)
        assert status.success?, output
      end
      File.delete(marker)
      File.delete(archived)
      git('tag', 'v0.7.0')
      commit('appcast.xml')
      git('push', '-q', 'origin', 'main', '--tags')
      git('checkout', '-q', '--detach', source)
      [upload, publish, archive].each do |command|
        output, status = Open3.capture2e(env.merge(upload_archive), '/bin/zsh', '-e', '-c', prefix + command, chdir: @repo)
        refute status.success?, "Retry accepted a version already promoted stable: #{output}"
        assert_includes output, 'must be newer than v0.7.0'
      end
      refute File.exist?(marker), 'Retry created a new beta after stable promotion'
      refute File.exist?(archived), 'Retry signed an archive for upload after stable promotion'
      output, status = Open3.capture2e(env, '/bin/zsh', '-e', '-c', prefix + archive, chdir: @repo)
      assert status.success?, "A local archive without an upload ran the upload checks: #{output}"
      assert File.exist?(archived)
      output, status = Open3.capture2e(env, '/bin/zsh', '-e', '-c',
                                     prefix + 'release_exists=1; ' + publish, chdir: @repo)
      assert status.success?, "Recovery of an existing matching beta was blocked: #{output}"
      refute File.exist?(marker), 'Existing beta recovery must not create a release'
    end
  end

  def run_step(step, env)
    script = File.join(@repo, '.step.sh')
    File.write(script, step.fetch('run'))
    shell = step.fetch('shell', 'bash -e {0}').split.map { |part| part == '{0}' ? script : part }
    output, status = Open3.capture2e(env, *shell, chdir: @repo)
    File.delete(script)
    [output, status]
  end

  def candidate_fixture
    FileUtils.mkdir_p(File.join(@repo, 'scripts'))
    FileUtils.cp(SCRIPT, File.join(@repo, 'scripts/ci-changes.rb'))
    git('add', '.')
    git('commit', '-qm', 'CI tools')
    remote = File.join(@repo, 'origin.git')
    git('init', '-q', '--bare', '--initial-branch=main', remote)
    git('remote', 'add', 'origin', remote)
    git('push', '-q', 'origin', 'main')
    workflow = YAML.load_file(File.expand_path('../.github/workflows/beta-candidate.yml', __dir__))
    workflow.fetch('jobs').fetch('test')
  end

  # Pushes one commit to origin main from a scratch clone, as a later merge would.
  def push_to_main(path)
    Dir.mktmpdir('snip-snap-pusher-') do |clone|
      output, status = Open3.capture2e('git', 'clone', '-q', File.join(@repo, 'origin.git'), clone)
      raise output unless status.success?
      FileUtils.mkdir_p(File.dirname(File.join(clone, path)))
      File.write(File.join(clone, path), Time.now.to_f.to_s)
      [%w[add -A], ['-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', '-c', 'commit.gpgsign=false',
                    'commit', '-qm', path], %w[push -q origin main], %w[rev-parse HEAD]].map do |args|
        output, status = Open3.capture2e('git', '-C', clone, *args)
        raise output unless status.success?
        output.strip
      end.last
    end
  end

  def candidate_env(source, summary)
    File.write(summary, '')
    { 'GITHUB_SHA' => source, 'GITHUB_REF' => 'refs/heads/main', 'GITHUB_REF_NAME' => 'main',
      'GITHUB_STEP_SUMMARY' => summary, 'RUNNER_TEMP' => @repo, 'SNIP_SNAP_CANDIDATE_POLL_SECONDS' => '2' }
  end

  def assert_stopped_as_stale(output, summary, source, main)
    assert_includes output, 'A newer commit on main replaced this candidate'
    text = File.read(summary)
    assert_includes text, 'Beta candidate stopped'
    assert_includes text, "Candidate: `#{source}`"
    assert_includes text, "Observed `main`: `#{main}`"
  end

  def test_candidates_never_cancel_each_other
    workflow = YAML.load_file(File.expand_path('../.github/workflows/beta-candidate.yml', __dir__))
    # GitHub may admit back-to-back pushes in either order, so no candidate or rerun may cancel another.
    refute workflow.key?('concurrency')
    %w[test build-matrix].each do |name|
      job = workflow.fetch('jobs').fetch(name)
      refute job.key?('concurrency'), name
      steps = job.fetch('steps')
      assert_equal 0, steps.first.fetch('with').fetch('fetch-depth'), name
      check = steps.index { |entry| entry['name'] == 'Check current source' }
      assert_operator check, :<, steps.index { |entry| entry['run'].to_s.include?('MetalToolchain') }, name
      assert_includes steps.fetch(check).fetch('run'), 'scripts/ci-changes.rb candidate "$GITHUB_SHA" "$GITHUB_REF"'
    end
  end

  # The build matrix runs on its own Mac beside the tests. Both stop themselves once a newer push
  # replaces the candidate, and a failure in either fails the run that Beta delivery follows.
  def test_candidate_tests_and_build_matrix_run_side_by_side
    jobs = YAML.load_file(File.expand_path('../.github/workflows/beta-candidate.yml', __dir__)).fetch('jobs')
    work = { 'test' => 'scripts/test.sh', 'build-matrix' => 'scripts/build-matrix.sh' }
    runs = work.keys.to_h { |name| [name, jobs.fetch(name).fetch('steps').map { |entry| entry['run'].to_s }] }
    work.each do |name, script|
      assert_equal 'current', jobs.fetch(name).fetch('needs'), name
      step = runs.fetch(name).find { |run| run.include?(script) }
      refute_nil step, "#{name} does not run #{script}"
      assert_includes step, 'scripts/ci-changes.rb candidate "$GITHUB_SHA" "$GITHUB_REF" --'
      other = work.fetch((work.keys - [name]).first)
      refute(runs.fetch(name).any? { |run| run.include?(other) }, "#{name} also runs #{other}")
    end
  end

  # A burst of merges queues one candidate per push; a stale one must stop before asking for a Mac.
  def test_stale_candidate_stops_on_linux_before_requesting_a_mac
    jobs = YAML.load_file(File.expand_path('../.github/workflows/beta-candidate.yml', __dir__)).fetch('jobs')
    assert_match(/\Aubuntu-/, jobs.fetch('current').fetch('runs-on'))
    assert_equal 'current', jobs.fetch('test').fetch('needs')
    assert_equal 'current', jobs.fetch('build-matrix').fetch('needs')
    assert_equal 0, jobs.fetch('current').fetch('steps').first.fetch('with').fetch('fetch-depth')
  end

  # Without cancellation, the newest head survives whichever candidate starts first,
  # because each candidate's own decision does not depend on the other. The Linux pre-check and
  # the Mac jobs' own checks decide the same way.
  def test_older_candidate_stops_and_newer_proceeds_whichever_starts_first
    candidate_fixture
    jobs = YAML.load_file(File.expand_path('../.github/workflows/beta-candidate.yml', __dir__)).fetch('jobs')
    checks = %w[current test build-matrix].map do |job|
      jobs.fetch(job).fetch('steps').find { |entry| entry['name'] == 'Check current source' }
    end
    assert_equal 1, checks.map { |check| check.fetch('run') }.uniq.length
    older = git('rev-parse', 'HEAD')
    newer = push_to_main('SnipSnap/Panel.swift')
    git('fetch', '-q', 'origin', 'main')
    summary = File.join(@repo, 'step-summary')
    checks.product([[newer, older], [older, newer]]).each do |check, order|
      order.each do |source|
        git('checkout', '-q', '--detach', source)
        output, status = run_step(check, candidate_env(source, summary))
        if source == newer
          assert status.success?, output
          assert_empty File.read(summary)
        else
          refute status.success?, 'The older candidate kept running after a newer push'
          assert_stopped_as_stale(output, summary, older, newer)
        end
      end
    end
  end

  # Stub suite for the real Run tests step: it logs, then leaves a grandchild that ignores TERM.
  def stub_suite(exit_code = nil)
    suite = exit_code ? "exit #{exit_code}" : <<~SH
      /bin/sh -c 'trap "" TERM; echo $$ > "$SUITE_CHILD"; while :; do sleep 0.1; done' &
      wait
    SH
    File.write(File.join(@repo, 'scripts/test.sh'), "#!/bin/bash\necho 'suite started'\n#{suite}\n")
    File.write(File.join(@repo, 'scripts/build-matrix.sh'), "#!/bin/bash\necho 'matrix built'\n")
    File.chmod(0o755, File.join(@repo, 'scripts/test.sh'), File.join(@repo, 'scripts/build-matrix.sh'))
  end

  def test_running_older_candidate_stops_itself_when_a_newer_push_lands
    run = candidate_fixture.fetch('steps').find { |entry| entry['name'] == 'Run tests' }
    older = git('rev-parse', 'HEAD')
    git('checkout', '-q', '--detach', older)
    stub_suite
    summary = File.join(@repo, 'step-summary')
    child = File.join(@repo, 'suite-child')
    log = File.join(@repo, 'step.log')
    script = File.join(@repo, '.run-tests.sh')
    File.write(script, run.fetch('run'))
    runner = Process.spawn(candidate_env(older, summary).merge('SUITE_CHILD' => child), '/bin/bash', '-e', script,
                           chdir: @repo, %i[out err] => log, pgroup: true)
    deadline = Time.now + 30
    sleep 0.1 until (File.exist?(child) && !File.read(child).strip.empty?) || Time.now > deadline
    assert File.exist?(child), "The suite did not start: #{File.read(log)}"
    push_to_main('docs/notes.md')
    assert_nil exit_status(runner, 5), 'A docs-only push stopped a current candidate'
    newer = push_to_main('SnipSnap/Panel.swift')
    status = exit_status(runner, 30)
    refute_nil status, 'The older candidate kept testing after a newer push'
    refute status.success?
    assert_stopped_as_stale(File.read(log), summary, older, newer)
    suite = Integer(File.read(child))
    deadline = Time.now + 5
    sleep 0.1 while (Process.kill(0, suite) rescue false) && Time.now < deadline
    assert_raises(Errno::ESRCH, 'A suite process outlived the stopped candidate') { Process.kill(0, suite) }
    assert_includes File.read(File.join(@repo, 'snip-snap-ci/beta-candidate.log')), 'suite started'

    # The newer head's candidate runs the real step to completion, and a failing suite still fails it.
    git('fetch', '-q', 'origin', 'main')
    git('checkout', '-q', '--detach', newer)
    { nil => true, 7 => false }.each do |code, passes|
      code ? stub_suite(code) : File.write(File.join(@repo, 'scripts/test.sh'), "#!/bin/bash\necho 'suite passed'\n")
      output, status = run_step(run, candidate_env(newer, summary))
      assert_equal passes, status.success?, output
      assert_empty File.read(summary)
    end
    assert_includes File.read(File.join(@repo, 'snip-snap-ci/beta-candidate.log')), 'suite started'
  ensure
    if runner
      [-runner, (Integer(File.read(child)) if child && File.exist?(child) && !File.read(child).strip.empty?)].compact.each do |pid|
        Process.kill('KILL', pid) rescue nil
      end
      Process.wait(runner) rescue nil
    end
  end

  def test_stalled_recheck_leaves_the_current_candidate_testing
    candidate_fixture
    source = git('rev-parse', 'HEAD')
    git('checkout', '-q', '--detach', source)
    git('config', 'protocol.ext.allow', 'always')
    summary = File.join(@repo, 'step-summary')
    started = File.join(@repo, 'started')
    rechecking = File.join(@repo, 'rechecking')
    # The suite runs until a recheck reaches the stalled remote, so the recheck always happens mid-suite.
    tests = "/bin/sh -c 'touch #{started}; i=0; " \
            "while [ ! -e #{rechecking} ] && [ $i -lt 300 ]; do sleep 0.1; i=$((i+1)); done'"
    command = "/usr/bin/ruby scripts/ci-changes.rb candidate \"$GITHUB_SHA\" \"$GITHUB_REF\" -- #{tests}"
    runner = Process.spawn(candidate_env(source, summary), '/bin/bash', '-c', command,
                           chdir: @repo, %i[out err] => File.join(@repo, 'candidate.log'))
    deadline = Time.now + 30
    sleep 0.05 until File.exist?(started) || Time.now > deadline
    # Every later recheck now hangs on a remote that never answers. The duration names this test's own fetch.
    stalled = "sleep 31.#{Process.pid}"
    # git runs the ext:: command from the fixture repo; a relative path keeps `%` in TMPDIR out of its placeholders.
    remote = File.join(@repo, 'stalled-remote')
    File.write(remote, "#!/bin/sh\ntouch rechecking\nexec #{stalled}\n")
    File.chmod(0o755, remote)
    git('remote', 'set-url', 'origin', 'ext::./stalled-remote')
    status = exit_status(runner, 30)
    output = File.read(File.join(@repo, 'candidate.log'))
    refute_nil status, "The candidate did not finish: #{output}"
    runner = nil
    assert status.success?, output
    assert_includes output, 'Could not recheck the candidate; tests continue'
    assert_empty File.read(summary)
    output, status = Open3.capture2e('/usr/bin/pgrep', '-f', stalled)
    refute status.success?, "A stalled fetch outlived its recheck: #{output}"
    output, status = Open3.capture2e(candidate_env(source, summary), '/usr/bin/ruby', SCRIPT, 'candidate', source,
                                     'refs/heads/main', chdir: @repo)
    refute status.success?, 'A candidate started without a completed freshness check'
    assert_includes output, 'did not finish within'
  ensure
    if runner
      Process.kill('KILL', runner) rescue nil
      Process.wait(runner) rescue nil
    end
  end

  def exit_status(pid, seconds)
    deadline = Time.now + seconds
    until (status = Process.wait2(pid, Process::WNOHANG)&.last) || Time.now > deadline
      sleep 0.1
    end
    status
  end

  def test_partial_retry_rejects_an_older_build_after_a_newer_beta_published
    FileUtils.mkdir_p(File.join(@repo, 'scripts'))
    FileUtils.cp(File.expand_path('release-policy.sh', __dir__), File.join(@repo, 'scripts/release-policy.sh'))
    git('add', '.')
    git('commit', '-qm', 'Prepared beta source')
    source = git('rev-parse', 'HEAD')
    File.write(File.join(@repo, 'appcast.xml'),
               '<rss><channel><item><sparkle:version>7</sparkle:version></item>' \
               '<item><sparkle:version>8</sparkle:version></item></channel></rss>')
    git('add', 'appcast.xml')
    git('commit', '-qm', 'Publish beta 8')
    Dir.mktmpdir('snip-snap-build-retry-') do |root|
      remote = File.join(root, 'origin.git')
      git('init', '-q', '--bare', remote)
      git('remote', 'add', 'origin', remote)
      git('push', '-q', 'origin', 'main')
      git('checkout', '-q', '--detach', source)
      jobs = YAML.load_file(File.expand_path('../.github/workflows/beta.yml', __dir__)).fetch('jobs')
      %w[mac-build ios-upload].each do |name|
        steps = jobs.fetch(name).fetch('steps')
        check = steps.index { |step| step['name'] == 'Check current build' }
        refute_nil check, "#{name} has no published-build check"
        protected_work = steps.index do |step|
          step.fetch('env', {}).values.any? { |value| value.to_s.include?('secrets.') } ||
            step['run'].to_s.match?(/ci-apple-setup\.sh setup|testflight\.sh|release\.sh|publish-beta\.sh/)
        end
        assert_operator check, :<, protected_work, "#{name} loads protected inputs or publishes before its check"
        # A retry of build 7 after 8 published, a same-build retry, and a newer build.
        { '7' => false, '8' => true, '9' => true }.each do |build, accepted|
          env = { 'SNIP_SNAP_BUILD_NUMBER' => build, 'RUNNER_TEMP' => root }
          output, status = run_step(steps.fetch(check), env)
          assert_equal accepted, status.success?, "#{name} build #{build}: #{output}"
          assert_includes output, 'build 7 is older than published build 8' unless accepted
          assert_equal source, git('rev-parse', 'HEAD')
          assert_empty git('status', '--porcelain')
        end
      end
    end
  end

  def test_ios_delivery_keeps_matching_symbols_before_testflight_upload
    steps = YAML.load_file(File.expand_path('../.github/workflows/beta.yml', __dir__))
                .fetch('jobs').fetch('ios-upload').fetch('steps')
    archive = steps.index { |step| step['run'].to_s.include?('testflight.sh archive') }
    symbols = steps.index { |step| step['name'] == 'Keep iOS beta symbols' }
    upload = steps.index { |step| step['run'].to_s.include?('testflight.sh upload') }
    assert_operator archive, :<, symbols
    assert_operator symbols, :<, upload
    config = steps.fetch(symbols)
    assert config.fetch('uses').start_with?('actions/upload-artifact@')
    settings = config.fetch('with')
    assert_equal 'ios-beta-symbols-${{ needs.prepare.outputs.version }}-${{ needs.prepare.outputs.build }}' \
                 '-attempt-${{ github.run_attempt }}',
                 settings.fetch('name')
    archive_path = 'artifacts/testflight-${{ needs.prepare.outputs.version }}-${{ needs.prepare.outputs.build }}' \
                   '/SnipSnap-iOS.xcarchive'
    assert_equal ["#{archive_path}/dSYMs/", "#{archive_path}/SnipSnapSource.plist", "#{archive_path}/BinaryUUIDs.txt"],
                 settings.fetch('path').lines.map(&:strip)
    uuids = steps.index { |step| step['name'] == 'Record iOS binary UUIDs' }
    assert_operator archive, :<, uuids
    assert_operator uuids, :<, symbols
    assert_equal archive_path, steps.fetch(uuids).fetch('env').fetch('ARCHIVE_PATH')
    assert_equal 'error', settings.fetch('if-no-files-found')
    assert_equal 90, settings.fetch('retention-days')
    testflight = File.read(File.expand_path('testflight.sh', __dir__))
    assert_includes testflight, 'release_root="${SNIP_SNAP_TESTFLIGHT_DIR:-$repo_dir/artifacts/testflight-$version-$build_number}"'
    assert_includes testflight, 'archive_path="${archive_path:-$release_root/SnipSnap-iOS.xcarchive}"'
    refute_includes steps.find { |step| step['name'] == 'Set release paths' }.fetch('run'), 'SNIP_SNAP_TESTFLIGHT_DIR'
  end

  def test_ios_delivery_records_the_app_and_extension_binary_uuids
    step = YAML.load_file(File.expand_path('../.github/workflows/beta.yml', __dir__))
               .fetch('jobs').fetch('ios-upload').fetch('steps')
               .find { |candidate| candidate['name'] == 'Record iOS binary UUIDs' }
    Dir.mktmpdir do |archive|
      app = File.join(archive, 'Products/Applications/Snip Snap iOS.app')
      share = File.join(app, 'PlugIns/SnipSnapShareExtension.appex')
      FileUtils.mkdir_p(share)
      { app => 'Snip Snap iOS', share => 'SnipSnapShareExtension' }.each do |bundle, executable|
        File.write(File.join(bundle, 'Info.plist'), <<~PLIST)
          <plist version="1.0"><dict><key>CFBundleExecutable</key><string>#{executable}</string></dict></plist>
        PLIST
      end
      FileUtils.cp('/bin/ls', File.join(app, 'Snip Snap iOS'))
      _, status = run_step(step, { 'ARCHIVE_PATH' => archive })
      refute status.success?, 'A missing extension binary must stop delivery'

      FileUtils.cp('/bin/cat', File.join(share, 'SnipSnapShareExtension'))
      output, status = run_step(step, { 'ARCHIVE_PATH' => archive })
      assert status.success?, output
      record = File.read(File.join(archive, 'BinaryUUIDs.txt'))
      assert_match(/^UUID: [0-9A-F-]{36} .*Snip Snap iOS$/, record)
      assert_match(/^UUID: [0-9A-F-]{36} .*SnipSnapShareExtension$/, record)
    end
  end

  def test_docs_only_pr_keeps_the_repository_wide_policy
    FileUtils.mkdir_p(File.join(@repo, 'scripts'))
    FileUtils.cp(File.expand_path('tracked-input-policy.sh', __dir__), File.join(@repo, 'scripts/tracked-input-policy.sh'))
    git('add', '.')
    git('commit', '-qm', 'Policy baseline')
    @base = git('rev-parse', 'HEAD')
    commit('docs/building.md')
    assert_equal NONE, selection('pr')
    workflow = YAML.load_file(File.expand_path('../.github/workflows/ci.yml', __dir__))
    step = workflow.fetch('jobs').fetch('changes').fetch('steps').find { |entry| entry['name'] == 'Check tracked inputs' }
    refute_nil step, 'Docs-only PRs must still run the existing repository-wide policy'
    output, status = Open3.capture2e('/bin/bash', '-e', '-c', step.fetch('run'), chdir: @repo)
    assert status.success?, output
    File.write(File.join(@repo, 'docs/building.md'), ['/Users', 'fixture-person', 'private'].join('/'))
    git('add', 'docs/building.md')
    git('commit', '-qm', 'Forbidden documentation value')
    output, status = Open3.capture2e('/bin/bash', '-e', '-c', step.fetch('run'), chdir: @repo)
    refute status.success?, 'The always-run policy accepted a forbidden documentation value'
    assert_includes output, 'personal home path'
    refute_includes output, 'fixture-person'
  end

  def test_feed_and_history_only_prs_keep_release_history_validation
    project = File.expand_path('..', __dir__)
    FileUtils.mkdir_p(File.join(@repo, 'scripts'))
    FileUtils.mkdir_p(File.join(@repo, 'docs/releases'))
    %w[changelog-tests.rb release-notes.rb].each do |name|
      FileUtils.cp(File.join(project, 'scripts', name), File.join(@repo, 'scripts', name))
    end
    FileUtils.cp(File.join(project, 'appcast.xml'), File.join(@repo, 'appcast.xml'))
    FileUtils.cp(File.join(project, 'docs/CHANGELOG.md'), File.join(@repo, 'docs/CHANGELOG.md'))
    FileUtils.cp(Dir.glob(File.join(project, 'docs/releases/*.md')), File.join(@repo, 'docs/releases'))
    git('add', '.')
    git('commit', '-qm', 'Release history baseline')
    @base = git('rev-parse', 'HEAD')
    workflow = YAML.load_file(File.join(project, '.github/workflows/ci.yml'))
    step = workflow.fetch('jobs').fetch('changes').fetch('steps').find { |entry| entry['name'] == 'Check release history' }
    refute_nil step, 'Feed-only PRs must retain the existing release-history validation'
    output, status = Open3.capture2e('/bin/bash', '-e', '-c', step.fetch('run'), chdir: @repo)
    assert status.success?, output
    File.open(File.join(@repo, 'appcast.xml'), 'a') { |file| file.write('<') }
    git('add', 'appcast.xml')
    git('commit', '-qm', 'Malformed feed')
    assert_equal NONE, selection('pr')
    output, status = Open3.capture2e('/bin/bash', '-e', '-c', step.fetch('run'), chdir: @repo)
    refute status.success?, "The lightweight job accepted a malformed feed: #{output}"
    FileUtils.cp(File.join(project, 'appcast.xml'), File.join(@repo, 'appcast.xml'))
    File.open(File.join(@repo, 'docs/CHANGELOG.md'), 'a') { |file| file.write('Unpublished history') }
    git('add', '.')
    git('commit', '-qm', 'Inconsistent changelog')
    assert_equal NONE, selection('pr')
    output, status = Open3.capture2e('/bin/bash', '-e', '-c', step.fetch('run'), chdir: @repo)
    refute status.success?, "The lightweight job accepted inconsistent history: #{output}"
  end

  def test_invalid_git_revision_fails_closed
    [['missing', 'HEAD'], ['', '']].each do |base, head|
      output, status = Open3.capture2e('/usr/bin/ruby', SCRIPT, 'pr', base, head, chdir: @repo)
      refute status.success?
      refute_includes output, 'mac=false'
    end
  end

  def test_docs_only_pr_needs_no_mac_runners
    %w[docs/building.md GLOSSARY.md THIRD_PARTY_NOTICES.md].each do |path|
      commit(path)
      assert_equal NONE, selection('pr'), path
      @base = git('rev-parse', 'HEAD')
    end
  end

  def test_mac_only_pr_skips_ios_but_keeps_common_checks
    commit('SnipSnap/Panel.swift')
    commit('SnipSnapTests/PanelTests.swift')
    commit('docs/notes.md')
    assert_equal MAC_ONLY, selection('pr')
  end

  def test_ios_only_pr_runs_policy_checks_without_package_or_mac_app_tests
    ['SnipSnapiOS/Composer.swift', 'SnipSnapiOSTests/ComposerTests.swift', 'SnipSnapiOSUITests/LaunchTests.swift',
     'SnipSnapShareExtension/ShareViewController.swift', 'Config/iOSShared.xcconfig',
     'Config/LocalIOS.entitlements', 'Config/LocalDev.iOS.entitlements'].each do |path|
      commit(path)
      assert_equal IOS_ONLY, selection('pr'), path
      @base = git('rev-parse', 'HEAD')
    end
    commit('SnipSnapiOS/Composer.swift')
    commit('SnipSnap/Panel.swift')
    assert_equal ALL, selection('pr')
  end

  def test_package_test_only_pr_skips_the_ios_job
    commit('Packages/SnipSnapLibrary/Tests/SnipSnapCoreTests/SnipTests.swift')
    commit('Packages/SnipSnapLibrary/Tests/SnipSnapCloudTests/SyncTests.swift')
    assert_equal MAC_ONLY, selection('pr')
    commit('Packages/SnipSnapLibrary/Sources/SnipSnapCore/Snip.swift')
    assert_equal ALL, selection('pr')
  end

  # The iOS tests link SnipSnapTestSupport, which lives under Tests/ but is no test target.
  def test_package_test_support_runs_both_groups
    ['Packages/SnipSnapLibrary/Tests/SnipSnapTestSupport/JSONSnipLibrary.swift',
     'Packages/SnipSnapLibrary/Tests/Fixture.json', 'Packages/SnipSnapLibrary/Package.swift'].each do |path|
      commit(path)
      assert_equal ALL, selection('pr'), path
      @base = git('rev-parse', 'HEAD')
    end
  end

  def test_tooling_the_test_jobs_never_run_needs_only_the_policy_checks
    ['scripts/release-notes.rb', 'scripts/dev-ios-simulator.sh', 'scripts/release-automation-tests.sh',
     '.github/workflows/beta.yml', '.github/workflows/beta-candidate.yml'].each do |path|
      commit(path)
      assert_equal POLICY_ONLY, selection('pr'), path
      @base = git('rev-parse', 'HEAD')
    end
    commit('scripts/release-notes.rb')
    commit('SnipSnapiOS/Composer.swift')
    assert_equal IOS_ONLY, selection('pr')
  end

  # Tooling on neither list, such as a file a CI step might read by a computed name, runs everything.
  def test_unknown_tooling_runs_every_test
    ['.github/xcode-ios', 'scripts/new-tool.sh', '.github/workflows/new.yml', 'scripts/release-notes',
     'scripts/ios-toolchain.rb.template', 'scripts/new-tests.sh', 'scripts/release-new.sh'].each do |path|
      commit(path)
      assert_equal ALL, selection('pr'), path
      @base = git('rev-parse', 'HEAD')
    end
  end

  def test_skippable_tooling_names_real_files_and_no_ci_input
    tracked = Dir.chdir(PROJECT) { CIChanges.git('ls-files', '-z', '--', 'scripts', '.github').split("\0") }
    assert_empty CIChanges::SKIPPABLE_TOOLING - tracked, 'Skippable tooling must name tracked files'
    assert_empty CIChanges::SKIPPABLE_TOOLING.select { |path| CIChanges.ci_test_input?(path) }, 'CI inputs never skip'
    assert_equal CIChanges::SKIPPABLE_TOOLING.uniq, CIChanges::SKIPPABLE_TOOLING
  end

  # Follows every script, action and tooling file the Mac and iOS jobs reach, by path, by file
  # name, or by require_relative, without following the policy list: those checks run for every
  # non-doc change. A file the jobs start to reach must join CI_TEST_INPUTS, and one they stop
  # reaching must leave it. Matching any tooling file's name errs toward running the tests.
  def test_ci_test_inputs_are_exactly_what_the_test_jobs_run
    tooling = Dir.chdir(PROJECT) { CIChanges.git('ls-files', '-z', '--', 'scripts', '.github').split("\0") }
    # A whole file name: an extension or more name may not follow it, though a full stop may.
    names = tooling.map do |path|
      [path, /(?<![A-Za-z0-9_.-])#{Regexp.escape(File.basename(path))}(?![A-Za-z0-9_-]|\.[A-Za-z0-9])/]
    end
    references = lambda do |text, directory|
      text = text.lines.reject { |line| line.strip.start_with?('#') }.join
      paths = text.scan(%r{(?:\./)?((?:scripts|\.github)/[A-Za-z0-9_./-]*[A-Za-z0-9_-])}).flatten
                  .select { |path| File.exist?(File.join(PROJECT, path)) }
      required = text.scan(/require_relative\s*\(?\s*['"]([^'"]+)['"]/).flatten.map do |name|
        File.join(directory, name.end_with?('.rb') ? name : "#{name}.rb")
      end
      # A bare file name refers to a file beside the one naming it.
      paths + required + names.select { |path, pattern| File.dirname(path) == directory && text.match?(pattern) }.map(&:first)
    end
    jobs = YAML.load_file(File.join(PROJECT, '.github/workflows/ci.yml')).fetch('jobs')
    pending = %w[mac ios].flat_map { |job| references.call(jobs.fetch(job).to_yaml, 'scripts') }
    seen = []
    until pending.empty?
      path = pending.shift
      next if seen.include?(path)
      seen << path
      next if path == 'scripts/policy-checks.sh'
      full = File.join(PROJECT, path)
      files = File.directory?(full) ? Dir[File.join(full, '**/*')].select { |file| File.file?(file) } : [full]
      assert files.all? { |file| File.file?(file) }, "#{path} is missing"
      files.each do |file|
        pending.concat(references.call(File.read(file, encoding: 'UTF-8'), File.dirname(file).delete_prefix("#{PROJECT}/")))
      end
    end
    seen.map! { |path| File.directory?(File.join(PROJECT, path)) ? "#{path}/" : path }
    # A file inside a listed folder is covered by the folder.
    seen.reject! { |path| seen.any? { |folder| folder.end_with?('/') && folder != path && path.start_with?(folder) } }
    expected = (seen + %w[.github/workflows/ci.yml scripts/ci-changes.rb]).uniq.sort
    assert_equal expected, CIChanges::CI_TEST_INPUTS.sort
  end

  def test_package_test_targets_are_the_manifests
    # The package tests run beside the policy checks and hold the package's .build lock, so read the
    # manifest from a scratch folder of its own, and parse only standard output.
    output, errors, status = Dir.mktmpdir('snip-snap-manifest-') do |scratch|
      Open3.capture3('swift', 'package', '--package-path', File.join(PROJECT, 'Packages/SnipSnapLibrary'),
                     '--scratch-path', scratch, 'dump-package')
    end
    assert status.success?, errors
    folder = lambda do |path|
      clean = Pathname.new("Packages/SnipSnapLibrary/#{path}").cleanpath.to_s
      clean.end_with?('/') ? clean : "#{clean}/"
    end
    targets = JSON.parse(output).fetch('targets')
    # A plugin can read any file, so the guard can't place a plugin's inputs.
    assert_empty targets.map { |target| target['type'] }.uniq - %w[regular executable test]
    assert_empty targets.flat_map { |target| target['pluginUsages'] || [] }
    # A local package dependency could live under an iOS-only path; remote ones are pinned.
    manifest = JSON.parse(output)
    assert_empty manifest.fetch('dependencies').map(&:keys).flatten.uniq - %w[sourceControl registry]
    tests, others = targets.partition { |target| target['type'] == 'test' }
    assert_equal tests.map { |target| folder.call(target['path'] || "Tests/#{target['name']}") }.sort,
                 CIChanges::PACKAGE_TEST_TARGETS.sort
    refute_empty others
    strings = lambda do |value|
      case value
      when Hash then value.values.flat_map { |item| strings.call(item) }
      when Array then value.flat_map { |item| strings.call(item) }
      when String then [value]
      else []
      end
    end
    # Another target's folder, and every path its manifest entry may name (sources, resources,
    # public headers, header search paths), resolved from that folder. Names that aren't paths
    # resolve inside it too, which errs toward running the iOS tests.
    others.each do |target|
      root = target['path'] || "Sources/#{target['name']}"
      inputs = [''] + strings.call(target.reject { |key, _| %w[name type path].include?(key) })
      inputs.map { |input| folder.call(File.join(root, input)) }.each do |input|
        CIChanges::PACKAGE_TEST_TARGETS.each do |test_folder|
          refute input.start_with?(test_folder) || test_folder.start_with?(input),
                 "#{target['name']} builds from #{input}, beside the #{test_folder} tests"
        end
      end
    end
  end

  def project
    @project ||= begin
      output, status = Open3.capture2e('/usr/bin/plutil', '-convert', 'json', '-o', '-',
                                       File.join(PROJECT, 'SnipSnap.xcodeproj/project.pbxproj'))
      assert status.success?, output
      JSON.parse(output)
    end
  end

  def clean(path)
    Pathname.new(path).cleanpath.to_s
  end

  def tracked?(path)
    @tracked ||= Dir.chdir(PROJECT) { CIChanges.git('ls-files', '-z').split("\0") }
    @tracked.include?(path)
  end

  # The xcconfig and every tracked file it includes, relative to the repository. A CI checkout
  # has no untracked local overrides.
  def xcconfig_chain(path, seen = [])
    return seen if path.nil?
    path = clean(path)
    return seen if seen.include?(path)
    seen << path
    File.read(File.join(PROJECT, path)).scan(/^\s*#include\??\s+"([^"]+)"/).flatten.each do |name|
      included = File.join(File.dirname(path), name)
      xcconfig_chain(included, seen) if tracked?(clean(included))
    end
    seen
  end

  # An xcconfig's assignments in Xcode's order, each tracked include inline where it appears:
  # [name, condition, value]. A backslash at a line's end continues it.
  def xcconfig_assignments(path, seen = [])
    path = clean(path)
    return [] if seen.include?(path)
    seen << path
    File.read(File.join(PROJECT, path)).gsub(/\\\r?\n/, ' ').lines.flat_map do |line|
      line = line.sub(%r{//.*}, '')
      if (include = line.match(/\A\s*#include\??\s+"([^"]+)"/))
        included = clean(File.join(File.dirname(path), include[1]))
        tracked?(included) ? xcconfig_assignments(included, seen) : []
      elsif (setting = line.match(/\A\s*([A-Za-z_][A-Za-z0-9_]*)((?:\[[^\]]*\])*)\s*=(.*)\z/m))
        [[setting[1], setting[2], setting[3].strip]]
      else
        []
      end
    end
  end

  def build_setting_assignments(settings)
    settings.map do |key, value|
      name, condition = key.match(/\A([^\[]*)(.*)\z/).captures
      [name, condition, [value].flatten.join(' ')]
    end
  end

  # Paths named in a configuration's build settings, from its assignments in Xcode's order. An
  # assignment for another platform's SDKs doesn't apply; any version of the target's own does. A later plain assignment
  # replaces earlier plain ones; a conditional one adds a value. $(inherited) takes each value the
  # setting held before. Each variable expands to every value it may hold, so every path a build
  # might use is checked. Xcode resolves them from the project folder. A path whose location
  # depends on a variable this can't expand fails, so the guard never passes a path it couldn't
  # place.
  def setting_paths(assignments, target_name, configuration)
    families = ios_target?(target_name) ? %w[iphoneos iphonesimulator] : %w[macosx]
    inherited = /\$[({]inherited[)}]/
    candidates = {}
    assignments.each do |name, condition, value|
      sdk = condition[/sdk=([^\],]+)/, 1]
      # The pattern's platform name, before any version or wildcard, must fit one of the target's.
      platform = sdk.to_s.strip[/\A[a-z]*/]
      next if sdk && families.none? { |family| family.start_with?(platform) || platform.start_with?(family) }
      earlier = candidates[name] || []
      bases = earlier.empty? ? [''] : earlier.map(&:first)
      composed = (value.match?(inherited) ? bases.map { |base| value.gsub(inherited) { base } } : [value])
                 .map { |item| [item, !condition.empty?] }
      kept = condition.empty? ? earlier.select { |_, conditional| conditional } : earlier
      candidates[name] = (kept + composed).uniq
    end
    candidates = candidates.transform_values { |values| values.map(&:first) }
    fixed = { 'TARGET_NAME' => target_name, 'PROJECT_NAME' => 'SnipSnap', 'CONFIGURATION' => configuration,
              'inherited' => '',
              'SRCROOT' => '.', 'PROJECT_DIR' => '.', 'SOURCE_ROOT' => '.' }
    # Build output and toolchain locations lie outside the repository.
    %w[BUILT_PRODUCTS_DIR TARGET_BUILD_DIR CONFIGURATION_BUILD_DIR BUILD_DIR BUILD_ROOT OBJROOT SYMROOT
       DERIVED_FILE_DIR PROJECT_TEMP_DIR TARGET_TEMP_DIR SDKROOT SDK_DIR DEVELOPER_DIR PLATFORM_DIR
       PLATFORM_DEVELOPER_DIR TOOLCHAIN_DIR DT_TOOLCHAIN_DIR].each { |name| fixed[name] = "/#{name}" }
    fixed.each { |name, value| candidates[name] = [value] }
    reference = /\$[({]([A-Za-z_][A-Za-z0-9_]*)[)}]/
    values = candidates.reject { |name, _| fixed.key?(name) }.values.flatten.uniq
    20.times do
      expanded = values.flat_map do |value|
        offset = 0
        match = nil
        while (found = reference.match(value, offset))
          break match = found if candidates.key?(found[1])
          offset = found.end(0)
        end
        match ? candidates.fetch(match[1]).map { |candidate| match.pre_match + candidate + match.post_match } : [value]
      end.uniq
      assert expanded.size <= 4096, "#{target_name} settings expand to too many values to check"
      break if expanded == values
      values = expanded
    end
    values.flat_map { |value| value.split(/[\s"']+/) }
          .select { |token| token.include?('/') && !token.start_with?('@', '/') }
          .map do |token|
            refute_match(reference, token, "#{target_name} names a path through a setting this can't expand")
            clean(token)
          end.uniq
  end

  # Each target's ID, and every file it builds from: build phase files, and every path its
  # configurations name, with the project's xcconfigs and settings and every tracked include.
  def project_targets
    objects = project.fetch('objects')
    root = objects.fetch(project.fetch('rootObject'))
    paths = {}
    visit = lambda do |id, parent|
      node = objects.fetch(id)
      location = case node['sourceTree']
                 when '<group>' then [parent, node['path']].compact.reject(&:empty?).join('/')
                 when 'SOURCE_ROOT' then node['path'].to_s
                 when 'BUILT_PRODUCTS_DIR', 'SDKROOT', 'DEVELOPER_DIR' then nil
                 else flunk("#{node['path'] || node['name']} has an unplaced source tree #{node['sourceTree'].inspect}")
                 end
      paths[id] = location.nil? || location.empty? ? location : clean(location)
      node.fetch('children', []).each { |child| visit.call(child, paths.fetch(id) || '') }
    end
    visit.call(root.fetch('mainGroup'), '')
    configuration_paths = lambda do |list, target_name|
      objects.fetch(list).fetch('buildConfigurations').flat_map do |id|
        config = objects.fetch(id)
        name = config.fetch('name')
        project_config = objects.fetch(root.fetch('buildConfigurationList')).fetch('buildConfigurations')
                                .map { |item| objects.fetch(item) }.find { |item| item['name'] == name } || {}
        chains = [project_config, config].map { |item| xcconfig_chain(paths[item['baseConfigurationReference']]) }
        # Xcode's order: the project's xcconfig and settings, then the target's.
        assignments = [project_config, config].flat_map do |item|
          base = paths[item['baseConfigurationReference']]
          (base ? xcconfig_assignments(base) : []) + build_setting_assignments(item.fetch('buildSettings', {}))
        end
        chains.flatten + setting_paths(assignments, target_name, name)
      end
    end
    root.fetch('targets').map do |id|
      target = objects.fetch(id)
      sources = target.fetch('buildPhases').flat_map do |phase|
        objects.fetch(phase).fetch('files', []).flat_map do |file|
          reference = objects.fetch(file)['fileRef']
          # A localized resource builds from every language's file in its variant group.
          variants = reference && objects.fetch(reference)['isa'] == 'PBXVariantGroup'
          variants ? objects.fetch(reference).fetch('children').map { |child| paths[child] } : [paths[reference]]
        end
      end
      files = (sources + configuration_paths.call(target.fetch('buildConfigurationList'), target.fetch('name'))).compact.uniq
      [target.fetch('name'), { id: id, paths: files }]
    end.to_h
  end

  # The guards below place inputs only for what the project uses today: files in Sources,
  # Frameworks, Resources and Copy Files phases (localized variants included), and build
  # settings. A Run Script phase, build rule, synchronized folder, scheme action, test plan, other
  # local package or package plugin can read any file, including skippable tooling or iOS-only
  # paths, so each fails here until the guards learn to place its inputs.
  KNOWN_PROJECT_OBJECTS = %w[
    PBXBuildFile PBXContainerItemProxy PBXCopyFilesBuildPhase PBXFileReference PBXFrameworksBuildPhase
    PBXGroup PBXNativeTarget PBXProject PBXResourcesBuildPhase PBXSourcesBuildPhase PBXTargetDependency
    PBXVariantGroup
    XCBuildConfiguration XCConfigurationList XCLocalSwiftPackageReference XCRemoteSwiftPackageReference
    XCSwiftPackageProductDependency
  ].freeze
  KNOWN_TARGET_KEYS = %w[
    buildConfigurationList buildPhases buildRules dependencies isa name packageProductDependencies
    productName productReference productType
  ].freeze

  def test_project_uses_only_inputs_the_guards_can_place
    objects = project.fetch('objects').values
    assert_empty objects.map { |object| object['isa'] }.uniq - KNOWN_PROJECT_OBJECTS
    objects.select { |object| object['isa'] == 'PBXNativeTarget' }.each do |target|
      assert_empty target.keys - KNOWN_TARGET_KEYS, target['name']
      assert_empty target.fetch('buildRules'), target['name']
    end
    local_packages = objects.select { |object| object['isa'] == 'XCLocalSwiftPackageReference' }
    assert_equal ['Packages/SnipSnapLibrary'], local_packages.map { |package| package['relativePath'] }
    schemes = Dir[File.join(PROJECT, 'SnipSnap.xcodeproj/xcshareddata/xcschemes/*.xcscheme')]
    refute_empty schemes
    schemes.each do |scheme|
      actions = REXML::XPath.match(REXML::Document.new(File.read(scheme)), '//PreActions | //PostActions | //TestPlans')
      assert_empty actions, "#{File.basename(scheme)} runs scheme actions or a test plan"
    end
  end

  def ios_target?(name)
    name.match?(/iOS|ShareExtension/)
  end

  # Every file and path a target builds from, changed alone, runs that target's tests: iOS
  # sources, package test targets and skippable tooling never feed a Mac target, and Mac-only
  # paths, package test targets and skippable tooling never feed an iOS target.
  def test_every_project_input_runs_its_targets_tests
    targets = project_targets
    assert_equal 4, targets.keys.count { |name| ios_target?(name) }
    targets.each do |name, target|
      group = ios_target?(name) ? 'ios' : 'mac_tests'
      # A folder input, such as a folder reference or a search path, stands for every file inside it.
      inputs = target[:paths].flat_map do |path|
        next [path] unless File.directory?(File.join(PROJECT, path))
        tracked?(path)
        ["#{path}/file", *@tracked.select { |file| file.start_with?("#{path}/") }]
      end
      skipped = inputs.reject { |path| CIChanges.selection([path]).fetch(group) }
      assert_empty skipped, "#{name} builds from paths that skip its tests"
    end
  end

  def test_no_mac_target_builds_from_an_ios_only_path
    mac_targets = project_targets.reject { |name, _| ios_target?(name) }
    assert_includes mac_targets.keys, 'SnipSnap'
    assert_includes mac_targets.keys, 'SnipSnapTests'
    mac_targets.each do |name, target|
      assert target[:paths].any? { |path| path.end_with?('.xcconfig') }, name
      assert target[:paths].any? { |path| path.end_with?('.swift') }, name
      inputs = target[:paths].select { |path| path.start_with?(*CIChanges::IOS_ONLY_PREFIXES) }
      assert_empty inputs, "#{name} builds from iOS-only paths"
    end
  end

  def test_no_app_scheme_or_target_builds_the_package_tests
    targets = project_targets
    targets.each do |name, target|
      assert_empty target[:paths].select { |path| path.start_with?(*CIChanges::PACKAGE_TEST_TARGETS) }, name
    end
    schemes = Dir[File.join(PROJECT, 'SnipSnap.xcodeproj/xcshareddata/xcschemes/*.xcscheme')]
    assert_includes schemes.map { |scheme| File.basename(scheme) }, 'SnipSnapiOS.xcscheme'
    ids = targets.values.map { |target| target[:id] }
    schemes.each do |scheme|
      references = REXML::XPath.match(REXML::Document.new(File.read(scheme)), '//BuildableReference')
      refute_empty references, File.basename(scheme)
      references.each do |reference|
        label = "#{File.basename(scheme)} #{reference.attributes['BlueprintName']}"
        assert_equal 'container:SnipSnap.xcodeproj', reference.attributes['ReferencedContainer'], label
        assert_includes ids, reference.attributes['BlueprintIdentifier'], label
      end
    end
  end

end
