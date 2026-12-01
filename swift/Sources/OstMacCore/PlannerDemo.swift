// PlannerDemo.swift — om-planner lane: canned boards for `--demo`.
//
// Own file (merge hygiene: no DemoData.swift edit). Team ids match
// `DemoData.teams` so the demo team picker resolves to boards offline.
import Foundation

/// Demo write ledger (review-cal4 C13): demo edits live in the view
/// model, but board/plan reloads re-read the static fixtures above and
/// would erase them. The ledger records every local add/edit/delete so
/// a reload re-applies them over the fixtures instead of losing them.
/// Session-only (never persisted, never sent to core).
public struct PlannerDemoLedger: Sendable {
    /// Touched rows by task id: created tasks and edited fixtures.
    public var tasks: [String: PlannerTask] = [:]
    /// Plan each touched row belongs to (created rows only; fixture
    /// rows keep their own `planId`).
    public var taskPlans: [String: String] = [:]
    /// Created plans by plan id.
    public var plans: [String: PlannerPlan] = [:]
    /// Team each created plan belongs to.
    public var planTeams: [String: String] = [:]
    public var deletedTaskIDs: Set<String> = []
    public var deletedPlanIDs: Set<String> = []

    public init() {}

    public mutating func recordTask(_ task: PlannerTask) {
        tasks[task.taskId] = task
        taskPlans[task.taskId] = task.planId
        deletedTaskIDs.remove(task.taskId)
    }

    public mutating func recordTaskDeleted(_ id: String) {
        tasks.removeValue(forKey: id)
        taskPlans.removeValue(forKey: id)
        deletedTaskIDs.insert(id)
    }

    public mutating func recordPlan(_ plan: PlannerPlan, teamID: String) {
        plans[plan.planId] = plan
        planTeams[plan.planId] = teamID
        deletedPlanIDs.remove(plan.planId)
    }

    public mutating func recordPlanDeleted(_ id: String) {
        plans.removeValue(forKey: id)
        if planTeams.removeValue(forKey: id) != nil {
            for taskID in taskPlans.filter({ $0.value == id }).keys {
                tasks.removeValue(forKey: taskID)
                taskPlans.removeValue(forKey: taskID)
            }
        }
        deletedPlanIDs.insert(id)
    }

    /// Fixture plans minus deleted fixtures, plus created plans.
    public func applyPlans(_ fetched: [PlannerPlan], teamID: String) -> [PlannerPlan] {
        var out = fetched.filter { !deletedPlanIDs.contains($0.planId) }
        for (id, team) in planTeams where team == teamID {
            if let plan = plans[id], !out.contains(where: { $0.planId == id }) {
                out.append(plan)
            }
        }
        return out
    }

    /// Fixture rows with edited rows overlaid, minus deleted rows,
    /// plus created rows (all in fixture order, created last).
    public func applyTasks(_ fetched: [PlannerTask], planID: String) -> [PlannerTask] {
        var out: [PlannerTask] = []
        out.reserveCapacity(fetched.count)
        for row in fetched {
            if deletedTaskIDs.contains(row.taskId) { continue }
            out.append(tasks[row.taskId] ?? row)
        }
        for (id, plan) in taskPlans where plan == planID {
            if let row = tasks[id], !deletedTaskIDs.contains(id),
               !fetched.contains(where: { $0.taskId == id }) {
                out.append(row)
            }
        }
        return out
    }
}

/// Canned Planner fixtures for `--demo` (offline, in-memory).
public enum PlannerDemo {
    public static func plans(for teamID: String) -> [PlannerPlan] {
        switch teamID {
        case "demo-team-eng": return [
            PlannerPlan(planId: "demo-plan-sprint", title: "Sprint 12",
                        categories: categories(for: "demo-plan-sprint")),
            PlannerPlan(planId: "demo-plan-debt", title: "Tech debt",
                        categories: categories(for: "demo-plan-debt")),
        ]
        case "demo-team-design": return [
            PlannerPlan(planId: "demo-plan-rebrand", title: "Rebrand",
                        categories: categories(for: "demo-plan-rebrand")),
        ]
        default: return []
        }
    }

    public static func plansResponse(for teamID: String) -> PlannerPlansResponse {
        PlannerPlansResponse(ok: true, group_id: teamID, plans: plans(for: teamID))
    }

    public static func buckets(for planID: String) -> [PlannerBucket] {
        switch planID {
        case "demo-plan-sprint": return [
            PlannerBucket(bucketId: "demo-bucket-todo", planId: planID, name: "To do"),
            PlannerBucket(bucketId: "demo-bucket-doing", planId: planID, name: "In progress"),
            PlannerBucket(bucketId: "demo-bucket-review", planId: planID, name: "In review"),
            PlannerBucket(bucketId: "demo-bucket-done", planId: planID, name: "Done"),
        ]
        case "demo-plan-debt": return [
            PlannerBucket(bucketId: "demo-bucket-backlog", planId: planID, name: "Backlog"),
        ]
        case "demo-plan-rebrand": return [
            PlannerBucket(bucketId: "demo-bucket-ideas", planId: planID, name: "Ideas"),
            PlannerBucket(bucketId: "demo-bucket-final", planId: planID, name: "Final"),
        ]
        default: return []
        }
    }

    public static func bucketsResponse(for planID: String) -> PlannerBucketsResponse {
        PlannerBucketsResponse(ok: true, plan_id: planID, buckets: buckets(for: planID))
    }

    /// Label display names for a demo plan (the service stores these;
    /// demo carries them so Charts/labels render offline).
    public static func categories(for planID: String) -> [Int: String] {
        switch planID {
        case "demo-plan-sprint": return [1: "Design", 2: "Beta", 3: "Docs"]
        case "demo-plan-debt": return [1: "Infra"]
        case "demo-plan-rebrand": return [2: "Beta"]
        default: return [:]
        }
    }

    public static func tasks(for planID: String) -> [PlannerTask] {
        switch planID {
        case "demo-plan-sprint":
            func task(_ n: Int, _ bucket: String, _ title: String, percent: Int = 0, priority: Int? = nil,
                      due: String? = nil, labels: [Int] = [], thread: String = "", _ people: [String]) -> PlannerTask {
                PlannerTask(
                    taskId: "demo-ptask-\(n)", planId: planID, bucketId: "demo-bucket-\(bucket)",
                    title: title, percent: percent, completed: percent == 100, priority: priority,
                    due: due.map { "2026-\($0)T12:00:00Z" }, etag: "W/\"demo-etag-\(n)\"",
                    assignees: people.map { "demo-u-\($0)" }, labels: labels, threadID: thread)
            }
            return [
                task(1, "todo", "Review empty-states mock", priority: 1, due: "10-02", labels: [1], ["megan"]),
                task(6, "todo", "Draft App Store release notes", priority: 5, due: "10-06", labels: [3], ["luis"]),
                task(7, "todo", "Localize onboarding strings", priority: 5, due: "10-08", ["hannah"]),
                task(8, "todo", "Plan beta feedback survey", priority: 9, due: "10-12", labels: [2], ["paula"]),
                task(2, "doing", "Build sign-in error states", percent: 50, labels: [1, 2],
                     thread: "demo-thread-2", ["me", "tom"]),
                task(9, "doing", "Improve search result ranking", percent: 50, priority: 3, due: "10-03",
                     ["ryan"]),
                task(10, "doing", "Refresh onboarding illustrations", percent: 50, due: "10-05", ["ava"]),
                task(11, "review", "Offline drafts for messages", percent: 50, priority: 3, due: "10-01",
                     labels: [2], ["ethan", "tom"]),
                task(12, "review", "Accessibility audit fixes", percent: 50, priority: 1, due: "09-30",
                     labels: [1], ["chloe"]),
                task(3, "done", "Ship review deck", percent: 100, ["megan"]),
                task(13, "done", "Set up crash reporting alerts", percent: 100, ["nathan"]),
                task(14, "done", "Update privacy policy link", percent: 100, ["olivia"]),
            ]
        case "demo-plan-debt": return [
            PlannerTask(
                taskId: "demo-ptask-4", planId: planID,
                bucketId: "demo-bucket-backlog", title: "Retire legacy auth shim",
                etag: "W/\"demo-etag-4\""),
        ]
        case "demo-plan-rebrand": return [
            PlannerTask(
                taskId: "demo-ptask-5", planId: planID,
                bucketId: "demo-bucket-ideas", title: "Mood board v3",
                percent: 50, etag: "W/\"demo-etag-5\""),
        ]
        default: return []
        }
    }

    public static func tasksResponse(for planID: String) -> PlannerTasksResponse {
        PlannerTasksResponse(ok: true, plan_id: planID, tasks: tasks(for: planID))
    }

    /// Canned details for a demo task (offline inspector + captures).
    public static func details(for taskID: String) -> PlannerTaskDetails {
        switch taskID {
        case "demo-ptask-1": return PlannerTaskDetails(
            etag: "W/\"demo-detag-1\"",
            description: "Match the empty-states spec in the design file.",
            checklist: [
                PlannerChecklistItem(itemId: "demo-check-1", title: "Draft copy", checked: true),
                PlannerChecklistItem(itemId: "demo-check-2", title: "Review with design", checked: false),
            ],
            references: [PlannerReference(url: "https://example.com/spec", alias: "Spec")])
        case "demo-ptask-2": return PlannerTaskDetails(
            etag: "W/\"demo-detag-2\"",
            description: "Cover expired sessions and revoked tokens.",
            checklist: [
                PlannerChecklistItem(itemId: "demo-check-3", title: "Expired session", checked: true),
                PlannerChecklistItem(itemId: "demo-check-4", title: "Revoked token", checked: true),
                PlannerChecklistItem(itemId: "demo-check-5", title: "Offline retry", checked: false),
            ],
            references: [])
        default: return PlannerTaskDetails(etag: "W/\"demo-detag-0\"")
        }
    }

    /// Canned comments for a demo task thread.
    public static func comments(for taskID: String) -> [PlannerComment] {
        switch taskID {
        case "demo-ptask-2": return [
            PlannerComment(id: "demo-post-1", kind: "Text",
                           content: "Error states are in review.",
                           received: "2026-10-04T12:00:00Z"),
            PlannerComment(id: "demo-post-2", kind: "Text",
                           content: "Approved the copy changes.",
                           received: "2026-10-05T12:00:00Z"),
        ]
        default: return []
        }
    }
}
