import Foundation
import SnipSnapCore

@MainActor
extension AppModel {
    func presentError(
        _ error: any Error,
        operation: StaticString = "app.user_action",
        presentation: FailurePresentation = .automatic
    ) {
        let operationName = String(describing: operation)
        let message = error.localizedDescription
        let title = (error as? SnipLibraryError) == .duplicateList
            ? String(localized: "Name Already Used") : nil
        if shouldRecordPresentedFailure(operationName, message: message, title: title) {
            diagnostics.record(.failure(operation: operation, error: error, visibility: .user))
        }
        let failure = AppFailure(error: error, operation: operation, title: title)
        if case .detailsOnly = presentation {
            snackbarAndErrors.record(failure)
        } else {
            snackbarAndErrors.present(failure, title: title)
        }
    }

    func presentError(
        _ message: String?,
        title: String? = nil,
        operation: StaticString = "app.user_action",
        diagnosticCode: String = "presentation.message",
        presentation: FailurePresentation = .automatic
    ) {
        let operationName = String(describing: operation)
        if let message,
           shouldRecordPresentedFailure(operationName, message: message, title: title) {
            diagnostics.record(.failure(
                operation: operation,
                errorCode: diagnosticCode,
                visibility: .user
            ))
        }
        guard let message else {
            snackbarAndErrors.hidePresentedFailure()
            return
        }
        let failure = AppFailure(message: message, title: title, operation: operation, diagnosticCode: diagnosticCode)
        if case .detailsOnly = presentation {
            snackbarAndErrors.record(failure)
        } else {
            snackbarAndErrors.present(failure, title: title)
        }
    }

    func showLatestErrorDetails() {
        snackbarAndErrors.showLatestErrorDetails()
    }

    func showErrorDetails(_ failure: AppFailure) {
        snackbarAndErrors.showErrorDetails(failure)
    }

    func dismissErrorDetails(_ failure: AppFailure? = nil) {
        snackbarAndErrors.closeErrorDetails(failure)
    }

    func clearFailure(for operation: StaticString) {
        guard latestFailure?.operation == String(describing: operation) else { return }
        snackbarAndErrors.resolveLatestFailure()
    }

    func dismissCopyFailure(matching id: UUID?) {
        guard let id, let failure = latestFailure, failure.id == id,
              ["attachment.prepare", "clipboard.export", "clipboard.write"].contains(failure.operation)
        else { return }
        snackbarAndErrors.resolveLatestFailure()
    }

    private func shouldRecordPresentedFailure(
        _ operation: String,
        message: String,
        title: String?
    ) -> Bool {
        guard operation == "attachment.prepare",
              let presented = snackbarAndErrors.presentedFailure else { return true }
        return presented.operation != operation || presented.message != message || presentedErrorTitle != title
    }

    func dismissPresentedError() {
        snackbarAndErrors.dismissPresentedFailure()
    }
}
