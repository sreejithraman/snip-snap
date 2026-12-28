require_relative 'lost-mac-jobs'

# The Xcode a local run uses in place of GitHub's: a stable one of the major version CI pins, and no
# older. A release candidate can differ from the release yet names itself the same, so only a copy from
# the App Store, which has no others, counts.
module LocalXcode
  module_function

  # Takes the text of .github/actions/xcode/action.yml. Selects that Xcode and returns its name.
  def select(pinned)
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

  def capture(*command)
    output, status = Open3.capture2(*command)
    refuse "#{command.join(' ')} failed." unless status.success?
    output.strip
  end

  def refuse(message)
    raise LostMacJobs::Refused, message
  end
end
