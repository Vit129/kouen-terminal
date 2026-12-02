import Foundation
import KouenCore

/// Pure eligibility and filtering rules for Sidebar PR badges and merge actions.
enum SidebarPRLogic {
    struct MergeEligibility: Equatable, Sendable {
        let canMerge: Bool
        let requiresChecksWaiver: Bool
        let disabledReason: String?
    }

    static func shouldFetchPR(branch: String) -> Bool {
        let trimmed = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return !WorktreeManager.protectedBranches.contains(trimmed)
    }

    static func evaluateMerge(_ pr: GitHubCLIClient.PRInfo) -> MergeEligibility {
        guard pr.state == .open else {
            return MergeEligibility(canMerge: false, requiresChecksWaiver: false, disabledReason: "PR is \(pr.state.rawValue.lowercased())")
        }
        guard !pr.isDraft else {
            return MergeEligibility(canMerge: false, requiresChecksWaiver: false, disabledReason: "Draft PR")
        }
        guard pr.mergeable else {
            return MergeEligibility(canMerge: false, requiresChecksWaiver: false, disabledReason: "Conflicts or merge state pending")
        }
        switch pr.checksStatus {
        case .pass, .none:
            return MergeEligibility(canMerge: true, requiresChecksWaiver: false, disabledReason: nil)
        case .fail, .pending:
            if pr.reviewDecision == "APPROVED" {
                return MergeEligibility(canMerge: true, requiresChecksWaiver: true, disabledReason: nil)
            }
            let label = pr.checksStatus == .fail ? "Checks failing" : "Checks pending"
            return MergeEligibility(canMerge: false, requiresChecksWaiver: false, disabledReason: "\(label) (approval required)")
        }
    }
}
