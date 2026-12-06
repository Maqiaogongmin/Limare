import Foundation
import Observation

@MainActor
@Observable
final class SkillsSettingsState {
    var isDescriptionExpanded: Bool = false
    var isInstructionsExpanded: Bool = false

    func resetSheetState() {
        isDescriptionExpanded = false
        isInstructionsExpanded = false
    }
}
