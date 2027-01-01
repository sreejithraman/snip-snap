#!/usr/bin/ruby
# frozen_string_literal: true

require 'json'
require 'open3'

# Tracked sources and release notes are UTF-8; do not depend on the caller's locale.
Encoding.default_external = Encoding::UTF_8

module IOSTestSelection
  PAGE_LAYOUT_TESTS = %w[
    testPageLayoutStaysStableDuringSlowSwipes
    testLongListTitleStaysStableDuringSlowSwipes
    testBarControlsStayInPlaceBetweenClipboardAndList
  ].freeze

  GROUPS = {
    'smoke' => {
      description: 'Create/edit, copy, completion, list switching, and gathered selection.',
      tests: %w[
        testCreatesAndEditsTextSnip
        testCopiesTextOnlySnip
        testTappingCompletionCircleTogglesWithoutEditingOrSelecting
        testListSwipeSwitchesListsFromAVisibleRow
        testSelectionPersistsAcrossLists
      ]
    },
    'filters' => {
      description: 'Origin and completion filters, global search, and gathered selection.',
      tests: %w[
        testOriginFilterCombinesWithCompletionAndSearch
        testSearchDoneFilter
        testSearchFromClipboardFindsSnipsAcrossLists
        testSelectionSurvivesFilteringItsSourceRows
      ]
    },
    'editing' => {
      description: 'Inline drafts, switching libraries, expanding and discarding edits, Markdown, search editing, composer destinations, and persistence.',
      tests: %w[
        testCreatesAndEditsTextSnip
        testLibrarySelectorKeepsSavedSnipsAndDraftsInTheirAccountAfterRelaunch
        testTappingLongSnipExpandsItAndItsMenuEditsTheFullText
        testTappingBelowCopyExpandsALongSearchResult
        testEditingTextLongerThanTheFieldCanExpandAboveTheKeyboard
        testEditingCardScrollsBelowTheBarWithLargeTextAndTheKeyboardInLandscape
        testMarkdownSnipRendersAndPreservesSourceForEditingAndCopying
        testContextEditUsesInlineDraftAndPreservesAttachmentsOnCancel
        testRowMenuClosesAnUnchangedEditAndWaitsForAChangedOne
        testSearchKeepsTheEditingDraft
        testSearchResultOpensInItsOwnListForEditing
        testQuickComposerLongPressSendsToAnotherListAndPreservesItsDraft
        testQuickComposerSendsWithoutOpeningTheEditor
        testInlineDraftRemainsEditableWhenItsListIsDeleted
      ]
    },
    'lists' => {
      description: 'Create, rename, appearance, rotation, delete, move between lists, and adaptive sidebar width.',
      tests: %w[
        testCompactListTabsCreateAndSwitchLists
        testNewListNameCollisionStillOpensEditorAndExplainsRenameConflict
        testListEditorLetsTheUserChooseAnIcon
        testListEditorCanRestoreInitialsFromSearch
        testExistingListKeepsEditsAfterChoosingAnIcon
        testListEditorKeepsDraftAcrossRotation
        testListEditorIconSearchKeepsControlsReachable
        testSelectorDeleteListKeepsItsSnips
        testContextMoveSendsSnipToAnExistingList
        testRegularSidebarNewListMeetsTouchTargetMinimum
        testNarrowWindowUsesIconsAndRestoresNamedSidebarWhenWidened
        testRailShowsListNamesAcrossRelaunchUntilToggledBack
        testRailReordersListsAndKeepsSelectionAcrossWidths
        testRailEdgeDragsResizeAndIgnoresVerticalDrags
      ]
    },
    'paging-layout' => {
      description: 'Page titles, wrapping, reserved toolbar space, and still bar buttons during slow swipes.',
      tests: PAGE_LAYOUT_TESTS
    },
    'paging' => {
      description: "Layout during swipes, retained scroll and drafts, the Clipboard clear prompt, the shared bar's list under Reduce Motion, selector paging, and edge creation/cancellation.",
      tests: PAGE_LAYOUT_TESTS + %w[
        testPageSwipePreservesListPositionAndTitle
        testPageSwipeMovesBetweenInboxAndClipboard
        testClipboardClearConfirmationStaysWithItsMenu
        testBarFollowsSelectedListUnderReduceMotion
        testLeadingClipboardPasteCapturesCopiedText
        testClipboardAndSelectorPreserveNavigationAndDraft
        testSelectorSwipeReturnsToCompactWidth
        testTrailingPagePullCreatesListAfterLongPull
        testSwipingBackFromNewListEditorCancelsTheList
        testNewListCreationAndCancellationPreservePreviousListPosition
        testPageSwipePreservesExpandedMultiListSelection
      ]
    },
    'undo' => {
      description: 'Done and deletion Undo, Settings, contrast, search placement, and the deadline.',
      tests: %w[
        testDoneSnackbarUndoReopensTheSnip
        testDoneUndoRemainsActionableInSettings
        testDeleteToastUndoRestoresSnip
        testDeleteToastPresentationInDarkMode
        testDeleteToastKeepsUndoReachableDuringSearch
        testSearchDoesNotExtendDeleteUndoWindow
      ]
    },
    'gathering' => {
      description: 'Gather, filter, copy/delete, merge, return, and persist moves.',
      tests: %w[
        testSelectionPersistsAcrossLists
        testSelectionSurvivesFilteringItsSourceRows
        testGatheredHeaderCopiesAndDeletesWithoutOpeningMore
        testMergesSelectedSnips
        testGatheredCardsKeepLayoutAndReturnTopItemWhileCollapsed
        testGatheredStackReturnsSnipsAndCancels
        testGatheredStackMenuMovesAndPersists
        testMultiListSelectionCreatesDestinationFromMoveMenu
        testSingleItemMoveCanAddFirstCustomList
      ]
    },
    'attachments' => {
      description: 'Attachment menus, preview, copy, editing, persistence, and seeded pickers.',
      tests: %w[
        testInlineEditorFilesPickerOpensAndCancels
        testAttachmentListImagePreviewAndSwipeDismiss
        testCopiesFileOnlySnipAttachments
        testLocalAttachmentsPreviewRemoveAndSurviveRelaunch
        testPhotoPickerStagesAChosenImage
        testEditorKeepsStagedPhotoWhenPhotoPickerIsCancelled
        testNativePickerAddReplacePreviewAndSaveWhenFixturesAreSeeded
      ]
    },
    'share' => {
      description: 'Share sheets and embedded extension; claims the loopback fixture.',
      tests: %w[
        testSharesMultipleSelectedSnips
        testSharesSnipBackIntoSnipSnap
        testSharePageShowsEveryListThenSaves
        testShareExtensionImportsExactlyOnceWhileMainAppIsOpen
        testShareExtensionImportsExactlyOnceWhileMainAppIsClosed
        testShareExtensionDefersExactlyOnceWhileMainStoreIsUnavailable
      ]
    }
  }.freeze

  def self.target_sources(name)
    root = File.expand_path('..', __dir__)
    project = File.join(root, 'SnipSnap.xcodeproj/project.pbxproj')
    contents, error, status = Open3.capture3('/usr/bin/plutil', '-convert', 'json', '-o', '-', project)
    abort "Cannot read #{name} sources: #{error}" unless status.success?
    objects = JSON.parse(contents).fetch('objects')
    target = objects.values.find { |object| object['isa'] == 'PBXNativeTarget' && object['name'] == name }
    parents = objects.flat_map do |id, object|
      object.fetch('children', []).map { |child| [child, id] }
    end.to_h
    resolve = lambda do |id|
      object = objects.fetch(id)
      directory = if object['sourceTree'] == 'SOURCE_ROOT' || !parents.key?(id)
                    root
                  else
                    resolve.call(parents.fetch(id))
                  end
      File.expand_path(object.fetch('path', ''), directory)
    end
    target.fetch('buildPhases').flat_map do |id|
      phase = objects.fetch(id)
      next [] unless phase['isa'] == 'PBXSourcesBuildPhase'
      phase.fetch('files').map { |file| resolve.call(objects.fetch(file).fetch('fileRef')) }
    end.select { |path| File.extname(path) == '.swift' }
  end

  def self.run(arguments)
    if arguments.length == 2 && arguments.first == '--unit-test'
      parents = target_sources('SnipSnapiOSTests').flat_map do |path|
        File.read(path).scan(/^\s*(?:final\s+)?class (\w+)\s*:\s*(\w+)/)
      end.to_h
      classes = ['XCTestCase']
      loop do
        descendants = parents.select { |_, parent| classes.include?(parent) }.keys - classes
        break if descendants.empty?
        classes.concat(descendants)
      end
      name = arguments.last
      abort "Unknown iOS unit test class: #{name}" unless name == 'all' || parents.key?(name) && classes.include?(name)
      puts name
      return
    end
    inventory = target_sources('SnipSnapiOSUITests').flat_map do |path|
      File.read(path).scan(/^\s*func (test\w+)\s*\(/).flatten
    end
    GROUPS.each do |name, group|
      missing = group.fetch(:tests) - inventory
      abort "UI group #{name} references missing methods: #{missing.join(', ')}" unless missing.empty?
      abort "UI group #{name} contains duplicate methods" unless group.fetch(:tests).uniq == group.fetch(:tests)
    end
    if arguments == ['--list-ui-groups']
      GROUPS.each do |name, group|
        puts "#{name} (#{group.fetch(:tests).length}): #{group.fetch(:description)}"
      end
      return
    end
    option, value = arguments
    abort 'Choose --ui-test METHOD|all or --ui-group GROUP.' unless arguments.length == 2
    case option
    when '--ui-test'
      abort "Unknown UI test method: #{value}" unless value == 'all' || inventory.include?(value)
      puts value
    when '--ui-group'
      group = GROUPS[value]
      abort "Unknown UI group: #{value}. Use --list-ui-groups." unless group
      puts group.fetch(:tests)
    else
      abort "Unknown selection option: #{option}"
    end
  end
end

IOSTestSelection.run(ARGV) if $PROGRAM_NAME == __FILE__
