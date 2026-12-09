import Foundation
import SnipSnapCore

@MainActor
extension IOSAppModel {
    func presentError(
        _ error: any Error,
        operation: StaticString = "app.user_action"
    ) {
        diagnostics.record(.failure(operation: operation, error: error, visibility: .user))
        presentFailure(AppFailure(error: error, operation: operation))
    }

    func presentError(
        _ message: String,
        operation: StaticString,
        diagnosticCode: String
    ) {
        diagnostics.record(.failure(operation: operation, errorCode: diagnosticCode, visibility: .user))
        presentFailure(AppFailure(message: message, operation: operation, diagnosticCode: diagnosticCode))
    }

    func presentFailure(_ failure: AppFailure) {
        snackbarAndErrors.present(failure)
    }

    func expireUnavailableUndoRetry(token: UUID, operation: StaticString) {
        guard snackbarAndErrors.retainsUndo(token) else { return }
        let failure = AppFailure(
            message: String(localized: "Undo is no longer available because the snips changed."),
            operation: operation, diagnosticCode: "undo.unavailable"
        )
        diagnostics.record(.failure(operation: operation, errorCode: failure.code, visibility: .user))
        snackbarAndErrors.replaceRetryUndo(with: failure)
    }

}
