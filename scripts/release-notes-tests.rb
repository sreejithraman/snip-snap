require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require 'json'
require_relative 'release-notes'

class ReleaseNotesTest < Minitest::Test
  def setup
    @github_repo = ENV.delete('SNIP_SNAP_RELEASE_NOTES_GITHUB_REPO')
    @dir = Dir.mktmpdir('snip-snap-notes-')
    git('init', '-q', '--initial-branch=main')
    git('config', 'maintenance.auto', 'false')
    git('config', 'gc.auto', '0')
    git('config', 'user.name', 'Test')
    git('config', 'user.email', 'test@example.invalid')
    commit('Shared/base.swift', 'Initial release')
    git('tag', 'v0.4.1')
    commit('SnipSnap/Panel.swift', 'Fix Mac panel contrast (#1)')
    FileUtils.mkdir_p(File.join(@dir, 'SnipSnap.xcodeproj'))
    File.write(File.join(@dir, 'SnipSnap.xcodeproj/project.pbxproj'), 'Mac file reference')
    git('add', '.')
    git('commit', '--amend', '--no-edit', '-q')
    git('tag', 'v0.5.0-beta.1')
    commit('SnipSnapiOS/Paste.swift', 'Fix iPhone paste (#2)')
    commit('Shared/Sync.swift', 'Fix sync & recovery (#3)')
    commit('appcast.xml', 'Publish Snip Snap 0.5.0 beta 2')
    commit('docs/check.md', 'Update contributor docs')
  end

  def teardown
    ENV['SNIP_SNAP_RELEASE_NOTES_GITHUB_REPO'] = @github_repo
    FileUtils.remove_entry(@dir)
  end

  def git(*args)
    config_environment = {
      'GIT_CONFIG_NOSYSTEM' => '1',
      'GIT_CONFIG_GLOBAL' => File::NULL
    }
    out, status = Open3.capture2e(config_environment, 'git', '-C', @dir, *args)
    raise out unless status.success?
    out.strip
  end

  def commit(path, message)
    FileUtils.mkdir_p(File.dirname(File.join(@dir, path)))
    File.write(File.join(@dir, path), message)
    git('add', path)
    git('commit', '-qm', message)
  end

  def notes(channel, source = 'HEAD')
    ReleaseNotes.generate(@dir, source, '0.5.0', '2', channel)
  end

  def test_beta_uses_previous_beta_and_splits_platforms
    result = notes('beta')
    refute_includes result.fetch('mac'), 'iPhone'
    refute_includes result.fetch('mac'), 'contrast'
    assert_includes result.fetch('ios'), 'Fix iPhone paste'
    %w[mac ios].each do |platform|
      assert_includes result.fetch(platform), 'Fix sync & recovery'
      refute_includes result.fetch(platform), 'Publish Snip'
      refute_includes result.fetch(platform), 'contributor docs'
    end
  end

  def test_coalesced_merges_include_every_unpublished_change
    commit('SnipSnap/Panel.swift', 'Keep Mac editor selection (#10)')
    commit('SnipSnapiOS/Paste.swift', 'Keep iPhone pasted images (#11)')
    result = notes('beta')
    assert_includes result.fetch('mac'), 'Keep Mac editor selection'
    assert_includes result.fetch('mac'), 'Fix sync & recovery'
    assert_includes result.fetch('ios'), 'Fix iPhone paste'
    assert_includes result.fetch('ios'), 'Keep iPhone pasted images'
    refute_includes result.fetch('ios'), 'Keep Mac editor selection'
    refute_includes result.fetch('mac'), 'Keep iPhone pasted images'
  end

  def test_stable_covers_all_changes_since_previous_stable
    result = notes('stable')
    assert_includes result.fetch('mac'), 'Fix Mac panel contrast'
    refute_includes result.fetch('ios'), 'Fix Mac panel contrast'
    assert_includes result.fetch('ios'), 'Fix iPhone paste'
    assert_includes result.fetch('github'), "## Mac\n"
    assert_includes result.fetch('github'), "## iOS\n"
  end

  def test_internal_titles_do_not_leak_into_future_beta_or_stable_notes
    commit('Config/Shared.xcconfig', 'Set Snip Snap 0.5.0 for CLI beta')
    commit('Shared/Version.swift', 'Bump release version to 0.5.0')
    commit('Shared/Reverted.swift', 'Revert direct CLI merge for PR review (#4)')
    commit('Shared/Internal.swift', 'refactor: simplify internal library adapters')
    commit('.github/workflows/ci.yml', 'Fix iPhone test workflow')
    commit('SnipSnap/Panel.swift', 'Update version label to prevent Mac truncation (#5)')

    %w[beta stable].each do |channel|
      result = notes(channel)
      %w[mac ios github].each do |platform|
        text = result.fetch(platform)
        refute_includes text, 'Set Snip Snap'
        refute_includes text, 'Bump release version'
        refute_includes text, 'Revert direct CLI'
        refute_includes text, 'internal library adapters'
        refute_includes text, 'test workflow'
      end
      assert_includes result.fetch('mac'), 'Update version label to prevent Mac truncation'
      refute_includes result.fetch('ios'), 'version label'
      assert_includes result.fetch('ios'), 'Fix iPhone paste'
    end
  end

  def test_authored_commit_notes_describe_the_visible_change_and_can_omit_internal_work
    commit('SnipSnap/Panel.swift', "Centralize native editor reconciliation\n\nRelease-Note: Keep unsaved snip edits when returning to the Mac app.")
    commit('Shared/Internal.swift', <<~MESSAGE)
      Replace internal library adapter

      Release-Note: Superseded draft wording.

      ## Evidence

      Release-Note: none
    MESSAGE
    commit('SnipSnapiOS/Paste.swift', "Revert iPhone paste change\n\nRelease-Note: Restore pasting images into the iPhone composer.")

    %w[beta stable].each do |channel|
      result = notes(channel)
      assert_includes result.fetch('mac'), 'Keep unsaved snip edits when returning to the Mac app.'
      refute_includes result.fetch('ios'), 'unsaved snip edits'
      assert_includes result.fetch('ios'), 'Restore pasting images into the iPhone composer.'
      refute_includes result.fetch('mac'), 'Restore pasting images'
      %w[mac ios github].each do |platform|
        refute_includes result.fetch(platform), 'Centralize native editor reconciliation'
        refute_includes result.fetch(platform), 'Replace internal library adapter'
        refute_includes result.fetch(platform), 'Superseded draft wording'
        refute_includes result.fetch(platform), 'Revert iPhone paste change'
      end
    end
  end

  def test_retry_and_later_commits_do_not_change_notes
    original = notes('beta')
    source = git('rev-parse', 'HEAD')
    git('tag', 'v0.5.0-beta.2')
    commit('Shared/Later.swift', 'Do not include this later change')
    assert_equal original, notes('beta', source)
  end

  def test_beta_uses_wrapped_note_in_squash_body_before_evidence
    commit('SnipSnapiOS/Done.swift', <<~MESSAGE)
      Stop counting the edited Done snip as hidden on iOS (#433)

      ## Summary


      release-note: While you edit a Done snip that the Done section would
      hide, the footer no longer counts that snip as hidden.

      ## Evidence

      The iOS unit tests passed.

      ---------

      Co-authored-by: Test <test@example.invalid>
    MESSAGE

    result = notes('beta')
    assert_includes result.fetch('ios'),
      '- While you edit a Done snip that the Done section would hide, the footer no longer counts that snip as hidden.'
    refute_includes result.fetch('ios'), 'Stop counting the edited Done snip as hidden on iOS'
    refute_includes result.fetch('mac'), 'While you edit a Done snip'
    stable = notes('stable').fetch('ios')
    assert_includes stable, 'Stop counting the edited Done snip as hidden on iOS'
    refute_includes stable, 'While you edit a Done snip'
  end

  def test_beta_generate_reads_merged_pr_note_when_squash_keeps_only_the_title
    commit('SnipSnapiOS/Paste.swift', 'Reconcile the clipboard queue (#433)')
    sha = git('rev-parse', 'HEAD')
    pull_requests = [
      {'base' => {'ref' => 'main'}, 'merged_at' => nil, 'body' => 'Release-Note: Unmerged draft.'},
      {'base' => {'ref' => 'staging'}, 'merged_at' => '2026-12-07T03:30:00Z', 'body' => 'Release-Note: Staging change.'},
      {'base' => {'ref' => 'main'}, 'merged_at' => '2026-12-07T03:33:00Z', 'merge_commit_sha' => git('rev-parse', 'HEAD^'),
       'body' => 'Release-Note: An earlier merge.'},
      {'base' => {'ref' => 'main'}, 'merged_at' => '2026-12-07T03:35:29Z', 'merge_commit_sha' => sha,
       'body' => "\r\n\r\nRelease-Note: Paste keeps the most recent clipboard entry.\r\n\r\n## Evidence"}
    ]
    gh_fixture = File.join(@dir, 'gh-fixture')
    File.write(gh_fixture, <<~SH)
      #!/bin/sh
      [ "$1" = api ] || exit 1
      case "$2" in
        repos/owner/repo/commits/#{sha}/pulls) cat <<'JSON'
      #{JSON.generate(pull_requests)}
      JSON
          ;;
        repos/owner/repo/commits/*/pulls) echo '[]' ;;
        *) exit 1 ;;
      esac
    SH
    File.chmod(0o755, gh_fixture)

    output_directory = File.join(@dir, 'generated-notes')
    environment = {'SNIP_SNAP_GH' => gh_fixture, 'SNIP_SNAP_RELEASE_NOTES_GITHUB_REPO' => 'owner/repo'}
    output, status = Open3.capture2e(environment, '/usr/bin/ruby', File.join(__dir__, 'release-notes.rb'),
                                    'generate', @dir, sha, '0.5.0', '2', 'beta', output_directory)
    assert status.success?, output
    ios = File.read(File.join(output_directory, 'Snip-Snap-0.5.0-beta.2-ios.txt'), encoding: 'UTF-8')
    assert_includes ios, '- Paste keeps the most recent clipboard entry.'
    assert_includes ios, '- Fix iPhone paste'
    refute_includes ios, 'Reconcile the clipboard queue'
  end

  def test_platform_specific_changes_in_shared_files
    assert_equal %w[mac ios], ReleaseNotes.platforms_for(
      ['SnipSnap/SnipListIconCatalog.swift'], 'Add list icons')
    assert_equal ['mac'], ReleaseNotes.platforms_for(
      ['Packages/SnipSnapLibrary/Sources/SnipSnapPersistence/MacLocalSnipLibraryBootstrap.swift'],
      'Open the Mac live store as SwiftData only')
    assert_equal ['ios'], ReleaseNotes.platforms_for(
      ['SnipSnapiOS/IconPicker.swift', 'Shared/Localizable.xcstrings'], 'Add iOS list icon picker')
    assert_equal ['ios'], ReleaseNotes.platforms_for(
      ['Shared/AccountNotice.swift', 'SnipSnapiOS/App.swift'], 'Fix repeated iCloud alert on iOS foreground')
    assert_equal ['mac'], ReleaseNotes.platforms_for(
      ['Shared/AccountNotice.swift', 'SnipSnap/Panel.swift'], 'Fix Mac account notice')
    assert_equal %w[mac ios], ReleaseNotes.platforms_for(
      ['Shared/Sync.swift'], 'Fix shared sync recovery')
    assert_equal %w[mac ios], ReleaseNotes.platforms_for(
      ['SnipSnap/Panel.swift', 'SnipSnapiOS/App.swift'], 'Align Mac and iOS controls')
    assert_equal ['mac'], ReleaseNotes.platforms_for(['SnipSnap/Panel.swift'], 'Match the iOS panel spacing')
    assert_equal ['ios'], ReleaseNotes.platforms_for(['SnipSnapiOS/App.swift'], 'Match Mac controls')
    assert_equal %w[mac ios], ReleaseNotes.platforms_for(
      ['SnipSnap/Panel.swift', 'SnipSnapiOS/App.swift'], 'Match Mac controls')
  end

  def test_test_repository_disables_background_maintenance
    assert_equal 'false', git('config', '--local', '--get', 'maintenance.auto')
    assert_equal '0', git('config', '--local', '--get', 'gc.auto')
  end

  def test_oversized_ios_notes_fail_before_writing_release_files
    commit('SnipSnapiOS/Large.swift', 'Fix ' + 'large change ' * 350)
    output = File.join(@dir, 'notes-output')
    assert_raises(RuntimeError) { ReleaseNotes.write(@dir, 'HEAD', '0.5.0', '2', 'stable', output) }
    refute File.exist?(output)
    override = File.join(@dir, 'short-ios-notes.txt')
    File.write(override, "- Fix iOS paste.\n")
    previous_override = ENV['SNIP_SNAP_IOS_RELEASE_NOTES_FILE']
    begin
      ENV['SNIP_SNAP_IOS_RELEASE_NOTES_FILE'] = override
      ReleaseNotes.write(@dir, 'HEAD', '0.5.0', '2', 'stable', output)
      assert_equal File.read(override, encoding: 'UTF-8'),
        File.read(File.join(output, 'Snip-Snap-0.5.0-ios.txt'), encoding: 'UTF-8')
      assert_includes File.read(File.join(output, 'Snip-Snap-0.5.0.md'), encoding: 'UTF-8'), '- Fix iOS paste.'
    ensure
      ENV['SNIP_SNAP_IOS_RELEASE_NOTES_FILE'] = previous_override
    end
  end

  def test_platform_overrides_refresh_cached_notes_and_github_sections
    output = File.join(@dir, 'cached-notes')
    ReleaseNotes.prepare(@dir, 'HEAD', '0.5.0', '2', 'beta', output)
    overrides = {}
    %w[MAC IOS].each do |platform|
      key = "SNIP_SNAP_#{platform}_RELEASE_NOTES_FILE"
      overrides[key] = ENV[key]
      file = File.join(@dir, "#{platform}.txt")
      File.write(file, "- Authored #{platform} notes.\n")
      ENV[key] = file
    end
    begin
      ReleaseNotes.prepare(@dir, 'HEAD', '0.5.0', '2', 'beta', output)
      %w[mac ios].each do |platform|
        assert_equal "- Authored #{platform.upcase} notes.\n",
          File.read(File.join(output, "Snip-Snap-0.5.0-beta.2-#{platform}.txt"), encoding: 'UTF-8')
        assert_includes File.read(File.join(output, 'Snip-Snap-0.5.0-beta.2.md'), encoding: 'UTF-8'),
          "Authored #{platform.upcase} notes."
      end
    ensure
      overrides.each { |key, previous| ENV[key] = previous }
    end
  end

  def test_first_release_and_platform_without_changes
    result = ReleaseNotes.generate(@dir, 'v0.5.0-beta.1', '0.5.0', '1', 'beta')
    assert_includes result.fetch('mac'), 'Fix Mac panel contrast'
    assert_includes result.fetch('ios'), 'No iOS changes in this build.'
    first = ReleaseNotes.generate(@dir, 'v0.4.1', '0.4.1', '1', 'stable')
    assert_includes first.fetch('mac'), 'Initial release'
  end

  def test_appcast_embeds_platform_notes_and_preserves_other_items
    xml = '<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><item><sparkle:version>2</sparkle:version><sparkle:shortVersionString>0.5.0</sparkle:shortVersionString><sparkle:releaseNotesLink>https://example.invalid/missing.md</sparkle:releaseNotesLink><description>wrong notes</description><enclosure url="app.zip" sparkle:edSignature="unchanged"/></item><item><title>Older</title></item></channel></rss>'
    path = File.join(@dir, 'feed.xml')
    File.write(path, xml)
    %w[beta stable].each do |channel|
      notes_path = File.join(@dir, "#{channel}-mac.txt")
      File.write(notes_path, notes(channel).fetch('mac'))
      ReleaseNotes.set_appcast_notes(path, '0.5.0', '2', notes_path)
      appcast = File.read(path, encoding: 'UTF-8')
      doc = REXML::Document.new(appcast)
      item = doc.elements['rss/channel/item']
      assert_equal File.read(notes_path, encoding: 'UTF-8'), item.elements['description'].text
      assert_equal 'plain-text', item.elements['description'].attributes['sparkle:format']
      assert_nil item.elements['sparkle:releaseNotesLink']
      assert_equal 'unchanged', item.elements['enclosure'].attributes['sparkle:edSignature']
      assert_includes appcast, '<item><title>Older</title></item>'
      ReleaseNotes.verify_appcast_notes(path, '0.5.0', '2', notes_path)
      File.write(notes_path, 'Changed after publishing')
      assert_raises(RuntimeError) { ReleaseNotes.verify_appcast_notes(path, '0.5.0', '2', notes_path) }
    end
    assert_raises(RuntimeError) { ReleaseNotes.set_appcast_notes(path, '0.5.0', '999', File.join(@dir, 'stable-mac.txt')) }
  end

  def test_appcast_reads_utf8_without_changing_the_c_locale
    path = File.join(@dir, 'feed.xml')
    notes_path = File.join(@dir, 'mac.txt')
    older_item = '<item><title>Older — unchanged</title></item>'
    notes = "- Sync fixes — available now.\n"
    File.write(notes_path, notes)
    File.write(path, <<~XML)
      <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>
        <item><sparkle:version>2</sparkle:version><sparkle:shortVersionString>0.5.0</sparkle:shortVersionString></item>
        #{older_item}
      </channel></rss>
    XML

    script = File.expand_path('release-notes.rb', __dir__)
    output, status = Open3.capture2e({ 'LC_ALL' => 'C' }, RbConfig.ruby, '-e', <<~RUBY, script, path, notes_path)
      abort 'Expected a US-ASCII locale' unless Encoding.default_external == Encoding::US_ASCII
      require ARGV[0]
      ReleaseNotes.set_appcast_notes(ARGV[1], '0.5.0', '2', ARGV[2])
      ReleaseNotes.verify_appcast_notes(ARGV[1], '0.5.0', '2', ARGV[2])
      abort 'Release notes changed the caller encoding' unless Encoding.default_external == Encoding::US_ASCII
    RUBY
    assert status.success?, output
    xml = File.read(path, encoding: 'UTF-8')
    assert_includes xml, older_item
    assert_equal notes, REXML::Document.new(xml).elements['rss/channel/item/description'].text
  end
end
